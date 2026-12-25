//! Declared windows, presence verdict, forecast and activity log.
use serde_json::{Map, Value};
use std::collections::HashMap;
use std::path::Path;

use crate::state::Shared;
use crate::util::{capture, env_s, local_tm, now, now_f, read, write_atomic, ymd};

pub const INTERACTIVE: [&str; 3] = ["at_tower", "at_mac", "at_phone"];

/// "2026-11-20T22:41:03-05:00" in local time (no timezone dependency).
pub fn iso_local(t: i64) -> String {
    let tm = local_tm(t);
    let off = tm.tm_gmtoff;
    let sign = if off < 0 { '-' } else { '+' };
    let o = off.abs();
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}{}{:02}:{:02}",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec,
        sign,
        o / 3600,
        (o % 3600) / 60
    )
}

pub fn is_interactive(state: &str) -> bool {
    INTERACTIVE.contains(&state)
}

// ---------------------------------------------------------------- config

#[derive(Clone)]
pub struct Windows {
    pub sleep_start: (u32, u32),
    pub sleep_end: (u32, u32),
    pub work_days: Vec<i64>,
    pub work_start: (u32, u32),
    pub work_end: (u32, u32),
}

fn hm(v: &str, def: (u32, u32)) -> (u32, u32) {
    let mut it = v.split(':');
    let h = it.next().and_then(|x| x.parse().ok());
    let m = it.next().and_then(|x| x.parse().ok());
    match (h, m) {
        (Some(h), Some(m)) => (h, m),
        _ => def,
    }
}

pub fn load_windows() -> Windows {
    let mut w = Windows {
        sleep_start: (2, 30),
        sleep_end: (8, 30),
        work_days: vec![1, 2, 3, 4, 5],
        work_start: (9, 0),
        work_end: (18, 30),
    };
    let path = env_s("TASKQ_PRESENCE_CONFIG", "/etc/taskq/presence.json");
    let Some(raw) = read(&path) else { return w };
    let Ok(v) = serde_json::from_str::<Value>(&raw) else { return w };
    if let Some(s) = v["sleep"].as_object() {
        if let Some(x) = s.get("start").and_then(|x| x.as_str()) {
            w.sleep_start = hm(x, w.sleep_start);
        }
        if let Some(x) = s.get("end").and_then(|x| x.as_str()) {
            w.sleep_end = hm(x, w.sleep_end);
        }
    }
    if let Some(s) = v["work"].as_object() {
        if let Some(days) = s.get("days").and_then(|x| x.as_array()) {
            w.work_days = days.iter().filter_map(|d| d.as_i64()).collect();
        }
        if let Some(x) = s.get("start").and_then(|x| x.as_str()) {
            w.work_start = hm(x, w.work_start);
        }
        if let Some(x) = s.get("end").and_then(|x| x.as_str()) {
            w.work_end = hm(x, w.work_end);
        }
    }
    w
}

/// Per-date overrides (day off / remote work) read from the taskq database.
/// One query every 5 min, never per HTTP request.
pub fn load_overrides() -> HashMap<String, String> {
    let mut out = HashMap::new();
    let Some(txt) = capture(
        "psql",
        &[
            "postgresql://taskq@127.0.0.1/taskq",
            "-tA",
            "-q",
            "-c",
            "select value from state where key='presence_overrides'",
        ],
        8,
    ) else {
        return out;
    };
    let txt = txt.trim();
    if txt.is_empty() {
        return out;
    }
    if let Ok(v) = serde_json::from_str::<Value>(txt) {
        if let Some(m) = v.as_object() {
            for (k, val) in m {
                if let Some(kind) = val.get("kind").and_then(|x| x.as_str()) {
                    out.insert(k.clone(), kind.to_string());
                }
            }
        }
    }
    out
}

/// (kind, end epoch) of the active window, or (None, None).
pub fn window_at(w: &Windows, ov: &HashMap<String, String>, t: i64) -> (Option<String>, Option<i64>) {
    let tm = local_tm(t);
    let today = ymd(t);
    let day_start = t - (tm.tm_hour as i64 * 3600 + tm.tm_min as i64 * 60 + tm.tm_sec as i64);
    let at = |h: (u32, u32)| day_start + h.0 as i64 * 3600 + h.1 as i64 * 60;
    let sleep_s = at(w.sleep_start);
    let sleep_e = at(w.sleep_end);
    let work_s = at(w.work_start);
    let work_e = at(w.work_end);
    let wday = tm.tm_wday as i64;
    // a window started yesterday can run today (sleep)
    for back in [1i64, 0] {
        let off = if back == 1 { -86400 } else { 0 };
        let s = sleep_s + off;
        let e = sleep_e + off;
        if s <= t && t < e {
            return (Some("sleep".into()), Some(e));
        }
        if back == 0 && w.work_days.contains(&wday) && !ov.contains_key(&today) {
            if work_s <= t && t < work_e {
                return (Some("work".into()), Some(work_e));
            }
        }
    }
    (None, None)
}

/// Next window boundaries (for the page).
pub fn transitions(w: &Windows, ov: &HashMap<String, String>, t: i64, count: usize) -> Vec<Value> {
    let mut out: Vec<(i64, String)> = Vec::new();
    for ahead in -1i64..8 {
        let day_t = t + ahead * 86400;
        let tm = local_tm(day_t);
        let day_start = day_t - (tm.tm_hour as i64 * 3600 + tm.tm_min as i64 * 60 + tm.tm_sec as i64);
        let at = |h: (u32, u32)| day_start + h.0 as i64 * 3600 + h.1 as i64 * 60;
        let mut add = |s: i64, e: i64, kind: &str| {
            let (tn, te) = match kind {
                "sleep" => ("sleep start", "sleep end"),
                _ => ("work start", "work end"),
            };
            for (x, label) in [(s, tn.to_string()), (e, te.to_string())] {
                if x > t {
                    out.push((x, label));
                }
            }
        };
        add(at(w.sleep_start), at(w.sleep_end), "sleep");
        let day = ymd(day_t);
        if w.work_days.contains(&(tm.tm_wday as i64)) && !ov.contains_key(&day) {
            add(at(w.work_start), at(w.work_end), "work");
        }
    }
    out.sort_by_key(|x| x.0);
    out.truncate(count);
    out.into_iter()
        .map(|(x, label)| serde_json::json!({"at": iso_local(x), "epoch": x, "label": label}))
        .collect()
}

// ---------------------------------------------------------------- verdict

pub struct Verdict {
    pub state: String,
    pub why: String,
    pub absent_confident: bool,
    pub location: String,
    pub location_why: String,
}

/// Verdict based on the devices, then on the location, then on the habits.
#[allow(clippy::too_many_arguments)]
pub fn verdict(
    w: &Windows,
    ov: &HashMap<String, String>,
    t: i64,
    active_device: Option<&str>,
    why_active: &str,
    location: &str,
    location_why: &str,
    phone_state: &str,
    phone_off_for: i64,
    mac_quiet: bool,
    connected_why: &str,
) -> Verdict {
    let (kind, _) = window_at(w, ov, t);
    let kind = kind.unwrap_or_default();
    let base = |state: &str, why: String, absent: bool| Verdict {
        state: state.to_string(),
        why,
        absent_confident: absent,
        location: location.to_string(),
        location_why: location_why.to_string(),
    };
    match active_device {
        Some("tower") => return base("at_tower", why_active.to_string(), false),
        Some(d @ ("mac" | "phone")) => {
            return base(&format!("at_{d}"), why_active.to_string(), true)
        }
        _ => {}
    }
    if location == "work" {
        return base("away_work", location_why.to_string(), true);
    }
    if location == "out" {
        return base("away_out", location_why.to_string(), true);
    }
    let tm = local_tm(t);
    let night = !(11..23).contains(&tm.tm_hour);
    let at_home_or_unknown = location.is_empty() || location == "home" || location == "unknown";
    if night && phone_off_for >= 20 * 60 && mac_quiet && at_home_or_unknown {
        return base(
            "away_sleep",
            format!("night, phone off for {} min, Mac at rest", phone_off_for / 60),
            true,
        );
    }
    if kind == "sleep" {
        let _ = phone_state;
        return base("away_sleep", "sleep window, no active device".into(), true);
    }
    if kind == "work" && location != "home" {
        let mut why = "work window, no active device".to_string();
        if !connected_why.is_empty() {
            why.push_str(&format!(" (last interaction: {connected_why})"));
        }
        return base("away_work", why, true);
    }
    if location == "out?" {
        return base("away_out", location_why.to_string(), true);
    }
    base(
        "home_idle",
        if location == "home" {
            "at home, no active device".to_string()
        } else if connected_why.is_empty() {
            "no active device".to_string()
        } else {
            connected_why.to_string()
        },
        false,
    )
}

/// The `needs_absence` gate of the taskq queue.
pub fn may_start(state: &str, absent_confident: bool, connected: bool) -> (bool, String) {
    match state {
        "at_tower" => (false, "marc is using tower".into()),
        "at_mac" => (true, "marc is on mac, tower free".into()),
        "at_phone" => (true, "marc is on phone, tower free".into()),
        "away_out" | "away_work" | "away_sleep" if absent_confident => {
            (true, format!("marc away ({state})"))
        }
        _ => {
            if absent_confident {
                (true, "marc away (window)".into())
            } else if !connected {
                (true, "marc away (no recent interaction)".into())
            } else {
                (false, "marc active (recent interaction)".into())
            }
        }
    }
}

// ---------------------------------------------------------------- forecast

pub const SLOT_MIN: i64 = 15;
const SLOTS_DAY: i64 = 24 * 60 / SLOT_MIN;
const SLOTS_WEEK: i64 = 7 * SLOTS_DAY;
const HALF_LIFE_DAYS: f64 = 21.0;

pub fn slot_of(t: i64) -> i64 {
    let tm = local_tm(t);
    (tm.tm_wday as i64 * 1440 + tm.tm_hour as i64 * 60 + tm.tm_min as i64) / SLOT_MIN
}

/// `tm_wday` is 0 = Sunday, so the working week is 1..=5.
/// Getting this wrong splits the priors as (Sun..Thu, Fri..Sat) instead of
/// (Mon..Fri, Sat..Sun).
pub fn is_weekday(wday: i64) -> bool {
    (1..=5).contains(&wday)
}

#[derive(Default)]
pub struct Model {
    pub week: Vec<[f64; 2]>,
    pub day: Vec<[f64; 2]>, // 2 * 96: working day / weekend
    pub samples: u64,
}

impl Model {
    pub fn p(&self, slot: i64) -> f64 {
        let slot = slot.rem_euclid(SLOTS_WEEK);
        let [a, tot] = self
            .week
            .get(slot as usize)
            .copied()
            .unwrap_or([0.0, 0.0]);
        let d = (slot % SLOTS_DAY) as usize;
        let [da, dtot] = self
            .day
            .get(d * 2 + if is_weekday(slot / SLOTS_DAY) { 0 } else { 1 })
            .copied()
            .unwrap_or([0.0, 0.0]);
        let prior = (da + 1.0) / (dtot + 2.0);
        let k = 10.0;
        (a + k * prior) / (tot + k)
    }
}

/// Labelled minutes: Hermes user messages, Mac screen, activity
/// log, old history.jsonl (after the cleanup date).

/// Minutes labelled present / absent, kept in memory and fed incrementally.
///
/// The model used to be rebuilt every 5 min from scratch: the whole Hermes
/// history plus 20 MB of JSON lines parsed again to learn five new minutes.
/// A label only ever goes from absent to present, whatever the order, so
/// adding the new lines gives exactly the same map as reading everything.
pub struct Labels {
    map: HashMap<i64, bool>,
    /// Log name -> bytes already consumed.
    logs: [(&'static str, u64); 2],
    mac_mtime: Option<std::time::SystemTime>,
    /// Oldest labelled minute, and the range where the gaps are filled.
    first: i64,
    filled: Option<(i64, i64)>,
    clean_since: i64,
}

impl Labels {
    pub fn new() -> Self {
        Labels {
            map: HashMap::new(),
            logs: [("history.jsonl", 0), ("activity.jsonl", 0)],
            mac_mtime: None,
            first: i64::MAX,
            filled: None,
            // history.jsonl written before 2026-11-20 23:00 EST is polluted (presence
            // "stuck" after a night-time message): we do not learn from it.
            clean_since: env_s("PRESENCE_CLEAN_SINCE", "1795234800").parse().unwrap_or(0),
        }
    }

    fn mark(&mut self, minute: i64, active: bool) {
        self.first = self.first.min(minute);
        if active {
            self.map.insert(minute, true);
        } else {
            self.map.entry(minute).or_insert(false);
        }
    }

    /// Adds what appeared since the last call. `messages`: minutes of new
    /// Hermes user messages.
    pub fn update(&mut self, dir: &Path, messages: &[i64]) {
        for m in messages {
            for k in (m - 5)..=(m + 5) {
                self.mark(k, true);
            }
        }
        self.mac_display(&dir.join("mac_display.json"));
        for i in 0..self.logs.len() {
            let (name, from) = self.logs[i];
            self.logs[i].1 = self.tail(&dir.join(name), from);
        }
        self.fill_gaps(now() / 60);
    }

    /// Mac screen on (pmset intervals).
    fn mac_display(&mut self, path: &Path) {
        let mtime = std::fs::metadata(path).and_then(|m| m.modified()).ok();
        if mtime.is_none() || mtime == self.mac_mtime {
            return;
        }
        self.mac_mtime = mtime;
        let Some(raw) = read(&path.to_string_lossy()) else { return };
        let Ok(v) = serde_json::from_str::<Value>(&raw) else { return };
        let Some(evs) = v["events"].as_array() else { return };
        let mut on: Option<i64> = None;
        for e in evs {
            let Some(t) = e.get(0).and_then(|x| x.as_i64()) else { continue };
            let kind = e.get(1).and_then(|x| x.as_str()).unwrap_or("");
            if kind == "on" {
                on = on.or(Some(t));
            } else if let Some(s) = on.take() {
                if t - s < 16 * 3600 {
                    for m in (s / 60)..=(t / 60) {
                        self.mark(m, true);
                    }
                }
            }
        }
    }

    /// Reads the complete lines written past `from`, returns the new offset.
    fn tail(&mut self, path: &Path, from: u64) -> u64 {
        use std::io::{BufRead, Seek, SeekFrom};
        let Ok(mut fh) = std::fs::File::open(path) else { return from };
        let len = fh.metadata().map(|m| m.len()).unwrap_or(0);
        // shorter than what we read: the log was compacted, start over
        let mut at = if len < from { 0 } else { from };
        if len == at || fh.seek(SeekFrom::Start(at)).is_err() {
            return at;
        }
        let mut rd = std::io::BufReader::with_capacity(1 << 16, fh);
        let mut line = Vec::new();
        loop {
            line.clear();
            match rd.read_until(b'\n', &mut line) {
                Ok(n) if n > 0 && line.last() == Some(&b'\n') => at += n as u64,
                // end of file, or a line still being written: next time
                _ => return at,
            }
            let Ok(v) = serde_json::from_slice::<Value>(&line) else { continue };
            let Some(t) = v["t"].as_i64() else { continue };
            if t >= self.clean_since {
                self.mark(t / 60, v["state"].as_str().map(is_interactive).unwrap_or(false));
            }
        }
    }

    /// gaps = absent (inside the covered period)
    fn fill_gaps(&mut self, last: i64) {
        if self.first == i64::MAX {
            return;
        }
        let (lo, hi) = self.filled.unwrap_or((self.first, self.first));
        for m in (self.first..lo).chain(hi..last) {
            self.map.entry(m).or_insert(false);
        }
        self.filled = Some((self.first.min(lo), last.max(hi)));
    }
}

pub fn build_model(lab: &Labels) -> Model {
    let mut m = Model {
        week: vec![[0.0, 0.0]; SLOTS_WEEK as usize],
        day: vec![[0.0, 0.0]; SLOTS_DAY as usize * 2],
        samples: 0,
    };
    let lam = std::f64::consts::LN_2 / (HALF_LIFE_DAYS * 86400.0);
    let n = now();
    for (minute, act) in &lab.map {
        let t = minute * 60;
        let w = (-lam * (n - t).max(0) as f64).exp();
        let slot = slot_of(t);
        let a = if *act { w } else { 0.0 };
        m.week[slot as usize][0] += a;
        m.week[slot as usize][1] += w;
        let d = (slot % SLOTS_DAY) as usize;
        let idx = d * 2 + if is_weekday(slot / SLOTS_DAY) { 0 } else { 1 };
        m.day[idx][0] += a;
        m.day[idx][1] += w;
        m.samples += 1;
    }
    eprintln!("[presence] model: {} labelled minutes", m.samples);
    m
}

/// Next calm periods of at least `min_minutes`.
pub fn best_windows(m: &Model, t: i64, min_minutes: i64, count: usize, threshold: f64) -> Vec<Value> {
    let mut out = Vec::new();
    let cur = slot_of(t);
    let base = t / (SLOT_MIN * 60) * SLOT_MIN * 60;
    let mut start: Option<i64> = None;
    let mut sum = 0.0;
    let mut n = 0;
    for i in 1..(2 * SOLTS_MAX) {
        let p = m.p(cur + i);
        if p < threshold {
            if start.is_none() {
                start = Some(i);
                sum = 0.0;
                n = 0;
            }
            sum += p;
            n += 1;
        }
        let last = i == SOLTS_MAX - 1;
        if (p >= threshold || last) && start.is_some() {
            let s = start.take().unwrap();
            let length = (i - s) * SLOT_MIN;
            if length >= min_minutes && n > 0 {
                out.push(serde_json::json!({
                    "start": base + s * SLOT_MIN * 60,
                    "minutes": length,
                    "p_mean": (sum / n as f64 * 1000.0).round() / 1000.0,
                }));
            }
            if out.len() >= count {
                break;
            }
        }
    }
    out
}

const SOLTS_MAX: i64 = 2 * 24 * 60 / SLOT_MIN;

/// Forecast: present now, or soon (habit + triggers).
pub fn forecast(sh: &Shared, model: &Model, snap_devices: &Map<String, Value>, state: &str) -> Value {
    let t = now();
    let cur = slot_of(t);
    let steps = 30 / SLOT_MIN + 1;
    let p_next = (0..steps).map(|i| model.p(cur + i)).fold(0.0f64, f64::max);
    let p_now = model.p(cur);
    let location = snap_devices.get("location").and_then(|v| v.as_str()).unwrap_or("");
    let mut triggers: Vec<String> = Vec::new();
    let prev = sh.forecast.lock().unwrap().clone();
    let prev_loc = prev["location"].as_str().unwrap_or("");
    if ["out", "out?", "work"].contains(&prev_loc) && location == "home" {
        triggers.push("return home detected".into());
    }
    let phone = snap_devices.get("phone").and_then(|v| v.as_object());
    if let Some(p) = phone {
        if p.get("state").and_then(|v| v.as_str()) == Some("verrouille") && !is_interactive(state) {
            triggers.push("phone on (screen locked)".into());
        }
    }
    if let Some(m) = snap_devices.get("mac").and_then(|v| v.as_object()) {
        let on = m.get("online").and_then(|v| v.as_bool()).unwrap_or(false);
        let display = m.get("display_on").and_then(|v| v.as_bool()).unwrap_or(false);
        let active = m.get("active").and_then(|v| v.as_bool()).unwrap_or(false);
        let idle = m.get("idle_s").and_then(|v| v.as_f64()).unwrap_or(1e9);
        if on && display && !active && idle < 600.0 {
            triggers.push("Mac on, used less than 10 min ago".into());
        }
    }
    if let Some(last) = snap_devices
        .get("last_active")
        .and_then(|v| v.as_object())
        .and_then(|m| m.get("any"))
        .and_then(|v| v.as_i64())
    {
        if t - last < 20 * 60 && !is_interactive(state) {
            triggers.push(format!("active {} min ago", (t - last) / 60));
        }
    }
    let present = is_interactive(state);
    let sticky = prev["reserve_until"].as_i64().unwrap_or(0) > t;
    let threshold: f64 = env_s("PRESENCE_RESERVE_P", "0.45").parse().unwrap_or(0.45);
    let mut reserve = present || !triggers.is_empty() || p_next >= threshold || sticky;
    if (state == "away_out" || state == "away_work") && triggers.is_empty() {
        reserve = present; // outside: the hourly habit is not enough
    }
    let why = if present {
        "present now".to_string()
    } else if !triggers.is_empty() {
        triggers.join("; ")
    } else if p_next >= threshold {
        format!("habit: P(present < 30 min) = {:.0}%", p_next * 100.0)
    } else if sticky {
        "reservation held (hysteresis)".to_string()
    } else {
        format!("calm forecast (P = {:.0}%)", p_next * 100.0)
    };
    let reserve_until = if reserve {
        t + 20 * 60
    } else {
        prev["reserve_until"].as_i64().unwrap_or(0)
    };
    // Learned weekday/weekend contrast over the waking window (08:00-24:00):
    // the per-day-type prior is what lets a Saturday inherit from the previous
    // Saturdays AND Sundays, so a weekend that is busier than the working week
    // shows up even after few samples. Nights are left out: they dilute the
    // contrast that matters during the day.
    let mut wd_sum = 0.0;
    let mut we_sum = 0.0;
    for d in 0..7i64 {
        for h in 8..24i64 {
            let p = model.p(d * SLOTS_DAY + h * 4);
            if is_weekday(d) {
                wd_sum += p;
            } else {
                we_sum += p;
            }
        }
    }
    let wd_mean = wd_sum / (5.0 * 16.0);
    let we_mean = we_sum / (2.0 * 16.0);
    let daytype = if is_weekday(slot_of(t) / SLOTS_DAY) {
        "weekday"
    } else {
        "weekend"
    };
    let mut fc = serde_json::json!({
        "at": t,
        "state": state,
        "location": location,
        "daytype": daytype,
        "p_now": (p_now * 1000.0).round() / 1000.0,
        "p_next_30": (p_next * 1000.0).round() / 1000.0,
        "reserve": reserve,
        "reserve_until": reserve_until,
        "why": why,
        "triggers": triggers,
        "samples": model.samples,
        "habit": {
            "weekday": (wd_mean * 1000.0).round() / 1000.0,
            "weekend": (we_mean * 1000.0).round() / 1000.0,
            "weekend_ratio": ((we_mean / wd_mean.max(0.001)) * 100.0).round() / 100.0,
        },
        "best_windows": best_windows(model, t, 60, 4, 0.2),
    });
    let curve: Vec<Value> = (0..SLOTS_DAY)
        .map(|i| {
            let slot_t = (t / (SLOT_MIN * 60) + i) * SLOT_MIN * 60;
            serde_json::json!({
                "t": slot_t,
                "p": (model.p(cur + i) * 1000.0).round() / 1000.0,
            })
        })
        .collect();
    *sh.curve.lock().unwrap() = curve.clone();
    fc["curve"] = Value::Array(curve.into_iter().take(48).collect());
    fc
}

// ---------------------------------------------------------------- journal

/// CPU (cores) consumed by user.slice and by system unit since the last
/// sample. cgroup file reads only: no fork.
#[derive(Default)]
pub struct CpuSampler {
    prev: HashMap<String, u64>,
    at: f64,
}

impl CpuSampler {
    fn usage(path: &str) -> Option<u64> {
        let txt = read(&format!("{path}/cpu.stat"))?;
        for line in txt.lines() {
            if let Some(v) = line.strip_prefix("usage_usec ") {
                return v.trim().parse().ok();
            }
        }
        None
    }

    pub fn sample(&mut self) -> Value {
        let t = now_f();
        let mut cur: HashMap<String, u64> = HashMap::new();
        for (name, path) in [
            ("user:marc", "/sys/fs/cgroup/user.slice/user-1000.slice"),
            ("user:hermes", "/sys/fs/cgroup/user.slice/user-988.slice"),
        ] {
            if let Some(u) = Self::usage(path) {
                cur.insert(name.into(), u);
            }
        }
        if let Ok(entries) = std::fs::read_dir("/sys/fs/cgroup/system.slice") {
            for e in entries.flatten() {
                let name = e.file_name().to_string_lossy().to_string();
                if name.ends_with(".service") || name.ends_with(".scope") {
                    if let Some(u) = Self::usage(&e.path().to_string_lossy()) {
                        cur.insert(name, u);
                    }
                }
            }
        }
        let mut out = Map::new();
        if self.at > 0.0 {
            let dt_us = (t - self.at).max(1.0) * 1e6;
            for (k, v) in &cur {
                if let Some(old) = self.prev.get(k) {
                    if v >= old {
                        let cores = (v - old) as f64 / dt_us;
                        if cores >= 0.02 || k.starts_with("user:") {
                            out.insert(k.clone(), Value::from((cores * 100.0).round() / 100.0));
                        }
                    }
                }
            }
        }
        self.prev = cur;
        self.at = t;
        Value::Object(out)
    }
}

/// One line per minute: presence, device, location, CPU of background tasks.
pub fn log_activity(sh: &Shared, snap: &Value, sample: &Value) {
    let line = serde_json::json!({
        "t": now(),
        "state": snap["presence"]["state"],
        "device": snap["devices"]["active_device"],
        "loc": snap["devices"]["location"],
        "mac": snap["devices"]["mac"]["state"],
        "phone": snap["devices"]["phone"]["state"],
        "home_wifi": snap["devices"]["phone"]["home_wifi"],
        "hermes_msg_15m": snap["hermes"]["messages_15m"],
        "reserve": snap["forecast"]["reserve"],
        "cpu": sample,
    });
    let path = format!("{}/activity.jsonl", sh.state_dir);
    use std::io::Write;
    if let Ok(mut fh) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(fh, "{line}");
    }
    if let Ok(meta) = std::fs::metadata(&path) {
        if meta.len() > 40_000_000 {
            // compaction: we keep the last 30 MB, cut on a line boundary. A line
            // count (200,000) weighed MORE than the 40 MB limit: past it, the
            // whole file would have been rewritten every minute.
            if let Some(txt) = read(&path) {
                let mut cut = txt.len().saturating_sub(30_000_000);
                while !txt.is_char_boundary(cut) {
                    cut += 1;
                }
                if let Some(nl) = txt[cut..].find('\n') {
                    write_atomic(&path, &txt[cut + nl + 1..]);
                }
            }
        }
    }
}

// ---------------------------------------------------------------- timeline

/// Compact series of the last `hours` hours, for the page graph.
///
/// Format deliberately byte-frugal (24 h = 1440 points): lists of
/// values + dictionaries, instead of repeated objects.
pub fn timeline(sh: &Shared, hours: i64) -> String {
    let now_t = now();
    if let Ok(g) = sh.timeline.lock() {
        if let Some((at, body)) = g.as_ref() {
            if now_t - *at < 15 {
                return body.clone();
            }
        }
    }
    let from = now_t - hours * 3600;
    type Cell = (String, String, String, bool, f64, f64, String);
    let mut pts: std::collections::BTreeMap<i64, Cell> = std::collections::BTreeMap::new();
    // Source of truth: Postgres (one row per minute). If the database is
    // unreachable, we fall back to the file logs: the graph must
    // never disappear just because the database is ailing.
    let mut pg_ok = false;
    match crate::store::samples_since(hours) {
        Ok(rows) => {
            pg_ok = true;
            for r in rows {
                pts.insert(
                    r.t / 60,
                    (
                        r.state.unwrap_or_default(),
                        r.device.unwrap_or_default(),
                        r.loc.unwrap_or_default(),
                        r.reserve.unwrap_or(false),
                        r.cpu_user.map(|v| v as f64).unwrap_or(-1.0),
                        r.cpu_top.map(|v| v as f64).unwrap_or(-1.0),
                        r.top_unit.unwrap_or_default(),
                    ),
                );
            }
        }
        Err(e) => eprintln!("[presence] postgres (timeline) : {e}"),
    }
    // 1. fallback : rich log (activity.jsonl) then history (history.jsonl)
    let read_lines = |name: &str| -> Vec<Value> {
        let mut out = Vec::new();
        if let Some(txt) = read(&format!("{}/{name}", sh.state_dir)) {
            for line in txt.lines() {
                if let Ok(v) = serde_json::from_str::<Value>(line) {
                    out.push(v);
                }
            }
        }
        out
    };
    if !pg_ok {
    for v in read_lines("history.jsonl") {
        let Some(t) = v["t"].as_i64() else { continue };
        if t < from {
            continue;
        }
        let e = pts.entry(t / 60).or_insert_with(|| {
            (String::new(), String::new(), String::new(), false, -1.0, -1.0, String::new())
        });
        e.0 = v["state"].as_str().unwrap_or("").to_string();
        e.1 = v["device"].as_str().unwrap_or("").to_string();
        e.2 = v["loc"].as_str().unwrap_or("").to_string();
    }
    for v in read_lines("activity.jsonl") {
        let Some(t) = v["t"].as_i64() else { continue };
        if t < from {
            continue;
        }
        let mut user = 0.0;
        let mut top = -1.0;
        let mut topname = String::new();
        if let Some(cpu) = v["cpu"].as_object() {
            for (k, val) in cpu {
                let cores = val.as_f64().unwrap_or(0.0);
                if k.starts_with("user:") {
                    user += cores;
                } else if cores > top {
                    top = cores;
                    topname = k.trim_end_matches(".service").trim_end_matches(".scope").to_string();
                }
            }
        }
        let e = pts.entry(t / 60).or_insert_with(|| {
            (String::new(), String::new(), String::new(), false, -1.0, -1.0, String::new())
        });
        if e.0.is_empty() {
            e.0 = v["state"].as_str().unwrap_or("").to_string();
            e.1 = v["device"].as_str().unwrap_or("").to_string();
            e.2 = v["loc"].as_str().unwrap_or("").to_string();
        }
        e.3 = v["reserve"].as_bool().unwrap_or(false);
        e.4 = user;
        e.5 = top;
        e.6 = topname;
    }
    } // end of the file fallback
    // 2. label dictionaries
    let mut states: Vec<String> = Vec::new();
    let mut devices: Vec<String> = Vec::new();
    let mut locs: Vec<String> = Vec::new();
    let idx = |list: &mut Vec<String>, v: &str| -> i64 {
        if v.is_empty() {
            return -1;
        }
        match list.iter().position(|x| x == v) {
            Some(i) => i as i64,
            None => {
                list.push(v.to_string());
                (list.len() - 1) as i64
            }
        }
    };
    let mut rows: Vec<Value> = Vec::with_capacity(pts.len());
    let mut present_min = 0i64;
    let mut cpu_present = 0.0;
    let mut cpu_absent = 0.0;
    let mut cpu_absent_n = 0i64;
    for (minute, (state, device, loc, reserve, user, top, topname)) in &pts {
        let si = idx(&mut states, state);
        let di = idx(&mut devices, device);
        let li = idx(&mut locs, loc);
        let present = is_interactive(state);
        if present {
            present_min += 1;
        }
        if *user >= 0.0 {
            if present {
                cpu_present += user + top.max(0.0);
            } else {
                cpu_absent += user + top.max(0.0);
                cpu_absent_n += 1;
            }
        }
        rows.push(serde_json::json!([
            minute * 60,
            si,
            di,
            li,
            if *reserve { 1 } else { 0 },
            if *user >= 0.0 { Value::from((user * 100.0).round() / 100.0) } else { Value::Null },
            if *top >= 0.0 { Value::from((top * 100.0).round() / 100.0) } else { Value::Null },
            topname
        ]));
    }
    let forecast: Vec<Value> = sh
        .curve
        .lock()
        .map(|c| c.clone())
        .unwrap_or_default()
        .into_iter()
        .map(|v| serde_json::json!([v["t"], v["p"]]))
        .collect();
    let fc = sh.forecast.lock().unwrap().clone();
    let out = serde_json::json!({
        "now": now_t,
        "hours": hours,
        "states": states,
        "devices": devices,
        "locs": locs,
        "pts": rows,
        "forecast": forecast,
        "calm": fc["best_windows"].clone(),
        "heat": sh.heat.lock().map(|h| h.clone()).unwrap_or(Value::Null),
        "habit": fc["habit"].clone(),
        "daytype": fc["daytype"].clone(),
        "reserve": fc["reserve"].clone(),
        "stats": {
            "present_minutes": present_min,
            "points": pts.len(),
            "cpu_present_avg": if present_min > 0 { (cpu_present / present_min as f64 * 100.0).round() / 100.0 } else { 0.0 },
            "cpu_absent_avg": if cpu_absent_n > 0 { (cpu_absent / cpu_absent_n as f64 * 100.0).round() / 100.0 } else { 0.0 },
        },
    })
    .to_string();
    if let Ok(mut g) = sh.timeline.lock() {
        *g = Some((now_t, out.clone()));
    }
    if let Ok(mut body) = sh.timeline_body.lock() {
        *body = out.clone();
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn append(dir: &Path, name: &str, txt: &str) {
        let mut fh = std::fs::OpenOptions::new().create(true).append(true).open(dir.join(name)).unwrap();
        fh.write_all(txt.as_bytes()).unwrap();
    }

    fn line(minute: i64, state: &str) -> String {
        format!("{{\"t\":{},\"state\":\"{state}\"}}\n", minute * 60)
    }

    /// Fed step by step = built once from everything.
    #[test]
    fn incremental_labels_match_a_full_build() {
        let dir = std::env::temp_dir().join(format!("presence-labels-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let base = now() / 60 - 3000;
        let mut inc = Labels::new();
        let mut messages = Vec::new();
        for step in 0..20i64 {
            let m = base + step * 100;
            append(&dir, "history.jsonl", &line(m, if step % 3 == 0 { "at_mac" } else { "home_idle" }));
            append(&dir, "activity.jsonl", &line(m, if step % 4 == 0 { "at_tower" } else { "away_out" }));
            // a line cut in the middle, completed on the next step
            let l = line(m + 7, "at_phone");
            append(&dir, "activity.jsonl", &l[..9]);
            let msg = if step == 11 { base - 500 } else { m + 30 };
            messages.push(msg);
            inc.update(&dir, &[msg]);
            append(&dir, "activity.jsonl", &l[9..]);
        }
        let ev = format!("{{\"events\":[[{},\"on\"],[{},\"off\"]]}}", base * 60, (base + 40) * 60);
        std::fs::write(dir.join("mac_display.json"), ev).unwrap();
        inc.update(&dir, &[]);
        let mut full = Labels::new();
        full.update(&dir, &messages);
        full.fill_gaps(now() / 60);
        inc.fill_gaps(now() / 60);
        assert_eq!(inc.map, full.map);
        assert!(inc.map[&(base + 7)] && inc.map[&(base + 20)] && !inc.map[&(base + 190)]);
        // compaction: the file shrinks, nothing is lost and new lines are seen
        std::fs::write(dir.join("activity.jsonl"), line(base + 2990, "at_mac")).unwrap();
        inc.update(&dir, &[]);
        assert!(inc.map[&(base + 2990)] && inc.map[&(base + 7)]);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
