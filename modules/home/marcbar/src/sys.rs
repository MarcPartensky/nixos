//! System state and actions: nmcli, bluetoothctl, wpctl, powerprofilesctl,
//! brightnessctl, systemctl and sysfs. No GTK here, everything runs off the
//! main thread.

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum PanelId {
    Weather,
    Clock,
    Finance,
    Usage,
    Wifi,
    Bluetooth,
    Sound,
    Screen,
    Battery,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct WifiNet {
    pub ssid: String,
    pub bars: u8,
    pub secured: bool,
    pub enterprise: bool,
    pub known: bool,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Wifi {
    pub on: bool,
    pub ssid: String,
    pub signal: i32,
    pub wired: bool,
}

/// Only read while the Wi-Fi panel is open.
#[derive(Clone, Default, PartialEq, Debug)]
pub struct WifiDetail {
    pub nets: Vec<WifiNet>,
    pub facts: Vec<(String, String)>,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct BtDevice {
    pub mac: String,
    pub name: String,
    pub kind: String,
    pub battery: Option<u8>,
    pub connected: bool,
    pub paired: bool,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Endpoint {
    pub id: String,
    pub name: String,
    pub default: bool,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Audio {
    pub volume: f64,
    pub muted: bool,
    pub mic: f64,
    pub mic_muted: bool,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Battery {
    pub pct: u8,
    pub charging: bool,
    pub plugged: bool,
    /// Sentence for the panel, e.g. "2 h 14 restantes".
    pub remaining: String,
    pub facts: Vec<(String, String)>,
}

#[derive(Clone, Default, Debug)]
pub struct Status {
    pub wifi: Wifi,
    pub wifi_detail: Option<WifiDetail>,
    pub bt_on: bool,
    pub bt_connected: usize,
    pub bt_devices: Option<Vec<BtDevice>>,
    pub audio: Audio,
    pub endpoints: Option<(Vec<Endpoint>, Vec<Endpoint>)>,
    pub battery: Option<Battery>,
    pub brightness: Option<f64>,
    pub night: Option<bool>,
    /// (available profiles, active one)
    pub profiles: Option<(Vec<String>, String)>,
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

fn spawn(prog: &str, args: &[&str], stdin: Option<&str>, limit: Duration) -> Result<String, String> {
    // Parsed output: never let the session locale translate it.
    let mut child = Command::new(prog)
        .args(args)
        .env("LC_ALL", "C.UTF-8")
        .env_remove("LANGUAGE")
        .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("{prog} : {e}"))?;
    if let (Some(text), Some(mut pipe)) = (stdin, child.stdin.take()) {
        let _ = pipe.write_all(text.as_bytes());
    }
    let reader = |pipe: Option<Box<dyn Read + Send>>| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            if let Some(mut p) = pipe {
                let _ = p.read_to_end(&mut buf);
            }
            String::from_utf8_lossy(&buf).into_owned()
        })
    };
    let out = reader(child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>));
    let err = reader(child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>));
    // bluetoothctl waits forever when bluetoothd is down, hence the deadline.
    let deadline = Instant::now() + limit;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(5)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("délai dépassé".into());
            }
        }
    };
    let (out, err) = (out.join().unwrap_or_default(), err.join().unwrap_or_default());
    if status.success() {
        Ok(out)
    } else {
        let text = if err.trim().is_empty() { out } else { err };
        let line = text.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("raison inconnue").trim();
        Err(line.trim_start_matches("Error: ").to_string())
    }
}

/// Read a state: short deadline, empty string on failure.
fn read(prog: &str, args: &[&str]) -> String {
    spawn(prog, args, None, Duration::from_secs(4)).unwrap_or_default()
}

pub fn in_path(prog: &str) -> bool {
    std::env::var_os("PATH")
        .is_some_and(|paths| std::env::split_paths(&paths).any(|dir| dir.join(prog).is_file()))
}

// ---------------------------------------------------------------------------
// Wi-Fi
// ---------------------------------------------------------------------------

/// Split a line of `nmcli -t`, where ':' and '\' inside a value are escaped.
fn terse(line: &str) -> Vec<String> {
    let mut fields = vec![String::new()];
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        match c {
            '\\' => fields.last_mut().unwrap().extend(chars.next()),
            ':' => fields.push(String::new()),
            _ => fields.last_mut().unwrap().push(c),
        }
    }
    fields
}

fn bars(signal: i32) -> u8 {
    match signal {
        s if s >= 60 => 3,
        s if s >= 35 => 2,
        _ => 1,
    }
}

impl Wifi {
    pub fn bars(&self) -> u8 {
        bars(self.signal)
    }
}

const WIFI_FIELDS: &str = "IN-USE,SIGNAL,SECURITY,FREQ,RATE,SSID";

fn wifi(detail: bool) -> (Wifi, Option<WifiDetail>) {
    let mut w = Wifi {
        on: read("nmcli", &["-t", "-f", "WIFI", "radio"]).trim() == "enabled",
        ..Default::default()
    };
    let mut iface = String::new();
    for line in read("nmcli", &["-t", "-f", "TYPE,STATE,DEVICE", "dev"]).lines() {
        let f = terse(line);
        if f.len() == 3 {
            match f[0].as_str() {
                "ethernet" if f[1] == "connected" => w.wired = true,
                "wifi" if iface.is_empty() => iface = f[2].clone(),
                _ => {}
            }
        }
    }
    let list = if w.on {
        read("nmcli", &["-t", "-f", WIFI_FIELDS, "dev", "wifi", "list", "--rescan", "no"])
    } else {
        String::new()
    };
    let mut rows: Vec<Vec<String>> = list.lines().map(terse).filter(|f| f.len() == 6).collect();
    if let Some(active) = rows.iter().find(|f| f[0] == "*") {
        w.ssid = active[5].clone();
        w.signal = active[1].parse().unwrap_or(0);
    }
    if !detail {
        return (w, None);
    }

    let mut d = WifiDetail::default();
    if !w.ssid.is_empty() {
        let active = rows.iter().find(|f| f[0] == "*").cloned().unwrap_or_default();
        let show = read(
            "nmcli",
            &["-t", "-f", "IP4.ADDRESS,IP4.GATEWAY,IP4.DNS", "dev", "show", &iface],
        );
        let mut dns = Vec::new();
        let mut push = |k: &str, v: String| {
            if !v.is_empty() && v != "--" {
                d.facts.push((k.into(), v));
            }
        };
        push("Signal", format!("{} %", w.signal));
        for line in show.lines() {
            let (key, value) = line.split_once(':').unwrap_or((line, ""));
            let value = value.replace("\\:", ":");
            if key.starts_with("IP4.ADDRESS[1]") {
                push("Adresse IP", value.split('/').next().unwrap_or("").to_string());
            } else if key == "IP4.GATEWAY" {
                push("Routeur", value);
            } else if key.starts_with("IP4.DNS") {
                dns.push(value);
            }
        }
        push("DNS", dns.join(", "));
        if active.len() == 6 {
            let mhz: u32 = active[3].split(' ').next().unwrap_or("").parse().unwrap_or(0);
            let band = match mhz {
                0 => "",
                1..=2999 => "2,4 GHz",
                3000..=5924 => "5 GHz",
                _ => "6 GHz",
            };
            push("Bande", band.into());
            push("Débit", active[4].clone());
            push("Sécurité", if active[2].is_empty() { "Aucune".into() } else { active[2].clone() });
        }
    }

    let known: Vec<String> = read("nmcli", &["-t", "-f", "TYPE,NAME", "con", "show"])
        .lines()
        .map(terse)
        .filter(|f| f.len() == 2 && f[0].contains("wireless"))
        .map(|f| f[1].clone())
        .collect();
    rows.sort_by_key(|f| -f[1].parse::<i32>().unwrap_or(0));
    for f in rows {
        if f[5].is_empty() || f[5] == w.ssid || d.nets.iter().any(|n| n.ssid == f[5]) {
            continue;
        }
        d.nets.push(WifiNet {
            bars: bars(f[1].parse().unwrap_or(0)),
            secured: !f[2].is_empty() && f[2] != "--",
            enterprise: f[2].contains("802.1X"),
            known: known.contains(&f[5]),
            ssid: f[5].clone(),
        });
    }
    d.nets.sort_by_key(|n| !n.known);
    d.nets.truncate(8);
    (w, Some(d))
}

// ---------------------------------------------------------------------------
// Bluetooth
// ---------------------------------------------------------------------------

fn bt_macs(filter: Option<&str>) -> Vec<(String, String)> {
    let mut args = vec!["devices"];
    args.extend(filter);
    read("bluetoothctl", &args)
        .lines()
        .filter_map(|l| {
            let mut p = l.trim().splitn(3, ' ');
            (p.next() == Some("Device")).then_some(())?;
            Some((p.next()?.to_string(), p.next().unwrap_or("").trim().to_string()))
        })
        .collect()
}

fn bluetooth(detail: bool) -> (bool, usize, Option<Vec<BtDevice>>) {
    let on = read("bluetoothctl", &["show"]).lines().any(|l| l.trim() == "Powered: yes");
    if !on {
        return (false, 0, detail.then(Vec::new));
    }
    let connected = bt_macs(Some("Connected"));
    if !detail {
        return (true, connected.len(), None);
    }
    let paired = bt_macs(Some("Paired"));
    let mut devices: Vec<BtDevice> = Vec::new();
    for (mac, name) in bt_macs(None) {
        let is_connected = connected.iter().any(|(m, _)| *m == mac);
        let is_paired = paired.iter().any(|(m, _)| *m == mac);
        // A device that never sent a name is listed as its address: noise.
        if !is_connected && !is_paired && (name.is_empty() || name.replace('-', ":") == mac) {
            continue;
        }
        devices.push(BtDevice { mac, name, connected: is_connected, paired: is_paired, ..Default::default() });
    }
    devices.sort_by_key(|d| (!d.connected, !d.paired, d.name.to_lowercase()));
    devices.truncate(10);
    for d in devices.iter_mut().filter(|d| d.connected || d.paired) {
        for line in read("bluetoothctl", &["info", &d.mac]).lines() {
            let line = line.trim();
            if let Some(v) = line.strip_prefix("Icon: ") {
                d.kind = v.to_string();
            } else if line.starts_with("Battery Percentage:") {
                // "Battery Percentage: 0x55 (85)"
                d.battery = line
                    .rsplit_once('(')
                    .and_then(|(_, v)| v.trim_end_matches(')').parse().ok());
            }
        }
    }
    (true, connected.len(), Some(devices))
}

// ---------------------------------------------------------------------------
// Audio
// ---------------------------------------------------------------------------

fn volume(node: &str) -> (f64, bool) {
    let out = read("wpctl", &["get-volume", node]);
    let vol = out.split_whitespace().find_map(|t| t.parse().ok()).unwrap_or(0.0);
    (vol, out.contains("[MUTED]"))
}

/// Sinks and sources of the Audio section of `wpctl status`. Filters
/// (e.g. the noise-cancelling mic) are listed apart, tagged by media class.
fn endpoints() -> (Vec<Endpoint>, Vec<Endpoint>) {
    parse_endpoints(&read("wpctl", &["status"]))
}

fn parse_endpoints(text: &str) -> (Vec<Endpoint>, Vec<Endpoint>) {
    let (mut sinks, mut sources) = (Vec::new(), Vec::new());
    let (mut audio, mut section) = (false, String::new());
    for line in text.lines() {
        if !line.starts_with(|c: char| c.is_whitespace() || "│├└".contains(c)) {
            audio = line.trim() == "Audio";
            section.clear();
            continue;
        }
        let body = line.trim_start_matches(|c: char| c.is_whitespace() || "│├└─".contains(c));
        if !audio || body.is_empty() {
            continue;
        }
        if body.ends_with(':') && !body.contains(". ") {
            section = body.trim_end_matches(':').to_string();
            continue;
        }
        let default = body.starts_with('*');
        let body = body.trim_start_matches('*').trim_start();
        let Some((id, name)) = body.split_once(". ") else { continue };
        if id.parse::<u32>().is_err() {
            continue;
        }
        let list = match section.as_str() {
            "Sinks" => &mut sinks,
            "Sources" => &mut sources,
            "Filters" if name.contains("[Audio/Sink") => &mut sinks,
            "Filters" if name.contains("[Audio/Source") => &mut sources,
            _ => continue,
        };
        let name = match name.rfind(" [") {
            Some(cut) => &name[..cut],
            None => name,
        };
        list.push(Endpoint { id: id.into(), name: name.trim().into(), default });
    }
    (sinks, sources)
}

// ---------------------------------------------------------------------------
// Battery, brightness, power profile, night light
// ---------------------------------------------------------------------------

fn sys_class(name: &str) -> PathBuf {
    // MARCBAR_SYS_CLASS points the bar at a fake tree for tests.
    PathBuf::from(std::env::var("MARCBAR_SYS_CLASS").unwrap_or_else(|_| "/sys/class".into())).join(name)
}

fn entries(dir: PathBuf) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> =
        std::fs::read_dir(dir).into_iter().flatten().flatten().map(|e| e.path()).collect();
    v.sort();
    v
}

fn text(dir: &Path, name: &str) -> Option<String> {
    std::fs::read_to_string(dir.join(name)).ok().map(|s| s.trim().to_string())
}

fn number(dir: &Path, name: &str) -> Option<f64> {
    text(dir, name)?.parse().ok()
}

fn decimal(v: f64) -> String {
    format!("{v:.1}").replace('.', ",")
}

pub fn duration(hours: f64) -> String {
    let minutes = (hours * 60.0).round() as i64;
    if minutes < 60 {
        format!("{minutes} min")
    } else {
        format!("{} h {:02}", minutes / 60, minutes % 60)
    }
}

fn battery() -> Option<Battery> {
    let supplies = entries(sys_class("power_supply"));
    // scope=Device is a wireless mouse or headset, not the laptop.
    let dir = supplies.iter().find(|d| {
        text(d, "type").as_deref() == Some("Battery") && text(d, "scope").as_deref() != Some("Device")
    })?;
    let mains = supplies
        .iter()
        .any(|d| text(d, "type").as_deref() != Some("Battery") && text(d, "online").as_deref() == Some("1"));
    let state = text(dir, "status").unwrap_or_default();
    let charging = state == "Charging";
    let volts = number(dir, "voltage_now").unwrap_or(0.0) / 1e6;

    // energy_* is in µWh, charge_* in µAh: same ratios, watts need the voltage.
    let energy = number(dir, "energy_now").is_some();
    let prefix = if energy { "energy" } else { "charge" };
    let level = |suffix: &str| number(dir, &format!("{prefix}_{suffix}"));
    let (now, full, design) = (level("now"), level("full"), level("full_design"));
    let rate = if energy { number(dir, "power_now") } else { number(dir, "current_now") }
        .map(f64::abs)
        .unwrap_or(0.0);
    let watts = if energy { rate / 1e6 } else { rate / 1e6 * volts };

    let pct = number(dir, "capacity")
        .or_else(|| Some(100.0 * now? / full?))
        .unwrap_or(0.0)
        .clamp(0.0, 100.0) as u8;
    let mut remaining = match state.as_str() {
        "Full" => "Batterie pleine".to_string(),
        "Charging" => "En charge".to_string(),
        "Discharging" => "Sur batterie".to_string(),
        _ if mains => "Sur secteur, charge en pause".to_string(),
        _ => "Sur batterie".to_string(),
    };
    if let (Some(now), Some(full)) = (now, full) {
        if rate > 0.0 && charging && full > now {
            remaining = format!("Pleine dans {}", duration((full - now) / rate));
        } else if rate > 0.0 && state == "Discharging" {
            remaining = format!("{} restantes", duration(now / rate));
        }
    }

    let mut facts = vec![(
        "Source".to_string(),
        if mains || charging { "Secteur" } else { "Batterie" }.to_string(),
    )];
    if watts >= 0.1 {
        facts.push((if charging { "Puissance de charge" } else { "Consommation" }.into(), format!("{} W", decimal(watts))));
    }
    if let (Some(full), Some(design)) = (full, design) {
        if design > 0.0 {
            facts.push(("État de santé".into(), format!("{:.0} %", 100.0 * full / design)));
        }
    }
    if let Some(cycles) = number(dir, "cycle_count").filter(|c| *c > 0.0) {
        facts.push(("Cycles de charge".into(), format!("{cycles:.0}")));
    }
    Some(Battery { pct, charging, plugged: mains || charging, remaining, facts })
}

fn backlight() -> Option<(PathBuf, f64, f64)> {
    let dir = entries(sys_class("backlight")).into_iter().next()?;
    let max = number(&dir, "max_brightness").filter(|m| *m > 0.0)?;
    let now = number(&dir, "brightness")?;
    Some((dir, now, max))
}

fn profiles() -> Option<(Vec<String>, String)> {
    let active = read("powerprofilesctl", &["get"]).trim().to_string();
    if active.is_empty() {
        return None;
    }
    let list = read("powerprofilesctl", &["list"]);
    let names = ["power-saver", "balanced", "performance"]
        .iter()
        .filter(|n| list.contains(&format!("{n}:")))
        .map(|n| n.to_string())
        .collect();
    Some((names, active))
}

fn night() -> Option<bool> {
    let out = read("systemctl", &["--user", "show", "gammastep", "-p", "LoadState,ActiveState"]);
    out.contains("LoadState=loaded").then(|| out.contains("ActiveState=active"))
}

pub fn status(panel: Option<PanelId>) -> Status {
    let is = |p| panel == Some(p);
    // The four tools are independent: run them side by side.
    std::thread::scope(|s| {
        let wifi = s.spawn(|| wifi(is(PanelId::Wifi)));
        let bt = s.spawn(|| bluetooth(is(PanelId::Bluetooth)));
        let extra = s.spawn(|| {
            (
                is(PanelId::Battery).then(profiles).flatten(),
                is(PanelId::Screen).then(night).flatten(),
                is(PanelId::Sound).then(endpoints),
            )
        });
        let (volume_, muted) = volume("@DEFAULT_AUDIO_SINK@");
        let (mic, mic_muted) = volume("@DEFAULT_AUDIO_SOURCE@");
        let (wifi, wifi_detail) = wifi.join().unwrap_or_default();
        let (bt_on, bt_connected, bt_devices) = bt.join().unwrap_or_default();
        let (profiles, night, endpoints) = extra.join().unwrap_or_default();
        Status {
            wifi,
            wifi_detail,
            bt_on,
            bt_connected,
            bt_devices,
            audio: Audio { volume: volume_, muted, mic, mic_muted },
            endpoints,
            battery: battery(),
            brightness: backlight().map(|(_, now, max)| now / max),
            night,
            profiles,
        }
    })
}

// ---------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub enum Action {
    WifiPower(bool),
    WifiScan,
    WifiJoin { ssid: String, password: Option<String> },
    WifiLeave(String),
    BtPower(bool),
    BtScan,
    BtConnect { mac: String, paired: bool },
    BtDisconnect(String),
    MuteToggle,
    MicMuteToggle,
    SetDefault(String),
    Profile(String),
    Night(bool),
    Launch(&'static str),
}

pub fn act(action: Action) -> Result<(), String> {
    let run = |prog: &str, args: &[&str], secs: u64| {
        spawn(prog, args, None, Duration::from_secs(secs)).map(|_| ())
    };
    match action {
        Action::WifiPower(on) => run("nmcli", &["radio", "wifi", if on { "on" } else { "off" }], 10),
        Action::WifiScan => {
            // Refused when a scan just ran: the list is fresh anyway.
            let _ = run("nmcli", &["dev", "wifi", "rescan"], 15);
            std::thread::sleep(Duration::from_secs(3));
            Ok(())
        }
        Action::WifiJoin { ssid, password: None } => {
            run("nmcli", &["-w", "30", "dev", "wifi", "connect", &ssid], 35)
        }
        // The password goes through stdin (--ask), never through argv, which
        // any account of the machine can read in /proc.
        Action::WifiJoin { ssid, password: Some(pw) } => spawn(
            "nmcli",
            &["--ask", "-w", "30", "dev", "wifi", "connect", &ssid],
            Some(&format!("{pw}\n")),
            Duration::from_secs(35),
        )
        .map(|_| ()),
        Action::WifiLeave(ssid) => run("nmcli", &["-w", "10", "con", "down", "id", &ssid], 15),
        Action::BtPower(on) => run("bluetoothctl", &["power", if on { "on" } else { "off" }], 10),
        Action::BtScan => run("bluetoothctl", &["--timeout", "10", "scan", "on"], 14),
        Action::BtConnect { mac, paired } => {
            if !paired {
                run("bluetoothctl", &["pair", &mac], 30)?;
                run("bluetoothctl", &["trust", &mac], 10)?;
            }
            run("bluetoothctl", &["connect", &mac], 30)
        }
        Action::BtDisconnect(mac) => run("bluetoothctl", &["disconnect", &mac], 15),
        Action::MuteToggle => run("wpctl", &["set-mute", "@DEFAULT_AUDIO_SINK@", "toggle"], 5),
        Action::MicMuteToggle => run("wpctl", &["set-mute", "@DEFAULT_AUDIO_SOURCE@", "toggle"], 5),
        Action::SetDefault(id) => run("wpctl", &["set-default", &id], 5),
        Action::Profile(name) => run("powerprofilesctl", &["set", &name], 10),
        Action::Night(on) => {
            run("systemctl", &["--user", if on { "start" } else { "stop" }, "gammastep"], 15)
        }
        Action::Launch(prog) => {
            // Reaped by a thread, so a closed window leaves no zombie.
            let mut child = Command::new(prog)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|e| format!("{prog} : {e}"))?;
            std::thread::spawn(move || child.wait());
            Ok(())
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Slider {
    Volume,
    Mic,
    Brightness,
}

/// Apply a slider position (0..=1).
pub fn slide(slider: Slider, value: f64) {
    let v = value.clamp(0.0, 1.0);
    match slider {
        Slider::Volume | Slider::Mic => {
            let node = if slider == Slider::Volume { "@DEFAULT_AUDIO_SINK@" } else { "@DEFAULT_AUDIO_SOURCE@" };
            read("wpctl", &["set-volume", node, &format!("{v:.2}")]);
            if v > 0.0 {
                read("wpctl", &["set-mute", node, "0"]);
            }
        }
        Slider::Brightness => {
            let Some((_, _, max)) = backlight() else { return };
            // Same floor and same state file as brightness-step (F8/F9), so
            // brightness-restore brings this value back at the next login.
            let raw = (v * max).round().max((max / 100.0).floor()).max(1.0).to_string();
            read("brightnessctl", &["-q", "s", &raw]);
            let state = std::env::var("XDG_STATE_HOME")
                .map(PathBuf::from)
                .or_else(|_| std::env::var("HOME").map(|h| PathBuf::from(h).join(".local/state")));
            if let Ok(dir) = state {
                let _ = std::fs::create_dir_all(&dir);
                let _ = std::fs::write(dir.join("niri-brightness"), format!("{raw}\n"));
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Weather (filled by src/feeds.rs)
// ---------------------------------------------------------------------------

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Weather {
    pub code: u8,
    pub day: bool,
    pub temp: i32,
    pub feels: i32,
    pub min: i32,
    pub max: i32,
    pub rain: i32,
    pub wind: i32,
    pub humidity: i32,
    pub uv: i32,
    pub sunrise: String,
    pub sunset: String,
    pub city: String,
    pub hours: Vec<Hour>,
    pub days: Vec<Day>,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Hour {
    pub hour: String,
    pub code: u8,
    pub day: bool,
    pub temp: i32,
    pub rain: i32,
}

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Day {
    pub name: String,
    pub code: u8,
    pub min: i32,
    pub max: i32,
    pub rain: i32,
}

pub fn condition(code: u8) -> &'static str {
    match code {
        0 => "Dégagé",
        1 => "Plutôt dégagé",
        2 => "Partiellement nuageux",
        3 => "Couvert",
        45 => "Brouillard",
        48 => "Brouillard givrant",
        51 => "Bruine légère",
        53 => "Bruine",
        55 => "Bruine dense",
        56 | 57 => "Bruine verglaçante",
        61 => "Pluie légère",
        63 => "Pluie",
        65 => "Pluie forte",
        66 | 67 => "Pluie verglaçante",
        71 => "Neige légère",
        73 => "Neige",
        75 => "Neige forte",
        77 => "Grains de neige",
        80 => "Averses légères",
        81 => "Averses",
        82 => "Averses fortes",
        85 | 86 => "Averses de neige",
        95 => "Orage",
        96 | 99 => "Orage avec grêle",
        _ => "Nuageux",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terse_unescapes() {
        assert_eq!(terse(r"*:72:Mon\:Wifi\\5G"), ["*", "72", r"Mon:Wifi\5G"].map(String::from));
    }

    #[test]
    fn wpctl_status() {
        let text = "PipeWire 'pipewire-0' [1.4.9, marc@laptop, cookie:1]\n └─ Clients:\n        32. pipewire [1.4.9, marc@laptop]\n\nAudio\n ├─ Devices:\n │      50. Built-in Audio                      [alsa]\n │  \n ├─ Sinks:\n │  *   57. Built-in Audio Analog Stereo        [vol: 0.40]\n │      70. Bose QC Ultra Earbuds               [vol: 1.00 MUTED]\n │  \n ├─ Sources:\n │      58. Built-in Audio Analog Stereo        [vol: 1.00]\n │  \n ├─ Filters:\n │    - filter-chain-1\n │  *   61. DeepFilter Noise Canceling Source   [Audio/Source]\n │      62. capture.deepfilter                  [Stream/Input/Audio]\n │  \n └─ Streams:\n        90. spotify\n             91. output_FL       > ALC:playback_FL\t[active]\n\nVideo\n ├─ Sources:\n │  *   80. Webcam                              [v4l2]\n\nSettings\n └─ Default Configured Devices:\n         0. Audio/Sink    alsa_output.pci\n";
        let (sinks, sources) = parse_endpoints(text);
        let names = |v: &[Endpoint]| v.iter().map(|e| (e.id.clone(), e.name.clone(), e.default)).collect::<Vec<_>>();
        assert_eq!(names(&sinks), [
            ("57".into(), "Built-in Audio Analog Stereo".into(), true),
            ("70".into(), "Bose QC Ultra Earbuds".into(), false),
        ]);
        assert_eq!(names(&sources), [
            ("58".into(), "Built-in Audio Analog Stereo".into(), false),
            ("61".into(), "DeepFilter Noise Canceling Source".into(), true),
        ]);
    }

    #[test]
    fn durations() {
        assert_eq!(duration(0.5), "30 min");
        assert_eq!(duration(2.25), "2 h 15");
    }
}
