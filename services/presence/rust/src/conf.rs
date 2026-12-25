//! Channel and device configuration, so that this service is not
//! marc's and nobody else's.
//!
//! No machine name is hard-coded: `presence.json` (in the state dir)
//! declares which device each Hermes source maps to, and which sources
//! are automation. Without that file, the default values
//! reproduce the historical behaviour, so an existing install keeps
//! working without writing anything.
//!
//! Minimal example, for someone else:
//!
//! ```json
//! {
//!   "devices": ["laptop", "pixel", "nas"],
//!   "channels": {"desktop": "laptop", "api_server": "pixel", "cli": "nas"},
//!   "automation_sources": ["cron", "heartbeat", "worker"],
//!   "automation_windows": [
//!     {"days": "1-5", "start": "02:00", "end": "08:00"},
//!     {"days": "0,6", "start": "03:30", "end": "08:00"}
//!   ]
//! }
//! ```
//!
//! `automation_windows` are the hours during which automation is allowed to
//! run at all: outside them a job must do nothing. They are the single source
//! of truth for this service, for the `within-window` cron gate
//! (`~/.hermes/scripts/within-window.py`) and for the cron schedules, so all
//! three read the same rule. No window declared = no restriction.

use serde_json::{Map, Value};

use crate::util::read;

/// A window during which automation is allowed to run. `days` uses the cron
/// convention (0 = Sunday .. 6 = Saturday), `start`/`end` are minutes since
/// local midnight, and the window is the half-open interval `[start, end)`.
/// `start > end` means the window crosses midnight and belongs to the start day.
#[derive(Clone, Debug)]
pub struct Window {
    pub days: Vec<u8>,
    pub start: u16,
    pub end: u16,
}

/// Where a timestamp falls relative to the declared windows.
#[derive(Clone, Debug, PartialEq)]
pub enum Slot {
    /// No window declared at all: automation is not restricted.
    Unrestricted,
    /// Inside this window (label `HH:MM-HH:MM`).
    Inside(String),
    /// Outside every declared window: automation must not run.
    Outside,
}

impl Window {
    /// `HH:MM-HH:MM`, local time.
    pub fn label(&self) -> String {
        format!(
            "{:02}:{:02}-{:02}:{:02}",
            self.start / 60,
            self.start % 60,
            self.end / 60,
            self.end % 60
        )
    }

    /// Compact weekday text, e.g. `Mon-Fri`, `Sat-Sun`, `every day`.
    pub fn days_text(&self) -> String {
        const NAMES: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
        let mut days = self.days.clone();
        days.sort_unstable();
        days.dedup();
        if days.len() == 7 {
            return "every day".to_string();
        }
        if days == [1, 2, 3, 4, 5] {
            return "Mon-Fri".to_string();
        }
        if days == [0, 6] {
            return "Sat-Sun".to_string();
        }
        days.iter()
            .map(|d| NAMES[*d as usize % 7])
            .collect::<Vec<_>>()
            .join(",")
    }

    pub fn json(&self) -> Value {
        serde_json::json!({
            "days": self.days,
            "days_text": self.days_text(),
            "start": format!("{:02}:{:02}", self.start / 60, self.start % 60),
            "end": format!("{:02}:{:02}", self.end / 60, self.end % 60),
        })
    }
}

pub struct Conf {
    /// Declared devices (informational: the service probes what the `probes`
    /// module knows how to probe, but the names used everywhere else come
    /// from here).
    pub devices: Vec<String>,
    /// Hermes source -> device identifier.
    pub channels: Vec<(String, String)>,
    /// Sources that must NEVER count as user presence.
    pub automation_sources: Vec<String>,
    /// Hours during which automation may run. Empty = no restriction.
    pub automation_windows: Vec<Window>,
}

fn defaults() -> Conf {
    let pairs = [
        ("desktop", "mac"),
        ("api_server", "phone"),
        ("tui", "tower"),
        ("cli", "tower"),
        ("local", "tower"),
        ("matrix", "tower"),
        ("discord", "tower"),
        ("telegram", "tower"),
        ("signal", "tower"),
        ("whatsapp", "tower"),
    ];
    Conf {
        devices: vec!["mac".into(), "phone".into(), "tower".into()],
        channels: pairs
            .iter()
            .map(|(a, b)| (a.to_string(), b.to_string()))
            .collect(),
        automation_sources: vec![
            "cron".into(),
            "heartbeat".into(),
            "worker".into(),
            "subagent".into(),
            "delegation".into(),
            "task".into(),
        ],
        automation_windows: Vec::new(),
    }
}

/// `"1-5"`, `"0,6"`, `"*"` or `[1,2,3,4,5]` -> cron weekdays (0 = Sunday).
fn parse_days(v: &Value) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::new();
    let mut push = |d: u8, out: &mut Vec<u8>| {
        if d <= 6 && !out.contains(&d) {
            out.push(d);
        }
    };
    match v {
        Value::String(s) => {
            for part in s.split(',') {
                let p = part.trim();
                if p == "*" || p.is_empty() {
                    return (0..=6).collect();
                }
                match p.split_once('-') {
                    Some((a, b)) => {
                        if let (Ok(a), Ok(b)) = (a.trim().parse::<u8>(), b.trim().parse::<u8>()) {
                            for d in a..=b.min(6) {
                                push(d, &mut out);
                            }
                        }
                    }
                    None => {
                        if let Ok(d) = p.parse::<u8>() {
                            push(d, &mut out);
                        }
                    }
                }
            }
        }
        Value::Array(arr) => {
            for x in arr {
                if let Some(d) = x.as_u64() {
                    push(d.min(6) as u8, &mut out);
                }
            }
        }
        _ => {}
    }
    out
}

/// `"02:00"` or `120` -> minutes since local midnight.
fn parse_hhmm(v: &Value) -> Option<u16> {
    match v {
        Value::Number(n) => n.as_u64().filter(|m| *m < 1440).map(|m| m as u16),
        Value::String(s) => {
            let (h, m) = s.trim().split_once(':')?;
            let h: u16 = h.trim().parse().ok()?;
            let m: u16 = m.trim().parse().ok()?;
            if h < 24 && m < 60 {
                Some(h * 60 + m)
            } else {
                None
            }
        }
        _ => None,
    }
}

pub fn load(state_dir: &str) -> Conf {
    let mut conf = defaults();
    let Some(raw) = read(&format!("{state_dir}/presence.json")) else {
        return conf;
    };
    let Ok(v) = serde_json::from_str::<Value>(&raw) else {
        // A broken file must not take the service down: we keep the
        // defaults and the page keeps displaying something coherent.
        return conf;
    };
    if let Some(arr) = v.get("devices").and_then(|x| x.as_array()) {
        let list: Vec<String> = arr
            .iter()
            .filter_map(|d| d.as_str().map(String::from))
            .collect();
        if !list.is_empty() {
            conf.devices = list;
        }
    }
    if let Some(obj) = v.get("channels").and_then(|x| x.as_object()) {
        let mut channels: Vec<(String, String)> = Vec::new();
        for (src, dev) in obj {
            if let Some(d) = dev.as_str() {
                channels.push((src.clone(), d.to_string()));
            }
        }
        if !channels.is_empty() {
            conf.channels = channels;
        }
    }
    if let Some(arr) = v.get("automation_sources").and_then(|x| x.as_array()) {
        let list: Vec<String> = arr
            .iter()
            .filter_map(|d| d.as_str().map(String::from))
            .collect();
        conf.automation_sources = list;
    }
    if let Some(arr) = v.get("automation_windows").and_then(|x| x.as_array()) {
        let mut windows: Vec<Window> = Vec::new();
        for w in arr {
            let days = parse_days(w.get("days").unwrap_or(&Value::Null));
            let start = parse_hhmm(w.get("start").unwrap_or(&Value::Null));
            let end = parse_hhmm(w.get("end").unwrap_or(&Value::Null));
            match (start, end) {
                (Some(start), Some(end)) if !days.is_empty() && start != end => {
                    windows.push(Window { days, start, end });
                }
                // A malformed window is ignored, the others still apply.
                _ => {}
            }
        }
        conf.automation_windows = windows;
    }
    conf
}

impl Conf {
    /// Device associated with a Hermes source. `None` = unknown source: it then
    /// does not serve as a presence hint, which is the safe behaviour.
    pub fn device_for(&self, source: &str) -> Option<String> {
        self.channels
            .iter()
            .find(|(s, _)| s == source)
            .map(|(_, d)| d.clone())
    }

    pub fn is_automation(&self, source: &str) -> bool {
        self.automation_sources.iter().any(|s| s == source)
    }

    #[cfg(test)]
    /// SQL list of user sources, for the `in (...)` clause.
    pub fn interactive_sources_sql(&self) -> String {
        let list: Vec<String> = self
            .channels
            .iter()
            .map(|(s, _)| s.clone())
            .filter(|s| !self.is_automation(s))
            .map(|s| format!("'{s}'"))
            .collect();
        if list.is_empty() {
            "''".to_string()
        } else {
            list.join(",")
        }
    }

    #[cfg(test)]
    /// SQL list of automation sources, for the `not in (...)` clause.
    pub fn automation_sources_sql(&self) -> String {
        let list: Vec<String> = self
            .automation_sources
            .iter()
            .map(|s| format!("'{s}'"))
            .collect();
        if list.is_empty() {
            "''".to_string()
        } else {
            list.join(",")
        }
    }

    /// Where a timestamp falls relative to the declared windows.
    pub fn slot(&self, ts: i64) -> Slot {
        if self.automation_windows.is_empty() {
            return Slot::Unrestricted;
        }
        let tm = crate::util::local_tm(ts);
        let minutes = (tm.tm_hour as u16) * 60 + tm.tm_min as u16;
        let dow = tm.tm_wday as u8; // 0 = Sunday: cron convention
        let prev = if dow == 0 { 6 } else { dow - 1 };
        for w in &self.automation_windows {
            let inside = if w.start <= w.end {
                w.days.contains(&dow) && minutes >= w.start && minutes < w.end
            } else {
                // window crossing midnight: it belongs to the start day
                (w.days.contains(&dow) && minutes >= w.start)
                    || (w.days.contains(&prev) && minutes < w.end)
            };
            if inside {
                return Slot::Inside(w.label());
            }
        }
        Slot::Outside
    }

    /// `true` when automation is allowed at that time.
    pub fn allows(&self, ts: i64) -> bool {
        !matches!(self.slot(ts), Slot::Outside)
    }

    /// One-line summary of the declared windows, for the page.
    pub fn windows_text(&self) -> String {
        if self.automation_windows.is_empty() {
            return "no restriction".to_string();
        }
        self.automation_windows
            .iter()
            .map(|w| format!("{} {}", w.days_text(), w.label()))
            .collect::<Vec<_>>()
            .join(", ")
    }

    pub fn windows_json(&self) -> Value {
        Value::Array(self.automation_windows.iter().map(|w| w.json()).collect())
    }

    /// JSON view of the effective config, so that the page can display it.
    pub fn to_json(&self) -> Value {
        let mut ch = Map::new();
        for (s, d) in &self.channels {
            ch.insert(s.clone(), Value::from(d.clone()));
        }
        serde_json::json!({
            "devices": self.devices,
            "channels": ch,
            "automation_sources": self.automation_sources,
            "automation_windows": self.windows_json(),
            "automation_windows_text": self.windows_text(),
        })
    }
}
