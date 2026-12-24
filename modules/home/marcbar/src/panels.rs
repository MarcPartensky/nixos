//! The panels that open under the bar: one widget tree per PanelId, updated
//! in place by `apply`. Lists are rebuilt only when their data changed, so a
//! refresh never steals a row from under a click.

use crate::feeds::Rows;
use crate::icons::{Icon, IconView};
use crate::sys::{self, Action, Audio, Day, Hour, PanelId, Slider, Status, Weather, WifiNet};
use crate::Workers;
use gtk4::glib;
use gtk4::prelude::*;
use gtk4::{
    Adjustment, Align, Box as GtkBox, Button, DrawingArea, Grid, Label, Orientation, PasswordEntry,
    Scale, Switch,
};
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::{Duration, Instant};

pub const WEEKDAYS: [&str; 7] =
    ["lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche"];
pub const MONTHS: [&str; 12] = [
    "janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août", "septembre",
    "octobre", "novembre", "décembre",
];

pub fn capitalized(s: &str) -> String {
    let mut chars = s.chars();
    chars.next().map(|c| c.to_uppercase().chain(chars).collect()).unwrap_or_default()
}

/// "1er janvier", then "2 janvier".
pub fn day_number(day: i32) -> String {
    if day == 1 { "1er".into() } else { day.to_string() }
}

pub fn volume_icon(a: &Audio) -> Icon {
    match a.volume {
        _ if a.muted => Icon::VolumeMuted,
        v if v >= 0.5 => Icon::Volume(2),
        v if v > 0.0 => Icon::Volume(1),
        _ => Icon::Volume(0),
    }
}

// ---------------------------------------------------------------------------
// Small widgets
// ---------------------------------------------------------------------------

fn vbox(gap: i32) -> GtkBox {
    GtkBox::new(Orientation::Vertical, gap)
}

fn hbox(gap: i32) -> GtkBox {
    GtkBox::new(Orientation::Horizontal, gap)
}

fn label(class: &str, text: &str) -> Label {
    let l = Label::new(Some(text));
    if !class.is_empty() {
        l.add_css_class(class);
    }
    l.set_xalign(0.0);
    l
}

/// Label taking the free width, cut with an ellipsis when too long.
fn wide(class: &str, text: &str) -> Label {
    let l = label(class, text);
    l.set_hexpand(true);
    l.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    l
}

fn clear(b: &GtkBox) {
    while let Some(child) = b.first_child() {
        b.remove(&child);
    }
}

fn panel(width: i32) -> GtkBox {
    let b = vbox(10);
    b.set_width_request(width);
    b
}

fn badge(icon: Icon, on: bool) -> GtkBox {
    let b = GtkBox::new(Orientation::Horizontal, 0);
    b.add_css_class("badge");
    if on {
        b.add_css_class("on");
    }
    b.set_valign(Align::Center);
    let view = IconView::new(icon, 15);
    view.area.set_hexpand(true);
    // Explicit, or the child's expand flag would stretch the disc itself.
    b.set_hexpand(false);
    b.append(&view.area);
    b
}

fn button(class: &str, child: &impl IsA<gtk4::Widget>) -> Button {
    let b = Button::new();
    b.add_css_class(class);
    b.set_child(Some(child));
    b
}

fn text_button(text: &str) -> Button {
    let l = Label::new(Some(text));
    let b = button("flat", &l);
    b.set_hexpand(true);
    b
}

/// "key ........ value" lines in a card.
fn fill_facts<'a>(card: &GtkBox, facts: impl IntoIterator<Item = (&'a str, &'a str)>) {
    clear(card);
    for (key, value) in facts {
        let row = hbox(12);
        row.append(&wide("muted", key));
        let v = label("value", value);
        v.set_ellipsize(gtk4::pango::EllipsizeMode::End);
        row.append(&v);
        card.append(&row);
    }
    card.set_visible(card.first_child().is_some());
}

fn card(gap: i32) -> GtkBox {
    let b = vbox(gap);
    b.add_css_class("card");
    b
}

/// A switch that tells the user's clicks from our own updates.
struct Toggle {
    widget: Switch,
    quiet: Rc<Cell<bool>>,
    /// Ignore the polled state for a moment after a click: it is still the
    /// old one until the command has finished.
    touched: Rc<Cell<Option<Instant>>>,
}

const SETTLE: Duration = Duration::from_secs(4);

fn settling(touched: &Cell<Option<Instant>>, limit: Duration) -> bool {
    touched.get().is_some_and(|t| t.elapsed() < limit)
}

impl Toggle {
    fn new(on_user: impl Fn(bool) + 'static) -> Self {
        let widget = Switch::new();
        widget.set_valign(Align::Center);
        let quiet = Rc::new(Cell::new(false));
        let touched = Rc::new(Cell::new(None));
        let (q, t) = (quiet.clone(), touched.clone());
        widget.connect_active_notify(move |s| {
            if !q.get() {
                t.set(Some(Instant::now()));
                on_user(s.is_active());
            }
        });
        Self { widget, quiet, touched }
    }

    fn set(&self, on: bool) {
        if self.widget.is_active() == on {
            self.touched.set(None);
        } else if !settling(&self.touched, SETTLE) {
            self.quiet.set(true);
            self.widget.set_active(on);
            self.quiet.set(false);
        }
    }
}

struct SliderRow {
    row: GtkBox,
    scale: Scale,
    value: Label,
    quiet: Rc<Cell<bool>>,
    touched: Rc<Cell<Option<Instant>>>,
}

impl SliderRow {
    fn new(lead: &impl IsA<gtk4::Widget>, slider: Slider, workers: &Rc<Workers>) -> Self {
        let min = if slider == Slider::Brightness { 0.01 } else { 0.0 };
        let scale = Scale::new(
            Orientation::Horizontal,
            Some(&Adjustment::new(min, min, 1.0, 0.02, 0.1, 0.0)),
        );
        scale.set_draw_value(false);
        scale.set_hexpand(true);
        let value = label("value", "");
        value.set_width_chars(5);
        value.set_xalign(1.0);
        let row = hbox(8);
        row.append(lead);
        row.append(&scale);
        row.append(&value);
        let quiet = Rc::new(Cell::new(false));
        let touched = Rc::new(Cell::new(None));
        let (q, t, w, v) = (quiet.clone(), touched.clone(), workers.clone(), value.clone());
        scale.connect_value_changed(move |s| {
            v.set_text(&format!("{:.0} %", s.value() * 100.0));
            if !q.get() {
                t.set(Some(Instant::now()));
                w.slide(slider, s.value());
            }
        });
        Self { row, scale, value, quiet, touched }
    }

    fn set(&self, v: f64) {
        if settling(&self.touched, Duration::from_millis(1800)) {
            return;
        }
        self.quiet.set(true);
        self.scale.set_value(v);
        self.quiet.set(false);
        // A boosted volume (up to 150 %) shows its real figure.
        self.value.set_text(&format!("{:.0} %", v * 100.0));
    }
}

/// One line of feedback at the bottom of a panel.
#[derive(Clone)]
struct Notice(Label);

impl Notice {
    fn new() -> Self {
        let l = label("notice", "");
        l.set_wrap(true);
        l.set_max_width_chars(36);
        l.set_visible(false);
        Self(l)
    }
    fn show(&self, text: &str) {
        self.0.set_text(text);
        self.0.set_visible(!text.is_empty());
    }
    /// Outcome of an action: silence on success.
    fn outcome(&self) -> impl FnOnce(Result<(), String>) + 'static {
        let n = self.clone();
        move |r| match r {
            Ok(()) => n.show(""),
            Err(e) => n.show(&format!("Échec : {e}")),
        }
    }
}

// ---------------------------------------------------------------------------
// The panels
// ---------------------------------------------------------------------------

struct WeatherPanel {
    root: GtkBox,
    icon: IconView,
    temp: Label,
    condition: Label,
    city: Label,
    range: Label,
    hours: GtkBox,
    days: GtkBox,
    facts: GtkBox,
}

struct ClockPanel {
    root: GtkBox,
    title: Label,
    time: Label,
    grid: Grid,
    week: Label,
    /// Shown month, as months since year 0.
    month: Cell<i32>,
}

struct RowsPanel {
    root: GtkBox,
    facts: GtkBox,
    notice: Notice,
    error: &'static str,
    loaded: Cell<bool>,
}

struct WifiPanel {
    root: GtkBox,
    toggle: Toggle,
    current: GtkBox,
    current_name: Label,
    current_icon: IconView,
    facts: GtkBox,
    nets_title: Label,
    nets: GtkBox,
    shown: RefCell<Option<Vec<WifiNet>>>,
    secret: GtkBox,
    secret_title: Label,
    password: PasswordEntry,
    joining: RefCell<String>,
    /// A join is running, or has just failed: its outcome must be readable.
    waiting: Rc<Cell<bool>>,
    notice: Notice,
    actions: GtkBox,
}

struct BluetoothPanel {
    root: GtkBox,
    toggle: Toggle,
    list: GtkBox,
    shown: RefCell<Option<Vec<sys::BtDevice>>>,
    notice: Notice,
    actions: GtkBox,
}

struct SoundPanel {
    root: GtkBox,
    volume: SliderRow,
    volume_icon: IconView,
    mic: SliderRow,
    mic_icon: IconView,
    outputs: GtkBox,
    inputs: GtkBox,
    shown: RefCell<Option<(Vec<sys::Endpoint>, Vec<sys::Endpoint>)>>,
    notice: Notice,
}

struct ScreenPanel {
    root: GtkBox,
    brightness: SliderRow,
    night_row: GtkBox,
    night: Toggle,
    none: Label,
}

struct BatteryPanel {
    root: GtkBox,
    pct: Label,
    icon: IconView,
    remaining: Label,
    facts: GtkBox,
    modes_title: Label,
    modes: GtkBox,
    shown: RefCell<Option<(Vec<String>, String)>>,
    notice: Notice,
}

pub struct Panels {
    workers: Rc<Workers>,
    weather: WeatherPanel,
    clock: Rc<ClockPanel>,
    finance: RowsPanel,
    usage: RowsPanel,
    wifi: Rc<WifiPanel>,
    bluetooth: BluetoothPanel,
    sound: SoundPanel,
    screen: ScreenPanel,
    battery: BatteryPanel,
    last_wifi_scan: Cell<Option<Instant>>,
}

fn header(title: &str, end: Option<&gtk4::Widget>) -> GtkBox {
    let row = hbox(8);
    row.append(&wide("title", title));
    if let Some(w) = end {
        row.append(w);
    }
    row
}

fn launcher(workers: &Rc<Workers>, prog: &'static str, text: &str, notice: &Notice) -> Option<Button> {
    sys::in_path(prog).then(|| {
        let b = text_button(text);
        let (w, n) = (workers.clone(), notice.clone());
        b.connect_clicked(move |_| w.act(Action::Launch(prog), n.outcome()));
        b
    })
}

/// Icon button (mute) used as the lead of a slider.
fn mute_button(icon: &IconView, action: Action, workers: &Rc<Workers>) -> Button {
    let b = button("flat", &icon.area);
    b.add_css_class("icon");
    b.set_valign(Align::Center);
    let w = workers.clone();
    b.connect_clicked(move |_| w.act(action.clone(), |_| {}));
    b
}

impl Panels {
    pub fn new(workers: Rc<Workers>) -> Rc<Self> {
        Rc::new(Self {
            weather: WeatherPanel::new(),
            clock: ClockPanel::new(),
            finance: RowsPanel::new("Finances", "Base de données fin injoignable."),
            usage: RowsPanel::new("Consommation IA", "Tableau de bord usage injoignable."),
            wifi: WifiPanel::new(&workers),
            bluetooth: BluetoothPanel::new(&workers),
            sound: SoundPanel::new(&workers),
            screen: ScreenPanel::new(&workers),
            battery: BatteryPanel::new(),
            last_wifi_scan: Cell::new(None),
            workers,
        })
    }

    pub fn content(&self, id: PanelId) -> &GtkBox {
        match id {
            PanelId::Weather => &self.weather.root,
            PanelId::Clock => &self.clock.root,
            PanelId::Finance => &self.finance.root,
            PanelId::Usage => &self.usage.root,
            PanelId::Wifi => &self.wifi.root,
            PanelId::Bluetooth => &self.bluetooth.root,
            PanelId::Sound => &self.sound.root,
            PanelId::Screen => &self.screen.root,
            PanelId::Battery => &self.battery.root,
        }
    }

    /// The pointer left, but the open panel still has something to say.
    pub fn holding(&self, open: Option<PanelId>) -> bool {
        self.typing() || (open == Some(PanelId::Wifi) && self.wifi.waiting.get())
    }

    /// A password is being typed: neither hide nor switch panel.
    pub fn typing(&self) -> bool {
        self.wifi.secret.is_visible() && !self.wifi.password.text().is_empty()
    }

    pub fn opening(&self, id: PanelId) {
        match id {
            PanelId::Clock => self.clock.today(),
            PanelId::Wifi => {
                self.wifi.ask(None);
                self.wifi.notice.show("");
                let stale = self.last_wifi_scan.get().is_none_or(|t| t.elapsed() > Duration::from_secs(30));
                if stale {
                    self.last_wifi_scan.set(Some(Instant::now()));
                    self.workers.act(Action::WifiScan, |_| {});
                }
            }
            PanelId::Bluetooth => self.bluetooth.notice.show(""),
            PanelId::Sound => self.sound.notice.show(""),
            PanelId::Battery => self.battery.notice.show(""),
            _ => {}
        }
    }

    pub fn set_rows(&self, id: PanelId, rows: Option<Rows>) {
        let panel = if id == PanelId::Finance { &self.finance } else { &self.usage };
        panel.set(rows);
    }

    pub fn apply_weather(&self, w: &Weather) {
        self.weather.apply(w);
    }

    pub fn apply(&self, s: &Status) {
        self.wifi.apply(s, &self.workers);
        self.bluetooth.apply(s, &self.workers);
        self.sound.apply(s, &self.workers);
        self.screen.apply(s);
        self.battery.apply(s, &self.workers);
        self.clock.tick();
    }
}

// --- Weather ---------------------------------------------------------------

impl WeatherPanel {
    fn new() -> Self {
        let root = panel(400);
        let icon = IconView::new(Icon::Weather(3, true), 52);
        let temp = label("huge", "…");
        let (condition, city, range) = (label("title", "Météo"), label("muted", ""), label("muted", ""));
        let words = vbox(2);
        words.set_valign(Align::Center);
        words.set_hexpand(true);
        for l in [&condition, &range, &city] {
            words.append(l);
        }
        let top = hbox(14);
        top.append(&icon.area);
        top.append(&temp);
        top.append(&words);
        let hours = hbox(0);
        hours.add_css_class("card");
        hours.set_homogeneous(true);
        let days = card(6);
        let facts = hbox(0);
        facts.add_css_class("card");
        facts.set_homogeneous(true);
        root.append(&top);
        root.append(&hours);
        root.append(&days);
        root.append(&facts);
        for b in [&hours, &days, &facts] {
            b.set_visible(false);
        }
        Self { root, icon, temp, condition, city, range, hours, days, facts }
    }

    fn apply(&self, w: &Weather) {
        self.icon.set(Icon::Weather(w.code, w.day));
        self.temp.set_text(&format!("{}°", w.temp));
        self.condition.set_text(sys::condition(w.code));
        self.range.set_text(&format!("Ressenti {}°  ·  min. {}°  ·  max. {}°", w.feels, w.min, w.max));
        self.city.set_text(&w.city);

        clear(&self.hours);
        for h in &w.hours {
            self.hours.append(&hour_column(h));
        }
        self.hours.set_visible(!w.hours.is_empty());

        clear(&self.days);
        let low = w.days.iter().map(|d| d.min).min().unwrap_or(0);
        let high = w.days.iter().map(|d| d.max).max().unwrap_or(1);
        for d in &w.days {
            self.days.append(&day_row(d, low, high));
        }
        self.days.set_visible(!w.days.is_empty());

        clear(&self.facts);
        for (key, value) in [
            ("Vent", format!("{} km/h", w.wind)),
            ("Humidité", format!("{} %", w.humidity)),
            ("Indice UV", w.uv.to_string()),
            ("Lever", w.sunrise.clone()),
            ("Coucher", w.sunset.clone()),
        ] {
            let col = vbox(2);
            for l in [label("muted", key), label("value", &value)] {
                l.set_xalign(0.5);
                col.append(&l);
            }
            self.facts.append(&col);
        }
        self.facts.set_visible(true);
    }
}

fn hour_column(h: &Hour) -> GtkBox {
    let col = vbox(5);
    let icon = IconView::new(Icon::Weather(h.code, h.day), 20);
    let rain = if h.rain >= 10 { format!("{} %", h.rain) } else { String::new() };
    let (time, temp, rain) =
        (label("muted", &format!("{} h", h.hour)), label("value", &format!("{}°", h.temp)), label("rain", &rain));
    for l in [&time, &temp, &rain] {
        l.set_xalign(0.5);
    }
    col.append(&time);
    col.append(&icon.area);
    col.append(&temp);
    col.append(&rain);
    col
}

/// Day line with its min-max bar placed on the range of the whole week.
fn day_row(d: &Day, low: i32, high: i32) -> GtkBox {
    let row = hbox(8);
    let name = label("", &d.name);
    name.set_width_chars(5);
    row.append(&name);
    row.append(&IconView::new(Icon::Weather(d.code, true), 19).area);
    let rain = label("rain", &if d.rain >= 10 { format!("{} %", d.rain) } else { String::new() });
    rain.set_width_chars(5);
    row.append(&rain);
    let min = label("muted", &format!("{}°", d.min));
    min.set_width_chars(4);
    min.set_xalign(1.0);
    row.append(&min);
    let bar = DrawingArea::new();
    bar.set_hexpand(true);
    bar.set_valign(Align::Center);
    bar.set_content_height(5);
    let span = (high - low).max(1) as f64;
    let (a, b) = ((d.min - low) as f64 / span, (d.max - low) as f64 / span);
    bar.set_draw_func(move |_, cr, w, h| {
        let (w, h) = (w as f64, h as f64);
        let r = h / 2.0;
        cr.set_line_cap(gtk4::cairo::LineCap::Round);
        cr.set_line_width(h);
        let line = |from: f64, to: f64| {
            cr.move_to(r + from * (w - h), r);
            // A zero-length line still draws its round cap.
            cr.line_to(r + to * (w - h) + 0.01, r);
            let _ = cr.stroke();
        };
        cr.set_source_rgba(0.80, 0.84, 0.96, 0.14);
        line(0.0, 1.0);
        cr.set_source_rgb(0.706, 0.745, 0.996);
        line(a, b);
    });
    row.append(&bar);
    let max = label("value", &format!("{}°", d.max));
    max.set_width_chars(4);
    row.append(&max);
    row
}

// --- Clock and calendar ------------------------------------------------------

impl ClockPanel {
    fn new() -> Rc<Self> {
        let root = panel(268);
        let time = label("huge", "");
        time.set_xalign(0.5);
        let title = wide("title", "");
        let arrow = |icon| {
            let b = button("flat", &IconView::new(icon, 14).area);
            b.add_css_class("icon");
            b
        };
        let (before, after) = (arrow(Icon::ChevronLeft), arrow(Icon::ChevronRight));
        let head = hbox(2);
        head.append(&title);
        head.append(&before);
        head.append(&after);
        let grid = Grid::new();
        grid.add_css_class("cal");
        grid.set_column_homogeneous(true);
        grid.set_halign(Align::Center);
        grid.set_column_spacing(4);
        let week = label("muted", "");
        week.set_xalign(0.5);
        root.append(&time);
        root.append(&week);
        root.append(&head);
        root.append(&grid);
        let me = Rc::new(Self { root, title, time, grid, week, month: Cell::new(0) });
        for (b, step) in [(before, -1), (after, 1)] {
            let c = Rc::downgrade(&me);
            b.connect_clicked(move |_| {
                if let Some(c) = c.upgrade() {
                    c.month.set(c.month.get() + step);
                    c.draw();
                }
            });
        }
        me
    }

    fn today(&self) {
        if let Ok(now) = glib::DateTime::now_local() {
            self.month.set(now.year() * 12 + now.month() - 1);
        }
        self.draw();
        self.tick();
    }

    fn tick(&self) {
        if let Ok(now) = glib::DateTime::now_local() {
            self.time.set_text(&format!("{:02}:{:02}", now.hour(), now.minute()));
            self.week.set_text(&format!(
                "{} {} {} {}  ·  semaine {}",
                capitalized(WEEKDAYS[now.day_of_week() as usize - 1]),
                day_number(now.day_of_month()),
                MONTHS[now.month() as usize - 1],
                now.year(),
                now.week_of_year()
            ));
        }
    }

    fn draw(&self) {
        while let Some(child) = self.grid.first_child() {
            self.grid.remove(&child);
        }
        let (year, month) = (self.month.get().div_euclid(12), self.month.get().rem_euclid(12));
        self.title.set_text(&format!("{} {year}", capitalized(MONTHS[month as usize])));
        let cell = |text: &str, classes: &[&str], col: i32, row: i32| {
            let l = Label::new(Some(text));
            for c in classes {
                l.add_css_class(c);
            }
            self.grid.attach(&l, col, row, 1, 1);
        };
        for (i, d) in ["L", "M", "M", "J", "V", "S", "D"].iter().enumerate() {
            cell(d, &["head"], i as i32, 0);
        }
        let (Ok(first), Ok(now)) = (
            glib::DateTime::from_local(year, month + 1, 1, 12, 0, 0.0),
            glib::DateTime::now_local(),
        ) else {
            return;
        };
        // Six weeks from the Monday on or before the 1st: constant height.
        let lead = first.day_of_week() - 1;
        for i in 0..42 {
            let Ok(d) = first.add_days(i - lead) else { continue };
            let is_today = (d.year(), d.day_of_year()) == (now.year(), now.day_of_year());
            let classes: &[&str] = if is_today {
                &["today"]
            } else if d.month() != month + 1 {
                &["out"]
            } else {
                &[]
            };
            cell(&d.day_of_month().to_string(), classes, i % 7, 1 + i / 7);
        }
    }
}

// --- Finances and AI usage ---------------------------------------------------

impl RowsPanel {
    fn new(title: &str, error: &'static str) -> Self {
        let root = panel(300);
        root.append(&header(title, None));
        let facts = card(7);
        facts.set_visible(false);
        root.append(&facts);
        let notice = Notice::new();
        notice.show("Chargement…");
        root.append(&notice.0);
        Self { root, facts, notice, error, loaded: Cell::new(false) }
    }

    fn set(&self, rows: Option<Rows>) {
        match rows {
            Some(rows) => {
                fill_facts(&self.facts, rows.iter().map(|(k, v)| (k.as_str(), v.as_str())));
                self.loaded.set(true);
                self.notice.show("");
            }
            // The last known figures stay, flagged as such.
            None => {
                let suffix = if self.loaded.get() { " Derniers chiffres connus." } else { "" };
                self.notice.show(&format!("{}{suffix}", self.error));
            }
        }
    }
}

// --- Wi-Fi -------------------------------------------------------------------

impl WifiPanel {
    fn new(workers: &Rc<Workers>) -> Rc<Self> {
        let root = panel(330);
        let notice = Notice::new();
        let (w, n) = (workers.clone(), notice.clone());
        let toggle = Toggle::new(move |on| w.act(Action::WifiPower(on), n.outcome()));
        root.append(&header("Wi-Fi", Some(toggle.widget.upcast_ref())));

        let current = card(6);
        let current_icon = IconView::new(Icon::Wifi(3), 15);
        let disc = GtkBox::new(Orientation::Horizontal, 0);
        disc.add_css_class("badge");
        disc.add_css_class("on");
        current_icon.area.set_hexpand(true);
        disc.set_hexpand(false);
        disc.set_valign(Align::Center);
        disc.append(&current_icon.area);
        let current_name = wide("title", "");
        let line = hbox(10);
        line.append(&disc);
        line.append(&current_name);
        let leave = button("flat", &Label::new(Some("Déconnecter")));
        line.append(&leave);
        let facts = vbox(5);
        current.append(&line);
        current.append(&facts);
        root.append(&current);

        let nets_title = label("section", "Réseaux à proximité");
        let nets = vbox(1);
        root.append(&nets_title);
        root.append(&nets);

        let secret = card(8);
        let secret_title = wide("", "");
        let password = PasswordEntry::new();
        password.set_show_peek_icon(false);
        password.set_hexpand(true);
        let join = button("flat", &Label::new(Some("Rejoindre")));
        let cancel = button("flat", &Label::new(Some("Annuler")));
        let line = hbox(6);
        line.append(&password);
        line.append(&join);
        line.append(&cancel);
        secret.append(&secret_title);
        secret.append(&line);
        secret.set_visible(false);
        root.append(&secret);
        root.append(&notice.0);

        let actions = hbox(6);
        let scan = text_button("Rechercher");
        actions.append(&scan);
        if let Some(b) = launcher(workers, "nm-connection-editor", "Réglages avancés", &notice) {
            actions.append(&b);
        }
        root.append(&actions);

        let me = Rc::new(Self {
            root,
            toggle,
            current,
            current_name,
            current_icon,
            facts,
            nets_title,
            nets,
            shown: RefCell::default(),
            secret,
            secret_title,
            password,
            joining: RefCell::default(),
            waiting: Rc::default(),
            notice,
            actions,
        });

        let (w, n) = (workers.clone(), me.notice.clone());
        scan.connect_clicked(move |b| {
            b.set_sensitive(false);
            n.show("Recherche…");
            let (b, n) = (b.clone(), n.clone());
            w.act(Action::WifiScan, move |_| {
                b.set_sensitive(true);
                n.show("");
            });
        });
        let (p, w) = (Rc::downgrade(&me), workers.clone());
        leave.connect_clicked(move |_| {
            if let Some(p) = p.upgrade() {
                let ssid = p.current_name.text().to_string();
                w.act(Action::WifiLeave(ssid), p.notice.outcome());
            }
        });
        let submit = {
            let (p, w) = (Rc::downgrade(&me), workers.clone());
            Rc::new(move || {
                let Some(p) = p.upgrade() else { return };
                let (ssid, pw) = (p.joining.borrow().clone(), p.password.text().to_string());
                // WPA passphrases are 8 to 63 characters long.
                if pw.chars().count() < 8 {
                    p.notice.show("Le mot de passe fait au moins 8 caractères.");
                    return;
                }
                p.ask(None);
                p.join(&w, ssid, Some(pw));
            })
        };
        let s = submit.clone();
        join.connect_clicked(move |_| s());
        me.password.connect_activate(move |_| submit());
        let p = Rc::downgrade(&me);
        cancel.connect_clicked(move |_| {
            if let Some(p) = p.upgrade() {
                p.ask(None);
            }
        });
        me
    }

    /// Show the password field for a network, or put it away.
    fn ask(&self, ssid: Option<&str>) {
        self.password.set_text("");
        self.secret.set_visible(ssid.is_some());
        if let Some(ssid) = ssid {
            self.joining.replace(ssid.to_string());
            self.secret_title.set_text(&format!("Mot de passe de « {ssid} »"));
            self.password.grab_focus();
        }
    }

    fn join(&self, workers: &Rc<Workers>, ssid: String, password: Option<String>) {
        self.notice.show(&format!("Connexion à « {ssid} »…"));
        self.waiting.set(true);
        let (outcome, waiting) = (self.notice.outcome(), self.waiting.clone());
        workers.act(Action::WifiJoin { ssid, password }, move |result| {
            let read_time = if result.is_ok() { 1 } else { 5 };
            outcome(result);
            glib::timeout_add_seconds_local_once(read_time, move || waiting.set(false));
        });
    }

    fn apply(self: &Rc<Self>, s: &Status, workers: &Rc<Workers>) {
        self.toggle.set(s.wifi.on);
        self.actions.set_visible(s.wifi.on);
        let connected = !s.wifi.ssid.is_empty();
        self.current.set_visible(connected);
        self.current_name.set_text(&s.wifi.ssid);
        self.current_icon.set(Icon::Wifi(s.wifi.bars()));
        let Some(d) = &s.wifi_detail else { return };
        fill_facts(&self.facts, d.facts.iter().map(|(k, v)| (k.as_str(), v.as_str())));
        self.nets_title.set_visible(!d.nets.is_empty());
        if self.shown.borrow().as_ref() == Some(&d.nets) {
            return;
        }
        clear(&self.nets);
        for net in &d.nets {
            let line = hbox(10);
            line.append(&IconView::new(Icon::Wifi(net.bars), 16).area);
            line.append(&wide("", &net.ssid));
            if net.known {
                line.append(&label("muted", "connu"));
            }
            if net.secured {
                line.append(&IconView::new(Icon::Lock, 12).area);
            }
            let row = button("row", &line);
            let (p, w, net) = (Rc::downgrade(self), workers.clone(), net.clone());
            row.connect_clicked(move |_| {
                let Some(p) = p.upgrade() else { return };
                p.notice.show("");
                if net.known || !net.secured {
                    p.ask(None);
                    p.join(&w, net.ssid.clone(), None);
                } else if net.enterprise {
                    p.notice.show("Réseau d'entreprise (802.1X) : à créer dans les réglages avancés.");
                } else {
                    p.ask(Some(&net.ssid));
                }
            });
            self.nets.append(&row);
        }
        self.shown.replace(Some(d.nets.clone()));
    }
}

// --- Bluetooth ---------------------------------------------------------------

fn device_icon(kind: &str) -> Icon {
    match kind {
        k if k.starts_with("audio-head") => Icon::Headphones,
        k if k.starts_with("audio") => Icon::Speaker,
        "phone" => Icon::Phone,
        "computer" => Icon::Computer,
        "input-keyboard" => Icon::Keyboard,
        "input-mouse" | "input-tablet" => Icon::Mouse,
        _ => Icon::Bluetooth,
    }
}

impl BluetoothPanel {
    fn new(workers: &Rc<Workers>) -> Self {
        let root = panel(310);
        let notice = Notice::new();
        let (w, n) = (workers.clone(), notice.clone());
        let toggle = Toggle::new(move |on| w.act(Action::BtPower(on), n.outcome()));
        root.append(&header("Bluetooth", Some(toggle.widget.upcast_ref())));
        let list = vbox(1);
        root.append(&list);
        root.append(&notice.0);
        let actions = hbox(6);
        let scan = text_button("Rechercher");
        let (w, n) = (workers.clone(), notice.clone());
        scan.connect_clicked(move |b| {
            b.set_sensitive(false);
            n.show("Recherche d'appareils (10 s)…");
            // The list grows as devices answer, on the regular refresh.
            let (b, n) = (b.clone(), n.clone());
            w.act(Action::BtScan, move |_| {
                b.set_sensitive(true);
                n.show("");
            });
        });
        actions.append(&scan);
        if let Some(b) = launcher(workers, "blueman-manager", "Réglages avancés", &notice) {
            actions.append(&b);
        }
        root.append(&actions);
        Self { root, toggle, list, shown: RefCell::default(), notice, actions }
    }

    fn apply(&self, s: &Status, workers: &Rc<Workers>) {
        self.toggle.set(s.bt_on);
        self.actions.set_visible(s.bt_on);
        let Some(devices) = &s.bt_devices else { return };
        if self.shown.borrow().as_ref() == Some(devices) {
            return;
        }
        clear(&self.list);
        let mut section = "";
        for d in devices {
            let group = if d.connected || d.paired { "Mes appareils" } else { "À proximité" };
            if group != section {
                self.list.append(&label("section", group));
                section = group;
            }
            let line = hbox(10);
            line.append(&badge(device_icon(&d.kind), d.connected));
            let names = vbox(0);
            names.set_hexpand(true);
            names.append(&wide("", &d.name));
            let detail = match (d.connected, d.battery) {
                (true, Some(b)) => format!("Connecté  ·  batterie {b} %"),
                (true, None) => "Connecté".into(),
                _ => String::new(),
            };
            if !detail.is_empty() {
                names.append(&label("muted", &detail));
            }
            names.set_valign(Align::Center);
            line.append(&names);
            let row = button("row", &line);
            let (w, n, d) = (workers.clone(), self.notice.clone(), d.clone());
            row.connect_clicked(move |_| {
                let action = if d.connected {
                    n.show(&format!("Déconnexion de {}…", d.name));
                    Action::BtDisconnect(d.mac.clone())
                } else {
                    n.show(&format!("Connexion à {}…", d.name));
                    Action::BtConnect { mac: d.mac.clone(), paired: d.paired }
                };
                w.act(action, n.outcome());
            });
            self.list.append(&row);
        }
        if devices.is_empty() && s.bt_on {
            self.list.append(&label("muted", "Aucun appareil enregistré."));
        }
        self.shown.replace(Some(devices.clone()));
    }
}

// --- Sound ---------------------------------------------------------------------

impl SoundPanel {
    fn new(workers: &Rc<Workers>) -> Self {
        let root = panel(330);
        let notice = Notice::new();
        let volume_icon = IconView::new(Icon::Volume(2), 18);
        let volume = SliderRow::new(
            &mute_button(&volume_icon, Action::MuteToggle, workers),
            Slider::Volume,
            workers,
        );
        let mic_icon = IconView::new(Icon::Mic, 18);
        let mic =
            SliderRow::new(&mute_button(&mic_icon, Action::MicMuteToggle, workers), Slider::Mic, workers);
        let (outputs, inputs) = (vbox(1), vbox(1));
        root.append(&header("Son", None));
        root.append(&volume.row);
        root.append(&label("section", "Sortie"));
        root.append(&outputs);
        root.append(&header("Micro", None));
        root.append(&mic.row);
        root.append(&label("section", "Entrée"));
        root.append(&inputs);
        root.append(&notice.0);
        if let Some(b) = launcher(workers, "pwvucontrol", "Réglages avancés", &notice) {
            root.append(&b);
        }
        Self { root, volume, volume_icon, mic, mic_icon, outputs, inputs, shown: RefCell::default(), notice }
    }

    fn apply(&self, s: &Status, workers: &Rc<Workers>) {
        self.volume.set(s.audio.volume);
        self.volume_icon.set(volume_icon(&s.audio));
        self.mic.set(s.audio.mic);
        self.mic_icon.set(if s.audio.mic_muted { Icon::MicMuted } else { Icon::Mic });
        let Some(endpoints) = &s.endpoints else { return };
        if self.shown.borrow().as_ref() == Some(endpoints) {
            return;
        }
        for (list, items, icon) in
            [(&self.outputs, &endpoints.0, Icon::Speaker), (&self.inputs, &endpoints.1, Icon::Mic)]
        {
            clear(list);
            for e in items {
                let line = hbox(10);
                line.append(&badge(icon, e.default));
                line.append(&wide("", &e.name));
                if e.default {
                    line.append(&IconView::new(Icon::Check, 13).area);
                }
                let row = button("row", &line);
                let (w, n, id) = (workers.clone(), self.notice.clone(), e.id.clone());
                row.connect_clicked(move |_| w.act(Action::SetDefault(id.clone()), n.outcome()));
                list.append(&row);
            }
            if items.is_empty() {
                list.append(&label("muted", "Aucun périphérique."));
            }
        }
        self.shown.replace(Some(endpoints.clone()));
    }
}

// --- Screen ----------------------------------------------------------------------

impl ScreenPanel {
    fn new(workers: &Rc<Workers>) -> Self {
        let root = panel(310);
        root.append(&header("Écran", None));
        let brightness =
            SliderRow::new(&IconView::new(Icon::Brightness, 18).area, Slider::Brightness, workers);
        root.append(&brightness.row);
        let none = label("muted", "Pas de rétroéclairage réglable sur cette machine.");
        root.append(&none);
        let w = workers.clone();
        let night = Toggle::new(move |on| w.act(Action::Night(on), |_| {}));
        let night_row = hbox(10);
        night_row.add_css_class("card");
        night_row.append(&badge(Icon::Night, false));
        let words = vbox(0);
        words.set_hexpand(true);
        words.append(&label("", "Filtre de nuit"));
        words.append(&label("muted", "Couleurs chaudes après le coucher du soleil"));
        night_row.append(&words);
        night_row.append(&night.widget);
        night_row.set_visible(false);
        root.append(&night_row);
        Self { root, brightness, night_row, night, none }
    }

    fn apply(&self, s: &Status) {
        self.brightness.row.set_visible(s.brightness.is_some());
        self.none.set_visible(s.brightness.is_none());
        if let Some(v) = s.brightness {
            self.brightness.set(v);
        }
        if let Some(on) = s.night {
            self.night.set(on);
            self.night_row.set_visible(true);
        }
    }
}

// --- Battery ---------------------------------------------------------------------

impl BatteryPanel {
    fn new() -> Self {
        let root = panel(310);
        let icon = IconView::new(Icon::Battery { pct: 0, charging: false }, 46);
        let pct = label("huge", "");
        let remaining = label("muted", "");
        let words = vbox(2);
        words.set_valign(Align::Center);
        words.append(&label("title", "Batterie"));
        words.append(&remaining);
        let top = hbox(14);
        top.append(&icon.area);
        top.append(&pct);
        top.append(&words);
        root.append(&top);
        let facts = card(7);
        root.append(&facts);
        let modes_title = label("section", "Mode d'énergie");
        let modes = hbox(3);
        modes.add_css_class("segments");
        modes.set_homogeneous(true);
        modes_title.set_visible(false);
        modes.set_visible(false);
        root.append(&modes_title);
        root.append(&modes);
        let notice = Notice::new();
        root.append(&notice.0);
        Self { root, pct, icon, remaining, facts, modes_title, modes, shown: RefCell::default(), notice }
    }

    fn apply(&self, s: &Status, workers: &Rc<Workers>) {
        if let Some(b) = &s.battery {
            self.icon.set(Icon::Battery { pct: b.pct, charging: b.charging });
            self.pct.set_text(&format!("{} %", b.pct));
            self.remaining.set_text(&b.remaining);
            fill_facts(&self.facts, b.facts.iter().map(|(k, v)| (k.as_str(), v.as_str())));
        }
        let Some(profiles) = &s.profiles else { return };
        if self.shown.borrow().as_ref() == Some(profiles) {
            return;
        }
        clear(&self.modes);
        for name in &profiles.0 {
            let text = match name.as_str() {
                "power-saver" => "Économie",
                "balanced" => "Équilibré",
                _ => "Performance",
            };
            let b = button("seg", &Label::new(Some(text)));
            if *name == profiles.1 {
                b.add_css_class("on");
            }
            let (w, n, name) = (workers.clone(), self.notice.clone(), name.clone());
            b.connect_clicked(move |_| w.act(Action::Profile(name.clone()), n.outcome()));
            self.modes.append(&b);
        }
        self.modes_title.set_visible(!profiles.0.is_empty());
        self.modes.set_visible(!profiles.0.is_empty());
        self.shown.replace(Some(profiles.clone()));
    }
}
