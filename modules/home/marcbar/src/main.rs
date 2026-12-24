//! marcbar: a macOS-style menu bar for niri (GTK4 + gtk4-layer-shell).
//!
//! Two layer-shell windows:
//! - an invisible 5px strip on the top edge: when the pointer enters it, the
//!   bar slides in;
//! - the bar. Only the weather, the date, the time and the battery are
//!   written out; finances, AI usage, Wi-Fi, Bluetooth, sound and screen are
//!   line icons (src/icons.rs).
//!
//! Hovering an item opens its panel (settings, not just a tooltip), hovering
//! the next one switches to it, leaving bar and panel closes both. Panels are
//! non-autohide popovers: a grabbing popover would swallow the hover of the
//! other icons.
//!
//! System state (src/sys.rs) is read off the main thread every 1.5 s, and
//! only while the bar is on screen: hidden, the bar only refreshes the three
//! feeds of src/feeds.rs (weather, finances, AI usage), every 5 min.
//!
//! The bar is on the top layer: the strip is out of reach under a fullscreen
//! window. MARCBAR_DEBUG=1 logs the hover events.

mod feeds;
mod icons;
mod panels;
mod sys;

use gtk4::glib;
use gtk4::prelude::*;
use gtk4::{
    Align, Application, ApplicationWindow, Box as GtkBox, Button, CenterBox, CssProvider, Label,
    Orientation, Popover, PositionType, Revealer, RevealerTransitionType,
};
use icons::{Icon, IconView};
use panels::Panels;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::mpsc;
use std::time::Duration;
use sys::{Action, PanelId, Slider, Status, Weather};

// ---------------------------------------------------------------------------
// gtk4-layer-shell FFI (wmww fork, symbols gtk_layer_*)
// Enum values from gtk4-layer-shell.h:
//   GtkLayerShellLayer:  BACKGROUND=0 BOTTOM=1 TOP=2 OVERLAY=3
//   GtkLayerShellEdge:   LEFT=0 RIGHT=1 TOP=2 BOTTOM=3
//   GtkLayerShellKeyboardMode: NONE=0 EXCLUSIVE=1 ON_DEMAND=2
// ---------------------------------------------------------------------------
mod layer_shell {
    use gtk4::glib::translate::ToGlibPtr;
    use gtk4::prelude::*;
    use gtk4::ApplicationWindow;
    use std::ffi::CString;
    use std::os::raw::{c_char, c_int, c_void};

    #[link(name = "gtk4-layer-shell")]
    unsafe extern "C" {
        fn gtk_layer_init_for_window(window: *mut c_void);
        fn gtk_layer_set_layer(window: *mut c_void, layer: c_int);
        fn gtk_layer_set_anchor(window: *mut c_void, edge: c_int, value: c_int);
        fn gtk_layer_set_exclusive_zone(window: *mut c_void, zone: c_int);
        fn gtk_layer_set_keyboard_mode(window: *mut c_void, mode: c_int);
        fn gtk_layer_set_namespace(window: *mut c_void, name_space: *const c_char);
    }

    const LAYER_TOP: c_int = 2;
    const LEFT: c_int = 0;
    const RIGHT: c_int = 1;
    const TOP: c_int = 2;
    pub const KEYBOARD_NONE: c_int = 0;
    pub const KEYBOARD_ON_DEMAND: c_int = 2;

    fn raw(window: &ApplicationWindow) -> *mut c_void {
        let ptr: *mut gtk4::ffi::GtkWindow = window.upcast_ref::<gtk4::Window>().to_glib_none().0;
        ptr as *mut c_void
    }

    pub fn init(window: &ApplicationWindow, namespace: &str, keyboard_mode: c_int) {
        let ns = CString::new(namespace).expect("namespace without nul");
        let ptr = raw(window);
        unsafe {
            gtk_layer_init_for_window(ptr);
            gtk_layer_set_layer(ptr, LAYER_TOP);
            for edge in [LEFT, RIGHT, TOP] {
                gtk_layer_set_anchor(ptr, edge, 1);
            }
            gtk_layer_set_exclusive_zone(ptr, 0);
            gtk_layer_set_keyboard_mode(ptr, keyboard_mode);
            gtk_layer_set_namespace(ptr, ns.as_ptr());
        }
    }
}

const BAR_HEIGHT: i32 = 34;
const HOTSPOT_HEIGHT: i32 = 5;
const SHOW_MS: u32 = 150;
const HIDE_MS: u32 = 120;
/// Grace period after the pointer left bar and panel.
const HIDE_DELAY: Duration = Duration::from_millis(280);
/// Same when the bar replaced the strip under a still pointer: some compositors
/// only tell the bar about it at the next motion.
const UNSEEN_DELAY: Duration = Duration::from_millis(2500);
/// Hover time before a panel opens, then before switching to another one.
const OPEN_DELAY: Duration = Duration::from_millis(90);
const SWITCH_DELAY: Duration = Duration::from_millis(50);
const REFRESH: Duration = Duration::from_millis(1500);
const FEEDS_EVERY: Duration = Duration::from_secs(300);
const FEEDS_RETRY: Duration = Duration::from_secs(20);

fn debug(what: impl FnOnce() -> String) {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if *ON.get_or_init(|| std::env::var_os("MARCBAR_DEBUG").is_some()) {
        eprintln!("marcbar: {}", what());
    }
}

/// What the status thread is asked for.
pub enum Watch {
    Refresh,
    Visible(bool),
    Panel(Option<PanelId>),
}

/// Handles to the worker threads, shared by the panels.
pub struct Workers {
    watch: mpsc::Sender<Watch>,
    slide: mpsc::Sender<(Slider, f64)>,
}

impl Workers {
    /// Run an action in its own thread (a Wi-Fi join can take 30 s), then
    /// refresh. `done` runs on the main thread with the outcome.
    pub fn act(&self, action: Action, done: impl FnOnce(Result<(), String>) + 'static) {
        let watch = self.watch.clone();
        // `done` holds widgets, it stays on the main thread: only a key travels.
        let key = DONE.with(|d| d.borrow_mut().put(Box::new(done)));
        std::thread::spawn(move || {
            let result = sys::act(action);
            let _ = watch.send(Watch::Refresh);
            glib::idle_add_once(move || {
                let done = DONE.with(|d| d.borrow_mut().take(key));
                if let Some(done) = done {
                    done(result);
                }
            });
        });
    }

    pub fn slide(&self, slider: Slider, value: f64) {
        let _ = self.slide.send((slider, value));
    }

    pub fn refresh(&self) {
        let _ = self.watch.send(Watch::Refresh);
    }
}

type Done = Box<dyn FnOnce(Result<(), String>)>;

#[derive(Default)]
struct Pending {
    next: u64,
    jobs: std::collections::HashMap<u64, Done>,
}

impl Pending {
    fn put(&mut self, done: Done) -> u64 {
        self.next += 1;
        self.jobs.insert(self.next, done);
        self.next
    }
    fn take(&mut self, key: u64) -> Option<Done> {
        self.jobs.remove(&key)
    }
}

thread_local! {
    static DONE: RefCell<Pending> = RefCell::default();
    static BAR: RefCell<Option<Rc<Bar>>> = const { RefCell::new(None) };
}

/// Deliver worker data to the bar, on the main thread.
fn deliver(f: impl FnOnce(&Rc<Bar>) + Send + 'static) {
    glib::idle_add_once(move || {
        if let Some(bar) = BAR.with(|b| b.borrow().clone()) {
            f(&bar);
        }
    });
}

fn start_status_thread(rx: mpsc::Receiver<Watch>) {
    std::thread::spawn(move || {
        let (mut visible, mut panel) = (false, None);
        loop {
            // Hidden: sleep until something happens.
            let mut next = if visible {
                rx.recv_timeout(REFRESH)
            } else {
                rx.recv().map_err(|_| mpsc::RecvTimeoutError::Disconnected)
            };
            while let Ok(watch) = next {
                match watch {
                    Watch::Refresh => {}
                    Watch::Visible(v) => visible = v,
                    Watch::Panel(p) => panel = p,
                }
                next = rx.try_recv().map_err(|_| mpsc::RecvTimeoutError::Timeout);
            }
            if matches!(next, Err(mpsc::RecvTimeoutError::Disconnected)) {
                return;
            }
            if visible {
                let status = sys::status(panel);
                deliver(move |bar| bar.apply(&status));
            }
        }
    });
}

fn start_slide_thread(rx: mpsc::Receiver<(Slider, f64)>) {
    std::thread::spawn(move || {
        while let Ok(first) = rx.recv() {
            // A drag sends dozens of positions: only the last one counts.
            let mut latest = vec![first];
            while let Ok((slider, value)) = rx.try_recv() {
                latest.retain(|(s, _)| *s != slider);
                latest.push((slider, value));
            }
            for (slider, value) in latest {
                sys::slide(slider, value);
            }
        }
    });
}

/// One thread per feed: a slow one never delays the others.
fn start_feed_threads() {
    fn poll<T: Send + 'static>(
        name: &'static str,
        fetch: impl Fn() -> Result<T, Box<dyn std::error::Error + Send + Sync>> + Send + 'static,
        apply: impl Fn(&Rc<Bar>, Option<T>) + Copy + Send + 'static,
    ) {
        std::thread::spawn(move || loop {
            let result = fetch();
            // No network yet at login: try again soon instead of in 5 min.
            let pause = if result.is_ok() { FEEDS_EVERY } else { FEEDS_RETRY };
            if let Err(e) = &result {
                eprintln!("marcbar: {name}: {e}");
            }
            deliver(move |bar| apply(bar, result.ok()));
            std::thread::sleep(pause);
        });
    }
    poll("weather", feeds::weather, |bar, w| {
        if let Some(w) = w {
            bar.apply_weather(&w);
        }
    });
    poll("finances", feeds::finances, |bar, r| bar.panels.set_rows(PanelId::Finance, r));
    poll("usage", feeds::usage, |bar, r| bar.panels.set_rows(PanelId::Usage, r));
}

struct Entry {
    id: PanelId,
    button: Button,
    popover: Popover,
}

struct Bar {
    window: ApplicationWindow,
    hotspot: ApplicationWindow,
    slide: Revealer,
    workers: Rc<Workers>,
    panels: Rc<Panels>,
    entries: Vec<Entry>,
    weather_icon: IconView,
    weather_temp: Label,
    weather_text: Label,
    clock: Label,
    wifi: IconView,
    bluetooth: IconView,
    sound: IconView,
    battery: IconView,
    battery_text: Label,
    visible: Cell<bool>,
    over_bar: Cell<bool>,
    over_panel: Cell<bool>,
    open: Cell<Option<PanelId>>,
    hide_timer: RefCell<Option<glib::SourceId>>,
    hover_timer: RefCell<Option<glib::SourceId>>,
}

impl Bar {
    fn entry(&self, id: PanelId) -> &Entry {
        self.entries.iter().find(|e| e.id == id).expect("every PanelId has an entry")
    }

    // --- Slide in and out ---

    /// The slide is over, in either direction.
    fn slid(self: &Rc<Self>) {
        let shown = self.slide.is_child_revealed();
        if shown != self.visible.get() {
            return; // reversed midway, the other end is still to come
        }
        // One of the two at a time. The strip lies over the bar: left in
        // place, it would take the hover of a pointer pushed against the top
        // edge, where icons are the easiest to reach.
        self.window.set_visible(shown);
        self.hotspot.set_visible(!shown);
        if shown && !self.over_bar.get() && !self.over_panel.get() {
            self.hide_after(UNSEEN_DELAY);
        }
    }

    fn show(self: &Rc<Self>) {
        self.cancel_hide();
        if self.visible.replace(true) {
            return;
        }
        let _ = self.workers.watch.send(Watch::Visible(true));
        self.tick();
        self.window.set_visible(true);
        self.slide.set_transition_duration(SHOW_MS);
        self.slide.set_reveal_child(true);
    }

    fn hide(self: &Rc<Self>) {
        self.open_panel(None);
        if self.visible.replace(false) {
            let _ = self.workers.watch.send(Watch::Visible(false));
            self.slide.set_transition_duration(HIDE_MS);
            self.slide.set_reveal_child(false);
        }
    }

    fn cancel_hide(&self) {
        if let Some(id) = self.hide_timer.take() {
            id.remove();
        }
    }

    fn schedule_hide(self: &Rc<Self>) {
        self.hide_after(HIDE_DELAY);
    }

    fn hide_after(self: &Rc<Self>, delay: Duration) {
        self.cancel_hide();
        let bar = self.clone();
        self.hide_timer.replace(Some(glib::timeout_add_local_once(delay, move || {
            bar.hide_timer.take();
            if bar.over_bar.get() || bar.over_panel.get() {
                return;
            }
            // Dragging a slider past the edge, or a Wi-Fi join in progress.
            if bar.dragging() || bar.panels.holding(bar.open.get()) {
                bar.schedule_hide();
            } else {
                bar.hide();
            }
        })));
    }

    fn dragging(&self) -> bool {
        WidgetExt::display(&self.window)
            .default_seat()
            .and_then(|seat| seat.pointer())
            .is_some_and(|p| p.modifier_state().contains(gtk4::gdk::ModifierType::BUTTON1_MASK))
    }

    fn pointer(self: &Rc<Self>, side: &Cell<bool>, inside: bool) {
        side.set(inside);
        if self.over_bar.get() || self.over_panel.get() {
            self.cancel_hide();
        } else {
            self.schedule_hide();
        }
    }

    // --- Panels ---

    fn hover(self: &Rc<Self>, id: PanelId) {
        self.cancel_hover();
        if self.open.get() == Some(id) {
            return;
        }
        let delay = if self.open.get().is_some() { SWITCH_DELAY } else { OPEN_DELAY };
        let bar = self.clone();
        self.hover_timer.replace(Some(glib::timeout_add_local_once(delay, move || {
            bar.hover_timer.take();
            if bar.visible.get() && !bar.slide.is_child_revealed() {
                // Still sliding in: the panel would open at the wrong height.
                bar.hover(id);
            } else if bar.visible.get() && !bar.dragging() && !bar.panels.typing() {
                bar.open_panel(Some(id));
            }
        })));
    }

    fn cancel_hover(&self) {
        if let Some(id) = self.hover_timer.take() {
            id.remove();
        }
    }

    fn open_panel(&self, id: Option<PanelId>) {
        self.cancel_hover();
        let before = self.open.replace(id);
        if before == id {
            return;
        }
        debug(|| format!("panel {before:?} -> {id:?}"));
        let _ = self.workers.watch.send(Watch::Panel(id));
        if let Some(old) = before {
            let old = self.entry(old);
            old.button.remove_css_class("open");
            old.popover.popdown();
            self.over_panel.set(false);
        }
        if let Some(new) = id {
            self.panels.opening(new);
            let new = self.entry(new);
            new.button.add_css_class("open");
            new.popover.popup();
        }
    }

    // --- Data ---

    fn tick(&self) {
        if let Ok(now) = glib::DateTime::now_local() {
            let text = format!(
                "{} {} {}   {:02}:{:02}",
                panels::capitalized(panels::WEEKDAYS[now.day_of_week() as usize - 1]),
                panels::day_number(now.day_of_month()),
                panels::MONTHS[now.month() as usize - 1],
                now.hour(),
                now.minute()
            );
            if self.clock.text() != text {
                self.clock.set_text(&text);
            }
        }
    }

    fn apply(&self, s: &Status) {
        self.wifi.set(if s.wifi.on && !s.wifi.ssid.is_empty() {
            Icon::Wifi(s.wifi.bars())
        } else if s.wifi.wired {
            Icon::Ethernet
        } else if s.wifi.on {
            Icon::Wifi(0)
        } else {
            Icon::WifiOff
        });
        self.bluetooth.set(if s.bt_on { Icon::Bluetooth } else { Icon::BluetoothOff });
        self.bluetooth.area.set_opacity(if s.bt_on && s.bt_connected == 0 { 0.6 } else { 1.0 });
        self.sound.set(panels::volume_icon(&s.audio));
        // tower has neither battery nor backlight.
        let battery = self.entry(PanelId::Battery);
        battery.button.set_visible(s.battery.is_some());
        if let Some(b) = &s.battery {
            self.battery.set(Icon::Battery { pct: b.pct, charging: b.charging });
            self.battery_text.set_text(&format!("{} %", b.pct));
            for (class, on) in [("alert", b.pct <= 20 && !b.plugged), ("charging", b.charging)] {
                if on {
                    battery.button.add_css_class(class);
                } else {
                    battery.button.remove_css_class(class);
                }
            }
        }
        self.panels.apply(s);
    }

    fn apply_weather(&self, w: &Weather) {
        self.weather_icon.set(Icon::Weather(w.code, w.day));
        self.weather_temp.set_text(&format!("{}°", w.temp));
        self.weather_text.set_text(&format!(
            "{}  ·  ressenti {}°  ·  {}° / {}°  ·  pluie {} %  ·  vent {} km/h  ·  humidité {} %  ·  {}",
            sys::condition(w.code), w.feels, w.min, w.max, w.rain, w.wind, w.humidity, w.city
        ));
        self.panels.apply_weather(w);
    }
}

fn item(children: &[&gtk4::Widget]) -> Button {
    let row = GtkBox::new(Orientation::Horizontal, 7);
    for child in children {
        row.append(*child);
    }
    let button = Button::new();
    button.set_child(Some(&row));
    button.add_css_class("item");
    button.set_focus_on_click(false);
    button
}

fn activate(app: &Application) {
    if let Some(display) = gtk4::gdk::Display::default() {
        let provider = CssProvider::new();
        provider.load_from_string(include_str!("style.css"));
        // Above ~/.config/gtk-4.0/gtk.css (Catppuccin), which would otherwise
        // restyle the switches, sliders and popovers.
        gtk4::style_context_add_provider_for_display(
            &display,
            &provider,
            gtk4::STYLE_PROVIDER_PRIORITY_USER + 1,
        );
    }

    let (watch, watch_rx) = mpsc::channel();
    let (slide, slide_rx) = mpsc::channel();
    let workers = Rc::new(Workers { watch, slide });
    let panels = Panels::new(workers.clone());

    let window = ApplicationWindow::new(app);
    window.add_css_class("marcbar");
    window.set_decorated(false);
    // On demand: the Wi-Fi password field needs the keyboard once clicked.
    layer_shell::init(&window, "marcbar", layer_shell::KEYBOARD_ON_DEMAND);

    let text = |class: &str, text: &str| {
        let label = Label::new(Some(text));
        label.add_css_class(class);
        label
    };
    let weather_icon = IconView::new(Icon::Weather(3, true), 18);
    let weather_temp = text("strong", "…");
    let weather_text = text("soft", "Météo");
    weather_text.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    let clock = text("strong", "");
    let battery = IconView::new(Icon::Battery { pct: 0, charging: false }, 23);
    let battery_text = text("strong", "");
    let wifi = IconView::new(Icon::Wifi(0), 17);
    let bluetooth = IconView::new(Icon::Bluetooth, 17);
    let sound = IconView::new(Icon::Volume(0), 17);

    let mut entries: Vec<Entry> = Vec::new();
    let mut add = |id: PanelId, children: &[&gtk4::Widget]| {
        let button = item(children);
        let popover = Popover::new();
        popover.add_css_class("panel");
        popover.set_parent(&button);
        popover.set_position(PositionType::Bottom);
        popover.set_has_arrow(false);
        popover.set_autohide(false);
        popover.set_offset(0, 6);
        popover.set_child(Some(panels.content(id)));
        if id == PanelId::Weather {
            // Its item is wide: the panel follows the left edge, not the middle.
            popover.set_halign(Align::Start);
        }
        entries.push(Entry { id, button: button.clone(), popover });
        button
    };

    let left = GtkBox::new(Orientation::Horizontal, 0);
    left.append(&add(
        PanelId::Weather,
        &[weather_icon.area.upcast_ref(), weather_temp.upcast_ref(), weather_text.upcast_ref()],
    ));
    let middle = add(PanelId::Clock, &[clock.upcast_ref()]);
    let right = GtkBox::new(Orientation::Horizontal, 0);
    right.set_halign(Align::End);
    let wallet = IconView::new(Icon::Wallet, 17);
    let spark = IconView::new(Icon::Spark, 17);
    let screen = IconView::new(Icon::Brightness, 17);
    for (id, icon) in [
        (PanelId::Finance, &wallet),
        (PanelId::Usage, &spark),
        (PanelId::Screen, &screen),
        (PanelId::Sound, &sound),
        (PanelId::Bluetooth, &bluetooth),
        (PanelId::Wifi, &wifi),
    ] {
        right.append(&add(id, &[icon.area.upcast_ref()]));
    }
    let battery_item = add(PanelId::Battery, &[battery.area.upcast_ref(), battery_text.upcast_ref()]);
    battery_item.set_visible(false);
    right.append(&battery_item);

    let row = CenterBox::new();
    row.add_css_class("bar");
    row.set_height_request(BAR_HEIGHT);
    row.set_start_widget(Some(&left));
    row.set_center_widget(Some(&middle));
    row.set_end_widget(Some(&right));
    // The window stays put and its content slides. Moving the window itself (a
    // negative layer-shell margin) stalls: GTK waits for a frame event that a
    // surface parked above the screen does not get, so nothing is committed.
    let slide = Revealer::new();
    slide.set_transition_type(RevealerTransitionType::SlideDown);
    slide.set_valign(Align::Start);
    slide.set_hexpand(true);
    slide.set_child(Some(&row));
    let frame = GtkBox::new(Orientation::Horizontal, 0);
    frame.set_size_request(1, BAR_HEIGHT);
    frame.append(&slide);
    window.set_child(Some(&frame));

    let hotspot = ApplicationWindow::new(app);
    hotspot.add_css_class("marcbar-hotspot");
    hotspot.set_decorated(false);
    layer_shell::init(&hotspot, "marcbar-hotspot", layer_shell::KEYBOARD_NONE);
    let strip = GtkBox::new(Orientation::Horizontal, 0);
    // GTK falls back to 200x200 when either natural size is 0: without the
    // width, the strip would cover the top 200px of the screen.
    strip.set_size_request(1, HOTSPOT_HEIGHT);
    hotspot.set_child(Some(&strip));

    let bar = Rc::new(Bar {
        window,
        hotspot: hotspot.clone(),
        slide,
        workers,
        panels,
        entries,
        weather_icon,
        weather_temp,
        weather_text,
        clock,
        wifi,
        bluetooth,
        sound,
        battery,
        battery_text,
        visible: Cell::new(false),
        over_bar: Cell::new(false),
        over_panel: Cell::new(false),
        open: Cell::new(None),
        hide_timer: RefCell::default(),
        hover_timer: RefCell::default(),
    });
    BAR.with(|b| b.replace(Some(bar.clone())));

    let b = bar.clone();
    bar.slide.connect_child_revealed_notify(move |_| b.slid());

    let track = |widget: &gtk4::Widget, on: Rc<dyn Fn(bool)>| {
        let motion = gtk4::EventControllerMotion::new();
        let enter = on.clone();
        motion.connect_enter(move |_, _, _| enter(true));
        motion.connect_leave(move |_| on(false));
        widget.add_controller(motion);
    };
    let b = bar.clone();
    track(
        row.upcast_ref(),
        Rc::new(move |inside| {
            debug(|| format!("bar inside={inside}"));
            b.pointer(&b.over_bar, inside);
        }),
    );
    for entry in &bar.entries {
        let (b, id) = (bar.clone(), entry.id);
        track(
            entry.button.upcast_ref(),
            Rc::new(move |inside| if inside { b.hover(id) } else { b.cancel_hover() }),
        );
        let b = bar.clone();
        entry.button.connect_clicked(move |_| b.open_panel(Some(id)));
        let b = bar.clone();
        track(
            entry.popover.upcast_ref(),
            Rc::new(move |inside| {
                debug(|| format!("panel {id:?} inside={inside}"));
                if b.open.get() == Some(id) {
                    b.pointer(&b.over_panel, inside);
                }
            }),
        );
        // Closed by something else than the hover logic (Escape).
        let b = bar.clone();
        entry.popover.connect_closed(move |_| {
            if b.open.get() == Some(id) {
                b.open_panel(None);
                b.pointer(&b.over_panel, false);
            }
        });
    }

    let b = bar.clone();
    track(
        strip.upcast_ref(),
        Rc::new(move |inside| {
            debug(|| format!("hotspot inside={inside}"));
            if inside {
                b.show();
            } else if b.hotspot.is_visible() && !b.over_bar.get() && !b.over_panel.get() {
                // The bar slid in but the pointer never reached it.
                b.schedule_hide();
            }
        }),
    );
    hotspot.set_visible(true);

    let b = bar.clone();
    glib::timeout_add_seconds_local(1, move || {
        if b.visible.get() {
            b.tick();
        }
        glib::ControlFlow::Continue
    });

    start_status_thread(watch_rx);
    start_slide_thread(slide_rx);
    start_feed_threads();
}

fn main() -> glib::ExitCode {
    let app = Application::builder()
        .application_id("dev.marcpartensky.marcbar")
        .build();
    app.connect_activate(|app| {
        // A second launch re-activates the running instance: one bar only.
        if app.windows().is_empty() {
            activate(app);
        }
    });
    app.run()
}
