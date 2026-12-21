//! marcbar: a macOS-style menu bar for niri, written in Rust (GTK4 +
//! gtk4-layer-shell).
//!
//! Two layer-shell windows:
//! - an invisible 5px hotspot strip anchored to the top edge: when the
//!   pointer enters it, the bar slides in;
//! - the bar itself (36px, translucent): finances (left), clock
//!   (center), then weather / Wi-Fi / Bluetooth / volume pills and AI
//!   usage (right). The system pills are buttons opening popovers
//!   (Wi-Fi radio + networks, Bluetooth power + devices, volume
//!   slider + mute), driven by nmcli / bluetoothctl / wpctl on a
//!   worker thread. Finance, usage and weather labels are fed by the
//!   python scripts in ~/.config/marcbar/, polled every 5 min.
//!
//! The bar hides 600 ms after the pointer leaves it (animated slide
//! back up), unless a popover is open. Fullscreen windows cover the
//! top layer, so the hotspot cannot be reached while fullscreen.

use gtk4::glib;
use gtk4::prelude::*;
use gtk4::{
    Adjustment, Application, ApplicationWindow, Box as GtkBox, Button, CssProvider, Label,
    Orientation, Popover, PositionType, Scale, Switch,
};
use std::cell::{Cell, RefCell};
use std::ffi::CString;
use std::os::raw::{c_char, c_int, c_void};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::mpsc;
use std::time::Duration;

// ---------------------------------------------------------------------------
// gtk4-layer-shell FFI (wmww fork, symbols gtk_layer_*)
// Enum values from gtk4-layer-shell.h:
//   GtkLayerShellLayer:  BACKGROUND=0 BOTTOM=1 TOP=2 OVERLAY=3
//   GtkLayerShellEdge:   LEFT=0 RIGHT=1 TOP=2 BOTTOM=3
//   GtkLayerShellKeyboardMode: NONE=0 EXCLUSIVE=1 ON_DEMAND=2
// ---------------------------------------------------------------------------
mod layer_shell {
    use super::*;

    #[link(name = "gtk4-layer-shell")]
    unsafe extern "C" {
        fn gtk_layer_init_for_window(window: *mut c_void);
        fn gtk_layer_set_layer(window: *mut c_void, layer: c_int);
        fn gtk_layer_set_anchor(window: *mut c_void, anchor: c_int, value: i32);
        fn gtk_layer_set_exclusive_zone(window: *mut c_void, zone: c_int);
        fn gtk_layer_set_keyboard_mode(window: *mut c_void, mode: c_int);
        fn gtk_layer_set_namespace(window: *mut c_void, name_space: *const c_char);
        fn gtk_layer_set_margin(window: *mut c_void, edge: c_int, margin: c_int);
    }

    pub const LAYER_TOP: c_int = 2;
    // gtk_layer_set_anchor takes an edge (LEFT=0 RIGHT=1 TOP=2 BOTTOM=3),
    // as does gtk_layer_set_margin.
    pub const ANCHOR_LEFT: c_int = 0;
    pub const ANCHOR_RIGHT: c_int = 1;
    pub const ANCHOR_TOP: c_int = 2;
    pub const EDGE_TOP: c_int = 2;
    pub const KEYBOARD_NONE: c_int = 0;
    pub const KEYBOARD_ON_DEMAND: c_int = 2;

    pub fn init(window: &ApplicationWindow, namespace: &str, keyboard_mode: c_int) {
        let ns = CString::new(namespace).expect("namespace without nul");
        unsafe {
            let ptr = window.as_ptr() as *mut c_void;
            gtk_layer_init_for_window(ptr);
            gtk_layer_set_layer(ptr, LAYER_TOP);
            gtk_layer_set_anchor(ptr, ANCHOR_LEFT, 1);
            gtk_layer_set_anchor(ptr, ANCHOR_RIGHT, 1);
            gtk_layer_set_anchor(ptr, ANCHOR_TOP, 1);
            gtk_layer_set_exclusive_zone(ptr, 0);
            gtk_layer_set_keyboard_mode(ptr, keyboard_mode);
            gtk_layer_set_namespace(ptr, ns.as_ptr());
        }
    }

    pub fn set_margin_top(window: &ApplicationWindow, margin: i32) {
        unsafe {
            gtk_layer_set_margin(window.as_ptr() as *mut c_void, EDGE_TOP, margin);
        }
    }
}

const BAR_HEIGHT: i32 = 36;
const HIDE_DELAY_MS: u64 = 600;
const SHOW_MS: u64 = 200;
const HIDE_MS: u64 = 150;
const FRAME_MS: u64 = 16;

/// Verbose hover logging, enabled only when MARCBAR_DEBUG is set.
fn debug_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("MARCBAR_DEBUG").is_some())
}

struct BarState {
    generation: u32,
    hide_timer: Option<glib::SourceId>,
    animating: bool,
    pointer_over_bar: bool,
    popover_open: bool,
}

fn ease_out_cubic(t: f64) -> f64 {
    1.0 - (1.0 - t).powi(3)
}

/// Slide the bar's top margin between `from` and `to`, then run `done`.
fn animate_margin(
    window: ApplicationWindow,
    state: Rc<RefCell<BarState>>,
    from: i32,
    to: i32,
    duration_ms: u64,
    done: impl FnOnce() + 'static,
) {
    let generation = {
        let mut st = state.borrow_mut();
        st.generation += 1;
        st.animating = true;
        st.generation
    };
    let start = glib::monotonic_time();
    let window = Rc::new(window);
    let done = Rc::new(RefCell::new(Some(done)));
    glib::timeout_add_local(Duration::from_millis(FRAME_MS), move || {
        if state.borrow().generation != generation {
            return glib::ControlFlow::Break;
        }
        let elapsed_ms = ((glib::monotonic_time() - start) / 1000).max(0) as u64;
        let t = (elapsed_ms as f64 / duration_ms as f64).clamp(0.0, 1.0);
        let eased = ease_out_cubic(t);
        let margin = from + ((to - from) as f64 * eased).round() as i32;
        layer_shell::set_margin_top(&window, margin);
        if t >= 1.0 {
            state.borrow_mut().animating = false;
            if let Some(f) = done.borrow_mut().take() {
                f();
            }
            glib::ControlFlow::Break
        } else {
            glib::ControlFlow::Continue
        }
    });
}

fn show_bar(window: ApplicationWindow, state: Rc<RefCell<BarState>>) {
    {
        let mut st = state.borrow_mut();
        if let Some(id) = st.hide_timer.take() {
            id.remove();
        }
        if st.animating {
            return;
        }
    }
    if window.is_visible() {
        return;
    }
    layer_shell::set_margin_top(&window, -BAR_HEIGHT);
    window.show();
    let win = window.clone();
    animate_margin(window, state, -BAR_HEIGHT, 0, SHOW_MS, move || {
        layer_shell::set_margin_top(&win, 0);
    });
}

fn hide_bar(window: ApplicationWindow, state: Rc<RefCell<BarState>>) {
    if state.borrow().popover_open {
        return;
    }
    if !window.is_visible() || state.borrow().animating {
        return;
    }
    let win = window.clone();
    animate_margin(window, state, 0, -BAR_HEIGHT, HIDE_MS, move || {
        win.hide();
    });
}

fn schedule_hide(window: ApplicationWindow, state: Rc<RefCell<BarState>>) {
    let mut st = state.borrow_mut();
    if st.popover_open {
        return;
    }
    if let Some(id) = st.hide_timer.take() {
        id.remove();
    }
    let win = window.clone();
    let st_clone = state.clone();
    st.hide_timer = Some(glib::timeout_add_local_once(
        Duration::from_millis(HIDE_DELAY_MS),
        move || {
            st_clone.borrow_mut().hide_timer = None;
            hide_bar(win, st_clone);
        },
    ));
}

fn pill(label: &Label) -> GtkBox {
    let b = GtkBox::new(Orientation::Horizontal, 0);
    b.add_css_class("pill");
    b.append(label);
    b
}

fn pill_button(label: &Label) -> Button {
    let b = Button::new();
    b.add_css_class("pill");
    b.add_css_class("pill-btn");
    b.set_valign(gtk4::Align::Center);
    b.set_child(Some(label));
    b
}

fn make_popover(parent: &Button, child: &GtkBox, state: Rc<RefCell<BarState>>, bar: ApplicationWindow) -> Popover {
    let pop = Popover::new();
    pop.set_parent(parent);
    pop.set_position(PositionType::Bottom);
    pop.set_has_arrow(false);
    pop.set_child(Some(child));
    let st = state.clone();
    pop.connect_closed(move |_| {
        eprintln!("marcbar: popover closed");
        st.borrow_mut().popover_open = false;
        if !st.borrow().pointer_over_bar {
            schedule_hide(bar.clone(), st.clone());
        }
    });
    pop
}

fn script_path(name: &str) -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/root".into());
    PathBuf::from(home).join(".config/marcbar").join(name)
}

fn run_script(path: &PathBuf) -> Option<String> {
    let out = std::process::Command::new("python3").arg(path).output().ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if text.is_empty() {
        None
    } else {
        Some(text)
    }
}

fn run_cmd(prog: &str, args: &[&str]) -> Option<String> {
    let out = std::process::Command::new(prog).args(args).output().ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).to_string())
}

fn unescape_tsv(s: &str) -> String {
    s.replace("\\:", ":").replace("\\\\", "\\")
}

// ---------------------------------------------------------------------------
// System status (Wi-Fi / Bluetooth / volume), refreshed on a worker thread
// ---------------------------------------------------------------------------

#[derive(Clone, Default)]
struct SysStatus {
    wifi_label: String,
    wifi_on: bool,
    wifi_ssid: String,
    bt_label: String,
    bt_on: bool,
    vol: f64,
    muted: bool,
    vol_label: String,
    sink_name: String,
}

#[derive(Clone)]
struct WifiNet {
    ssid: String,
    signal: i32,
    security: String,
    connected: bool,
}

#[derive(Clone)]
struct BtDev {
    mac: String,
    name: String,
    connected: bool,
}

enum Msg {
    Slow {
        fin: Option<String>,
        usage: Option<String>,
        weather: Option<(String, String)>,
    },
    Status(SysStatus),
    WifiList(Vec<WifiNet>),
    BtList(Vec<BtDev>),
}

enum Cmd {
    WifiToggle(bool),
    WifiConnect(String),
    WifiListReq,
    BtToggle(bool),
    BtDevice(String, bool),
    BtScan,
    BtListReq,
    VolSet(f64),
    VolMute,
}

fn wifi_status() -> (bool, String, String) {
    // (radio on, connected ssid, label)
    let radio = run_cmd("nmcli", &["-t", "-f", "WIFI", "radio"])
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let on = radio == "enabled";
    if !on {
        return (false, String::new(), "Wi-Fi off".into());
    }
    let mut ssid = String::new();
    let mut signal = 0;
    if let Some(list) = run_cmd("nmcli", &["-t", "-f", "IN-USE,SIGNAL,SSID", "dev", "wifi", "list"]) {
        for line in list.lines() {
            let mut parts = line.splitn(3, ':');
            let in_use = parts.next().unwrap_or("");
            let sig = parts.next().unwrap_or("0");
            let name = unescape_tsv(parts.next().unwrap_or(""));
            if in_use == "*" || in_use == "yes" {
                ssid = name;
                signal = sig.parse().unwrap_or(0);
                break;
            }
        }
    }
    if ssid.is_empty() {
        (true, ssid, "Wi-Fi".into())
    } else {
        (true, ssid.clone(), format!("Wi-Fi · {} · {}%", ssid, signal))
    }
}

fn wifi_list(connected_ssid: &str) -> Vec<WifiNet> {
    let mut nets: Vec<WifiNet> = Vec::new();
    if let Some(list) = run_cmd(
        "nmcli",
        &["-t", "-f", "SSID,SIGNAL,SECURITY", "dev", "wifi", "list", "--rescan", "no"],
    ) {
        for line in list.lines() {
            let mut parts = line.splitn(3, ':');
            let ssid = unescape_tsv(parts.next().unwrap_or(""));
            if ssid.is_empty() {
                continue;
            }
            let signal: i32 = parts.next().unwrap_or("0").parse().unwrap_or(0);
            let security = parts.next().unwrap_or("").to_string();
            if let Some(existing) = nets.iter_mut().find(|n| n.ssid == ssid) {
                if signal > existing.signal {
                    existing.signal = signal;
                }
            } else {
                nets.push(WifiNet {
                    connected: ssid == connected_ssid,
                    ssid,
                    signal,
                    security,
                });
            }
        }
    }
    nets.sort_by(|a, b| b.signal.cmp(&a.signal));
    nets.truncate(8);
    nets
}

fn truncate_name(s: &str, max: usize) -> String {
    if s.chars().count() > max {
        format!("{}…", s.chars().take(max - 1).collect::<String>())
    } else {
        s.to_string()
    }
}

fn bt_status() -> (bool, String) {
    let show = run_cmd("bluetoothctl", &["show"]).unwrap_or_default();
    let on = show.lines().any(|l| l.trim() == "Powered: yes");
    if !on {
        return (false, "BT off".into());
    }
    if let Some(devs) = run_cmd("bluetoothctl", &["devices", "Connected"]) {
        if let Some(first) = devs.lines().next() {
            let name = first.splitn(3, ' ').nth(2).unwrap_or("").trim();
            if !name.is_empty() {
                return (true, format!("BT · {}", truncate_name(name, 18)));
            }
        }
    }
    (true, "BT".into())
}

fn bt_list() -> Vec<BtDev> {
    let mut connected: Vec<String> = Vec::new();
    if let Some(out) = run_cmd("bluetoothctl", &["devices", "Connected"]) {
        for line in out.lines() {
            let mut p = line.splitn(3, ' ');
            if p.next() == Some("Device") {
                if let Some(mac) = p.next() {
                    connected.push(mac.to_string());
                }
            }
        }
    }
    let mut devs = Vec::new();
    if let Some(out) = run_cmd("bluetoothctl", &["devices"]) {
        for line in out.lines() {
            let mut p = line.splitn(3, ' ');
            if p.next() != Some("Device") {
                continue;
            }
            let mac = p.next().unwrap_or("").to_string();
            let name = p.next().unwrap_or("").trim().to_string();
            if mac.is_empty() {
                continue;
            }
            devs.push(BtDev {
                connected: connected.iter().any(|m| m == &mac),
                mac,
                name,
            });
        }
    }
    devs.truncate(10);
    devs
}

fn vol_status() -> (f64, bool, String, String) {
    // (volume 0..1, muted, label, sink name)
    let mut vol = 0.0;
    let mut muted = false;
    if let Some(out) = run_cmd("wpctl", &["get-volume", "@DEFAULT_AUDIO_SINK@"]) {
        for token in out.split_whitespace() {
            if let Ok(v) = token.parse::<f64>() {
                vol = v;
            }
        }
        muted = out.contains("[MUTED]");
    }
    let label = if muted {
        "Son muet".to_string()
    } else {
        format!("Son {}%", (vol * 100.0).round() as i32)
    };
    let mut sink = String::new();
    if let Some(status) = run_cmd("wpctl", &["status"]) {
        let mut in_sinks = false;
        for line in status.lines() {
            if line.contains("Sinks:") {
                in_sinks = true;
                continue;
            }
            if in_sinks {
                if line.contains("Sources:") {
                    break;
                }
                if line.contains('*') {
                    let raw = line.split('*').nth(1).unwrap_or("").trim();
                    let raw = raw.splitn(2, ". ").nth(1).unwrap_or(raw).trim();
                    sink = raw.split("  [").next().unwrap_or(raw).trim().to_string();
                }
            }
        }
    }
    (vol, muted, label, sink)
}

fn sys_status() -> SysStatus {
    let (wifi_on, wifi_ssid, wifi_label) = wifi_status();
    let (bt_on, bt_label) = bt_status();
    let (vol, muted, vol_label, sink_name) = vol_status();
    SysStatus {
        wifi_label,
        wifi_on,
        wifi_ssid,
        bt_label,
        bt_on,
        vol,
        muted,
        vol_label,
        sink_name,
    }
}

fn exec_cmd(cmd: Cmd, tx: &mpsc::Sender<Msg>) {
    match cmd {
        Cmd::WifiToggle(on) => {
            let _ = run_cmd("nmcli", &["radio", "wifi", if on { "on" } else { "off" }]);
        }
        Cmd::WifiConnect(ssid) => {
            let _ = run_cmd("nmcli", &["dev", "wifi", "connect", &ssid]);
            let st = sys_status();
            let _ = tx.send(Msg::WifiList(wifi_list(&st.wifi_ssid)));
        }
        Cmd::WifiListReq => {
            let st = sys_status();
            let _ = tx.send(Msg::WifiList(wifi_list(&st.wifi_ssid)));
            return;
        }
        Cmd::BtToggle(on) => {
            let _ = run_cmd("bluetoothctl", &["power", if on { "on" } else { "off" }]);
        }
        Cmd::BtDevice(mac, connect) => {
            let _ = run_cmd(
                "bluetoothctl",
                &[if connect { "connect" } else { "disconnect" }, &mac],
            );
        }
        Cmd::BtScan => {
            let _ = run_cmd("bluetoothctl", &["scan", "on"]);
            std::thread::sleep(Duration::from_secs(8));
            let _ = run_cmd("bluetoothctl", &["scan", "off"]);
            let _ = tx.send(Msg::BtList(bt_list()));
            let _ = tx.send(Msg::Status(sys_status()));
            return;
        }
        Cmd::BtListReq => {
            let _ = tx.send(Msg::BtList(bt_list()));
            return;
        }
        Cmd::VolSet(v) => {
            let _ = run_cmd(
                "wpctl",
                &["set-volume", "@DEFAULT_AUDIO_SINK@", &format!("{:.2}", v.clamp(0.0, 1.0))],
            );
        }
        Cmd::VolMute => {
            let _ = run_cmd("wpctl", &["set-mute", "@DEFAULT_AUDIO_SINK@", "toggle"]);
        }
    }
    let _ = tx.send(Msg::Status(sys_status()));
}

const CSS: &str = r#"
window { background: transparent; }
.bar {
  background: rgba(24, 24, 37, 0.88);
  border-bottom: 1px solid rgba(183, 189, 248, 0.35);
  border-radius: 0 0 18px 18px;
  box-shadow: 0 8px 24px rgba(0, 0, 0, 0.35);
  padding: 0 10px;
}
.pill {
  background: rgba(205, 214, 244, 0.10);
  border-radius: 20px;
  padding: 3px 12px;
  margin: 6px 4px;
}
.pill-btn { border: none; box-shadow: none; }
.pill-btn:hover { background: rgba(205, 214, 244, 0.18); }
.pill-label { color: #cdd6f4; font-size: 13px; }
.clock-label { color: #cdd6f4; font-size: 13px; font-weight: 600; }
.hotspot { background: transparent; }
popover contents {
  background: rgba(30, 30, 46, 0.97);
  border: 1px solid rgba(183, 189, 248, 0.35);
  border-radius: 14px;
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.45);
}
.pop-box { padding: 10px; }
.pop-title { color: #cdd6f4; font-weight: 600; font-size: 13px; }
.pop-label { color: #a6adc8; font-size: 12px; }
.pop-row {
  background: rgba(205, 214, 244, 0.08);
  border-radius: 10px;
  padding: 6px 10px;
  color: #cdd6f4;
  border: none;
  box-shadow: none;
}
.pop-row:hover { background: rgba(205, 214, 244, 0.18); }
switch:checked { background: #b4befe; }
scale { min-width: 200px; }
scale trough { background: rgba(205, 214, 244, 0.15); border-radius: 4px; }
scale highlight { background: #b4befe; border-radius: 4px; }
"#;

#[derive(Default)]
struct Latest {
    status: SysStatus,
    weather_detail: String,
    wifi_list: Vec<WifiNet>,
    bt_list: Vec<BtDev>,
}

fn clear_box(b: &GtkBox) {
    while let Some(child) = b.first_child() {
        b.remove(&child);
    }
}

fn main() -> glib::ExitCode {
    let app = Application::builder()
        .application_id("dev.marcpartensky.marcbar")
        .build();

    app.connect_activate(move |app| {
        // CSS
        let provider = CssProvider::new();
        provider.load_from_string(CSS);
        if let Some(display) = gtk4::gdk::Display::default() {
            gtk4::StyleContext::add_provider_for_display(
                &display,
                &provider,
                gtk4::STYLE_PROVIDER_PRIORITY_APPLICATION,
            );
        }

        let state = Rc::new(RefCell::new(BarState {
            generation: 0,
            hide_timer: None,
            animating: false,
            pointer_over_bar: false,
            popover_open: false,
        }));
        let latest = Rc::new(RefCell::new(Latest::default()));

        // --- Command channel to the fast worker (system controls) ---
        let (cmd_tx, cmd_rx) = mpsc::channel::<Cmd>();
        let cmd_tx = Rc::new(cmd_tx);
        let (msg_tx, msg_rx) = mpsc::channel::<Msg>();

        // Fast worker: status every 5s + commands (nmcli/bluetoothctl/wpctl).
        {
            let tx = msg_tx.clone();
            std::thread::spawn(move || {
                let _ = tx.send(Msg::Status(sys_status()));
                loop {
                    match cmd_rx.recv_timeout(Duration::from_secs(5)) {
                        Ok(cmd) => exec_cmd(cmd, &tx),
                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            let _ = tx.send(Msg::Status(sys_status()));
                        }
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    }
                }
            });
        }

        // Slow worker: fin / usage / weather scripts every 5 min.
        {
            let tx = msg_tx.clone();
            std::thread::spawn(move || loop {
                let fin = run_script(&script_path("fin_status.py"));
                let usage = run_script(&script_path("usage_status.py"));
                let weather = run_script(&script_path("weather_status.py")).map(|text| {
                    let mut lines = text.lines();
                    let short = lines.next().unwrap_or("").to_string();
                    let detail = lines.collect::<Vec<_>>().join(" ");
                    (short, detail)
                });
                if tx
                    .send(Msg::Slow {
                        fin,
                        usage,
                        weather,
                    })
                    .is_err()
                {
                    return;
                }
                std::thread::sleep(Duration::from_secs(300));
            });
        }

        // --- Bar window (hidden until hover) ---
        let bar_win = ApplicationWindow::new(app);
        bar_win.set_decorated(false);
        layer_shell::init(&bar_win, "marcbar", layer_shell::KEYBOARD_ON_DEMAND);

        let fin_label = Label::new(Some("Solde …"));
        fin_label.add_css_class("pill-label");
        let clock_label = Label::new(None);
        clock_label.add_css_class("clock-label");
        let usage_label = Label::new(Some("IA …"));
        usage_label.add_css_class("pill-label");
        let weather_label = Label::new(Some("Météo …"));
        weather_label.add_css_class("pill-label");
        let wifi_label = Label::new(Some("Wi-Fi …"));
        wifi_label.add_css_class("pill-label");
        let bt_label = Label::new(Some("BT …"));
        bt_label.add_css_class("pill-label");
        let vol_label = Label::new(Some("Son …"));
        vol_label.add_css_class("pill-label");

        let bar_box = GtkBox::new(Orientation::Horizontal, 0);
        bar_box.add_css_class("bar");
        bar_box.set_height_request(BAR_HEIGHT);
        let fin_pill = pill(&fin_label);
        fin_pill.set_halign(gtk4::Align::Start);
        let clock_pill = pill(&clock_label);
        clock_label.set_halign(gtk4::Align::Center);
        let spacer_l = GtkBox::new(Orientation::Horizontal, 0);
        spacer_l.set_hexpand(true);
        let spacer_r = GtkBox::new(Orientation::Horizontal, 0);
        spacer_r.set_hexpand(true);
        let weather_btn = pill_button(&weather_label);
        weather_btn.set_halign(gtk4::Align::End);
        let wifi_btn = pill_button(&wifi_label);
        wifi_btn.set_halign(gtk4::Align::End);
        let bt_btn = pill_button(&bt_label);
        bt_btn.set_halign(gtk4::Align::End);
        let vol_btn = pill_button(&vol_label);
        vol_btn.set_halign(gtk4::Align::End);
        let usage_pill = pill(&usage_label);
        usage_pill.set_halign(gtk4::Align::End);
        bar_box.append(&fin_pill);
        bar_box.append(&spacer_l);
        bar_box.append(&clock_pill);
        bar_box.append(&spacer_r);
        bar_box.append(&weather_btn);
        bar_box.append(&wifi_btn);
        bar_box.append(&bt_btn);
        bar_box.append(&vol_btn);
        bar_box.append(&usage_pill);
        bar_win.set_child(Some(&bar_box));

        // --- Hotspot window (5px strip at the top edge) ---
        let hot_win = ApplicationWindow::new(app);
        hot_win.set_decorated(false);
        layer_shell::init(&hot_win, "marcbar-hotspot", layer_shell::KEYBOARD_NONE);
        let hot_box = GtkBox::new(Orientation::Horizontal, 0);
        hot_box.add_css_class("hotspot");
        hot_box.set_height_request(5);
        hot_win.set_child(Some(&hot_box));

        // Pointer wiring: enter hotspot -> show; enter bar -> cancel
        // hide; leave bar -> hide after HIDE_DELAY_MS (unless a
        // popover is open).
        let hot_motion = gtk4::EventControllerMotion::new();
        let (bar_for_hot, state_for_hot) = (bar_win.clone(), state.clone());
        hot_motion.connect_enter(move |_, x, y| {
            if debug_on() {
                eprintln!("marcbar: hotspot enter x={x:.0} y={y:.0}");
            }
            show_bar(bar_for_hot.clone(), state_for_hot.clone());
        });
        hot_box.add_controller(hot_motion);

        let bar_motion = gtk4::EventControllerMotion::new();
        let state_for_bar = state.clone();
        bar_motion.connect_enter(move |_, x, y| {
            if debug_on() {
                eprintln!("marcbar: bar enter x={x:.0} y={y:.0}");
            }
            let mut st = state_for_bar.borrow_mut();
            st.pointer_over_bar = true;
            if let Some(id) = st.hide_timer.take() {
                id.remove();
            }
        });
        let (bar_for_leave, state_for_leave) = (bar_win.clone(), state.clone());
        bar_motion.connect_leave(move |_| {
            if debug_on() {
                eprintln!("marcbar: bar leave");
            }
            state_for_leave.borrow_mut().pointer_over_bar = false;
            schedule_hide(bar_for_leave.clone(), state_for_leave.clone());
        });
        bar_box.add_controller(bar_motion);

        hot_win.show();

        // --- Popovers ---
        // Weather
        let weather_detail_label = Label::new(Some("…"));
        weather_detail_label.add_css_class("pop-label");
        weather_detail_label.set_xalign(0.0);
        let weather_note = Label::new(Some("Position détectée par IP · Open-Meteo"));
        weather_note.add_css_class("pop-label");
        weather_note.set_xalign(0.0);
        let weather_box = GtkBox::new(Orientation::Vertical, 6);
        weather_box.add_css_class("pop-box");
        let wt = Label::new(Some("Météo"));
        wt.add_css_class("pop-title");
        wt.set_xalign(0.0);
        weather_box.append(&wt);
        weather_box.append(&weather_detail_label);
        weather_box.append(&weather_note);
        let weather_pop = make_popover(&weather_btn, &weather_box, state.clone(), bar_win.clone());
        {
            let (pop, st, detail) = (weather_pop.clone(), state.clone(), weather_detail_label.clone());
            let latest2 = latest.clone();
            weather_btn.connect_clicked(move |_| {
                eprintln!("marcbar: weather pill clicked");
                detail.set_text(&latest2.borrow().weather_detail);
                st.borrow_mut().popover_open = true;
                pop.popup();
            });
        }

        // Wi-Fi
        let wifi_switch = Switch::new();
        let wifi_suppress = Rc::new(Cell::new(false));
        {
            let (tx, suppress) = (cmd_tx.clone(), wifi_suppress.clone());
            wifi_switch.connect_active_notify(move |sw| {
                if !suppress.get() {
                    let _ = tx.send(Cmd::WifiToggle(sw.is_active()));
                }
            });
        }
        let wifi_status_label = Label::new(Some("…"));
        wifi_status_label.add_css_class("pop-label");
        wifi_status_label.set_xalign(0.0);
        let wifi_list_box = GtkBox::new(Orientation::Vertical, 4);
        let wifi_box = GtkBox::new(Orientation::Vertical, 6);
        wifi_box.add_css_class("pop-box");
        let wtitle_row = GtkBox::new(Orientation::Horizontal, 6);
        let wt2 = Label::new(Some("Wi-Fi"));
        wt2.add_css_class("pop-title");
        wt2.set_hexpand(true);
        wt2.set_xalign(0.0);
        wtitle_row.append(&wt2);
        wtitle_row.append(&wifi_switch);
        wifi_box.append(&wtitle_row);
        wifi_box.append(&wifi_status_label);
        wifi_box.append(&wifi_list_box);
        let wifi_refresh = Button::with_label("Rechercher");
        wifi_refresh.add_css_class("pop-row");
        {
            let tx = cmd_tx.clone();
            wifi_refresh.connect_clicked(move |_| {
                let _ = tx.send(Cmd::WifiListReq);
            });
        }
        wifi_box.append(&wifi_refresh);
        let wifi_pop = make_popover(&wifi_btn, &wifi_box, state.clone(), bar_win.clone());
        {
            let (pop, st, tx) = (wifi_pop.clone(), state.clone(), cmd_tx.clone());
            let sw_suppress = wifi_suppress.clone();
            let sw = wifi_switch.clone();
            let latest2 = latest.clone();
            wifi_btn.connect_clicked(move |_| {
                eprintln!("marcbar: wifi pill clicked");
                sw_suppress.set(true);
                sw.set_active(latest2.borrow().status.wifi_on);
                sw_suppress.set(false);
                st.borrow_mut().popover_open = true;
                let _ = tx.send(Cmd::WifiListReq);
                pop.popup();
            });
        }

        // Bluetooth
        let bt_switch = Switch::new();
        let bt_suppress = Rc::new(Cell::new(false));
        {
            let (tx, suppress) = (cmd_tx.clone(), bt_suppress.clone());
            bt_switch.connect_active_notify(move |sw| {
                if !suppress.get() {
                    let _ = tx.send(Cmd::BtToggle(sw.is_active()));
                }
            });
        }
        let bt_status_label = Label::new(Some("…"));
        bt_status_label.add_css_class("pop-label");
        bt_status_label.set_xalign(0.0);
        let bt_list_box = GtkBox::new(Orientation::Vertical, 4);
        let bt_box = GtkBox::new(Orientation::Vertical, 6);
        bt_box.add_css_class("pop-box");
        let btitle_row = GtkBox::new(Orientation::Horizontal, 6);
        let bt2 = Label::new(Some("Bluetooth"));
        bt2.add_css_class("pop-title");
        bt2.set_hexpand(true);
        bt2.set_xalign(0.0);
        btitle_row.append(&bt2);
        btitle_row.append(&bt_switch);
        bt_box.append(&btitle_row);
        bt_box.append(&bt_status_label);
        bt_box.append(&bt_list_box);
        let bt_scan = Button::with_label("Rechercher des appareils");
        bt_scan.add_css_class("pop-row");
        {
            let tx = cmd_tx.clone();
            bt_scan.connect_clicked(move |_| {
                let _ = tx.send(Cmd::BtScan);
            });
        }
        bt_box.append(&bt_scan);
        let bt_pop = make_popover(&bt_btn, &bt_box, state.clone(), bar_win.clone());
        {
            let (pop, st, tx) = (bt_pop.clone(), state.clone(), cmd_tx.clone());
            let sw_suppress = bt_suppress.clone();
            let sw = bt_switch.clone();
            let latest2 = latest.clone();
            bt_btn.connect_clicked(move |_| {
                eprintln!("marcbar: bt pill clicked");
                sw_suppress.set(true);
                sw.set_active(latest2.borrow().status.bt_on);
                sw_suppress.set(false);
                st.borrow_mut().popover_open = true;
                let _ = tx.send(Cmd::BtListReq);
                pop.popup();
            });
        }

        // Volume
        let vol_scale = Scale::new(
            Orientation::Horizontal,
            Some(&Adjustment::new(0.0, 0.0, 1.0, 0.01, 0.1, 0.0)),
        );
        vol_scale.set_draw_value(false);
        vol_scale.set_hexpand(true);
        let vol_suppress = Rc::new(Cell::new(false));
        {
            let (tx, suppress) = (cmd_tx.clone(), vol_suppress.clone());
            vol_scale.connect_value_changed(move |s| {
                if !suppress.get() {
                    let _ = tx.send(Cmd::VolSet(s.value()));
                }
            });
        }
        let vol_sink_label = Label::new(Some("…"));
        vol_sink_label.add_css_class("pop-label");
        vol_sink_label.set_xalign(0.0);
        let vol_mute_btn = Button::with_label("Couper le son");
        vol_mute_btn.add_css_class("pop-row");
        {
            let tx = cmd_tx.clone();
            vol_mute_btn.connect_clicked(move |_| {
                let _ = tx.send(Cmd::VolMute);
            });
        }
        let vol_box = GtkBox::new(Orientation::Vertical, 6);
        vol_box.add_css_class("pop-box");
        let vt = Label::new(Some("Son"));
        vt.add_css_class("pop-title");
        vt.set_xalign(0.0);
        vol_box.append(&vt);
        vol_box.append(&vol_sink_label);
        vol_box.append(&vol_scale);
        vol_box.append(&vol_mute_btn);
        let vol_pop = make_popover(&vol_btn, &vol_box, state.clone(), bar_win.clone());
        {
            let (pop, st) = (vol_pop.clone(), state.clone());
            let suppress = vol_suppress.clone();
            let scale = vol_scale.clone();
            let latest2 = latest.clone();
            vol_btn.connect_clicked(move |_| {
                eprintln!("marcbar: vol pill clicked");
                suppress.set(true);
                scale.set_value(latest2.borrow().status.vol);
                suppress.set(false);
                st.borrow_mut().popover_open = true;
                pop.popup();
            });
        }

        // --- Clock (1s tick, main thread) ---
        let update_clock = {
            let clock_label = clock_label.clone();
            move || {
                if let Ok(now) = glib::DateTime::now_local() {
                    if let Ok(text) = now.format("%a %d %b · %H:%M") {
                        clock_label.set_text(&text);
                    }
                }
                glib::ControlFlow::Continue
            }
        };
        update_clock();
        glib::timeout_add_local(Duration::from_secs(1), update_clock);

        // --- Incoming worker messages (250ms poll on the main loop) ---
        let fin2 = fin_label.clone();
        let usage2 = usage_label.clone();
        let weather2 = weather_label.clone();
        let wifi2 = wifi_label.clone();
        let bt2l = bt_label.clone();
        let vol2 = vol_label.clone();
        let wifi_status2 = wifi_status_label.clone();
        let bt_status2 = bt_status_label.clone();
        let vol_sink2 = vol_sink_label.clone();
        let vol_mute2 = vol_mute_btn.clone();
        let wifi_list2 = wifi_list_box.clone();
        let bt_list2 = bt_list_box.clone();
        let cmd_tx2 = cmd_tx.clone();
        let latest2 = latest.clone();
        let wifi_suppress2 = wifi_suppress.clone();
        let wifi_sw2 = wifi_switch.clone();
        let bt_suppress2 = bt_suppress.clone();
        let bt_sw2 = bt_switch.clone();
        let vol_suppress2 = vol_suppress.clone();
        let vol_scale2 = vol_scale.clone();
        glib::timeout_add_local(Duration::from_millis(250), move || {
            while let Ok(msg) = msg_rx.try_recv() {
                match msg {
                    Msg::Slow {
                        fin,
                        usage,
                        weather,
                    } => {
                        if let Some(text) = fin {
                            fin2.set_text(&text);
                        }
                        if let Some(text) = usage {
                            usage2.set_text(&text);
                        }
                        if let Some((short, detail)) = weather {
                            weather2.set_text(&short);
                            latest2.borrow_mut().weather_detail = detail;
                        }
                    }
                    Msg::Status(st) => {
                        wifi2.set_text(&st.wifi_label);
                        bt2l.set_text(&st.bt_label);
                        vol2.set_text(&st.vol_label);
                        wifi_status2.set_text(&st.wifi_label);
                        bt_status2.set_text(&st.bt_label);
                        vol_sink2.set_text(if st.sink_name.is_empty() {
                            "Sortie audio par défaut"
                        } else {
                            &st.sink_name
                        });
                        vol_mute2.set_label(if st.muted { "Réactiver le son" } else { "Couper le son" });
                        wifi_suppress2.set(true);
                        wifi_sw2.set_active(st.wifi_on);
                        wifi_suppress2.set(false);
                        bt_suppress2.set(true);
                        bt_sw2.set_active(st.bt_on);
                        bt_suppress2.set(false);
                        if !st.muted {
                            vol_suppress2.set(true);
                            vol_scale2.set_value(st.vol);
                            vol_suppress2.set(false);
                        }
                        latest2.borrow_mut().status = st;
                    }
                    Msg::WifiList(nets) => {
                        eprintln!("marcbar: wifi list {} nets", nets.len());
                        clear_box(&wifi_list2);
                        for net in &nets {
                            let txt = if net.connected {
                                format!("{} · {}% · connecté", net.ssid, net.signal)
                            } else if net.security.is_empty() || net.security == "--" {
                                format!("{} · {}%", net.ssid, net.signal)
                            } else {
                                format!("{} · {}% · {}", net.ssid, net.signal, net.security)
                            };
                            let row = Button::with_label(&txt);
                            row.add_css_class("pop-row");
                            let (tx, ssid) = (cmd_tx2.clone(), net.ssid.clone());
                            row.connect_clicked(move |_| {
                                let _ = tx.send(Cmd::WifiConnect(ssid.clone()));
                            });
                            wifi_list2.append(&row);
                        }
                        latest2.borrow_mut().wifi_list = nets;
                    }
                    Msg::BtList(devs) => {
                        eprintln!("marcbar: bt list {} devs", devs.len());
                        clear_box(&bt_list2);
                        for dev in &devs {
                            let txt = if dev.connected {
                                format!("{} · connecté", dev.name)
                            } else {
                                dev.name.clone()
                            };
                            let row = Button::with_label(&txt);
                            row.add_css_class("pop-row");
                            let (tx, mac, conn) = (cmd_tx2.clone(), dev.mac.clone(), dev.connected);
                            row.connect_clicked(move |_| {
                                let _ = tx.send(Cmd::BtDevice(mac.clone(), !conn));
                            });
                            bt_list2.append(&row);
                        }
                        latest2.borrow_mut().bt_list = devs;
                    }
                }
            }
            glib::ControlFlow::Continue
        });
    });

    app.run()
}
