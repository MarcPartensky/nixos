//! Line icons drawn with cairo on a 24x24 grid (1.8 stroke, round caps).
//!
//! Drawn rather than loaded: no dependency on an icon theme or a Nerd Font,
//! crisp at any scale, and the glyph can carry live state (Wi-Fi bars,
//! battery fill, volume waves). The color is the widget's CSS `color`.

use gtk4::cairo::{Context, LineCap, LineJoin};
use gtk4::gdk::RGBA;
use gtk4::prelude::*;
use gtk4::DrawingArea;
use std::cell::Cell;
use std::f64::consts::PI;
use std::rc::Rc;

#[derive(Clone, Copy, PartialEq, Debug)]
#[allow(dead_code)]
pub enum Icon {
    /// Lit bars, 0..=3.
    Wifi(u8),
    WifiOff,
    Ethernet,
    Bluetooth,
    BluetoothOff,
    /// Waves, 0..=2.
    Volume(u8),
    VolumeMuted,
    Mic,
    MicMuted,
    Brightness,
    Night,
    Battery { pct: u8, charging: bool },
    Wallet,
    Spark,
    Lock,
    Check,
    ChevronLeft,
    ChevronRight,
    Headphones,
    Phone,
    Keyboard,
    Mouse,
    Computer,
    Speaker,
    /// WMO weather code, daytime.
    Weather(u8, bool),
}

#[derive(Clone)]
pub struct IconView {
    pub area: DrawingArea,
    icon: Rc<Cell<Icon>>,
}

impl IconView {
    pub fn new(icon: Icon, size: i32) -> Self {
        let area = DrawingArea::new();
        area.set_content_width(size);
        area.set_content_height(size);
        area.set_valign(gtk4::Align::Center);
        area.set_halign(gtk4::Align::Center);
        let cell = Rc::new(Cell::new(icon));
        let shown = cell.clone();
        area.set_draw_func(move |w, cr, width, height| {
            let side = width.min(height) as f64;
            cr.translate((width as f64 - side) / 2.0, (height as f64 - side) / 2.0);
            cr.scale(side / 24.0, side / 24.0);
            draw(cr, shown.get(), w.color());
        });
        Self { area, icon: cell }
    }

    pub fn set(&self, icon: Icon) {
        if self.icon.replace(icon) != icon {
            self.area.queue_draw();
        }
    }
}

struct Pen<'a> {
    cr: &'a Context,
    color: RGBA,
}

impl Pen<'_> {
    fn alpha(&self, a: f64) {
        let c = &self.color;
        self.cr.set_source_rgba(
            c.red() as f64,
            c.green() as f64,
            c.blue() as f64,
            c.alpha() as f64 * a,
        );
    }
    fn stroke(&self) {
        let _ = self.cr.stroke();
    }
    fn fill(&self) {
        let _ = self.cr.fill();
    }
    fn line(&self, pts: &[(f64, f64)]) {
        self.path(pts);
        self.stroke();
    }
    fn path(&self, pts: &[(f64, f64)]) {
        self.cr.new_sub_path();
        for (i, (x, y)) in pts.iter().enumerate() {
            if i == 0 {
                self.cr.move_to(*x, *y);
            } else {
                self.cr.line_to(*x, *y);
            }
        }
    }
    fn arc(&self, x: f64, y: f64, r: f64, from_deg: f64, to_deg: f64) {
        self.cr.new_sub_path();
        self.cr.arc(x, y, r, from_deg * PI / 180.0, to_deg * PI / 180.0);
    }
    fn dot(&self, x: f64, y: f64, r: f64) {
        self.arc(x, y, r, 0.0, 360.0);
        self.fill();
    }
    fn rect(&self, x: f64, y: f64, w: f64, h: f64, r: f64) {
        let cr = self.cr;
        cr.new_sub_path();
        cr.arc(x + w - r, y + r, r, -PI / 2.0, 0.0);
        cr.arc(x + w - r, y + h - r, r, 0.0, PI / 2.0);
        cr.arc(x + r, y + h - r, r, PI / 2.0, PI);
        cr.arc(x + r, y + r, r, PI, 1.5 * PI);
        cr.close_path();
    }
    fn cloud(&self) {
        let cr = self.cr;
        cr.new_sub_path();
        cr.arc_negative(17.5, 14.5, 4.5, PI / 2.0, -PI / 2.0);
        cr.line_to(15.71, 10.0);
        cr.arc_negative(9.0, 12.0, 7.0, -0.29, -1.5 * PI);
        cr.close_path();
        self.stroke();
    }
    fn sun(&self, x: f64, y: f64, r: f64, inner: f64, outer: f64) {
        self.arc(x, y, r, 0.0, 360.0);
        self.stroke();
        for i in 0..8 {
            let a = i as f64 * PI / 4.0;
            self.line(&[
                (x + inner * a.cos(), y + inner * a.sin()),
                (x + outer * a.cos(), y + outer * a.sin()),
            ]);
        }
    }
    fn moon(&self) {
        let cr = self.cr;
        cr.new_sub_path();
        cr.arc(12.0, 12.0, 8.6, 0.0, 1.5 * PI);
        cr.arc_negative(16.3, 7.7, 6.08, 1.25 * PI, 0.25 * PI);
        cr.close_path();
        self.stroke();
    }
    fn slash(&self) {
        self.line(&[(4.0, 4.0), (20.0, 20.0)]);
    }
    fn speaker(&self) {
        self.path(&[(11.0, 5.0), (6.5, 9.0), (3.0, 9.0), (3.0, 15.0), (6.5, 15.0), (11.0, 19.0)]);
        self.cr.close_path();
        self.stroke();
    }
    fn bluetooth(&self) {
        self.line(&[(7.0, 7.5), (16.5, 16.5), (12.0, 21.0), (12.0, 3.0), (16.5, 7.5), (7.0, 16.5)]);
    }
    fn mic(&self) {
        self.rect(9.0, 2.5, 6.0, 11.5, 3.0);
        self.stroke();
        self.arc(12.0, 11.0, 7.0, 0.0, 180.0);
        self.stroke();
        self.line(&[(12.0, 18.0), (12.0, 21.5)]);
    }
}

fn draw(cr: &Context, icon: Icon, color: RGBA) {
    let p = Pen { cr, color };
    cr.set_line_width(1.8);
    cr.set_line_cap(LineCap::Round);
    cr.set_line_join(LineJoin::Round);
    p.alpha(1.0);
    match icon {
        Icon::Wifi(bars) => {
            for (i, r) in [5.0, 9.5, 14.0].iter().enumerate() {
                p.alpha(if (i as u8) < bars { 1.0 } else { 0.28 });
                p.arc(12.0, 19.0, *r, -133.0, -47.0);
                p.stroke();
            }
            p.alpha(1.0);
            p.dot(12.0, 19.0, 1.5);
        }
        Icon::WifiOff => {
            p.alpha(0.45);
            for r in [5.0, 9.5, 14.0] {
                p.arc(12.0, 19.0, r, -133.0, -47.0);
                p.stroke();
            }
            p.dot(12.0, 19.0, 1.5);
            p.alpha(1.0);
            p.slash();
        }
        Icon::Ethernet => {
            p.rect(9.0, 3.0, 6.0, 5.0, 1.2);
            p.stroke();
            p.rect(3.0, 16.0, 6.0, 5.0, 1.2);
            p.stroke();
            p.rect(15.0, 16.0, 6.0, 5.0, 1.2);
            p.stroke();
            p.line(&[(12.0, 8.0), (12.0, 12.0)]);
            p.line(&[(6.0, 16.0), (6.0, 12.0), (18.0, 12.0), (18.0, 16.0)]);
        }
        Icon::Bluetooth => p.bluetooth(),
        Icon::BluetoothOff => {
            p.alpha(0.45);
            p.bluetooth();
            p.alpha(1.0);
            p.slash();
        }
        Icon::Volume(waves) => {
            p.speaker();
            for (i, r) in [5.0, 9.0].iter().enumerate() {
                p.alpha(if (i as u8) < waves { 1.0 } else { 0.28 });
                p.arc(11.5, 12.0, *r, -42.0, 42.0);
                p.stroke();
            }
        }
        Icon::VolumeMuted => {
            p.speaker();
            p.line(&[(15.5, 9.5), (20.5, 14.5)]);
            p.line(&[(20.5, 9.5), (15.5, 14.5)]);
        }
        Icon::Mic => p.mic(),
        Icon::MicMuted => {
            p.alpha(0.45);
            p.mic();
            p.alpha(1.0);
            p.slash();
        }
        Icon::Brightness => p.sun(12.0, 12.0, 4.0, 7.5, 9.8),
        Icon::Night => p.moon(),
        Icon::Battery { pct, charging } => {
            cr.set_line_width(1.5);
            p.alpha(0.55);
            p.rect(1.2, 6.8, 19.0, 10.6, 3.2);
            p.stroke();
            p.line(&[(22.6, 10.6), (22.6, 13.6)]);
            p.alpha(1.0);
            let w = 15.4 * (pct.min(100) as f64) / 100.0;
            let w = w.max(1.6);
            p.rect(3.0, 8.6, w, 7.0, 1.6_f64.min(w / 2.0));
            p.fill();
            if charging {
                // Bolt cut out of the fill, then drawn on top.
                let bolt = [(12.4, 4.6), (7.2, 12.9), (10.6, 12.9), (9.2, 19.4), (14.6, 11.1), (11.2, 11.1)];
                p.path(&bolt);
                cr.close_path();
                cr.set_operator(gtk4::cairo::Operator::Clear);
                cr.set_line_width(2.6);
                let _ = cr.stroke_preserve();
                p.fill();
                cr.set_operator(gtk4::cairo::Operator::Over);
                p.path(&bolt);
                cr.close_path();
                p.fill();
            }
        }
        Icon::Wallet => {
            p.path(&[(17.5, 7.0), (17.5, 4.0), (5.0, 4.0)]);
            cr.arc_negative(5.0, 5.8, 1.8, -PI / 2.0, -1.5 * PI);
            p.stroke();
            p.line(&[(3.2, 5.8), (3.2, 18.0)]);
            cr.new_sub_path();
            cr.arc_negative(5.2, 18.0, 2.0, PI, PI / 2.0);
            cr.line_to(19.0, 20.0);
            cr.line_to(19.0, 7.6);
            cr.line_to(5.0, 7.6);
            p.stroke();
            p.rect(14.8, 11.4, 6.4, 4.8, 1.4);
            p.stroke();
        }
        Icon::Spark => {
            // Four-pointed star plus a small one.
            let star = |x: f64, y: f64, r: f64| {
                let k = r * 0.16;
                cr.new_sub_path();
                cr.move_to(x, y - r);
                cr.curve_to(x + k, y - k * 1.6, x + k * 1.6, y - k, x + r, y);
                cr.curve_to(x + k * 1.6, y + k, x + k, y + k * 1.6, x, y + r);
                cr.curve_to(x - k, y + k * 1.6, x - k * 1.6, y + k, x - r, y);
                cr.curve_to(x - k * 1.6, y - k, x - k, y - k * 1.6, x, y - r);
                cr.close_path();
            };
            star(10.5, 13.0, 8.5);
            p.stroke();
            star(19.0, 5.0, 3.4);
            p.fill();
        }
        Icon::Lock => {
            p.rect(5.0, 11.0, 14.0, 9.5, 2.4);
            p.stroke();
            cr.new_sub_path();
            cr.move_to(8.0, 11.0);
            cr.line_to(8.0, 7.5);
            cr.arc(12.0, 7.5, 4.0, PI, 0.0);
            cr.line_to(16.0, 11.0);
            p.stroke();
        }
        Icon::Check => {
            cr.set_line_width(2.4);
            p.line(&[(4.5, 12.5), (9.5, 17.5), (19.5, 6.5)]);
        }
        Icon::ChevronLeft => {
            cr.set_line_width(2.4);
            p.line(&[(14.5, 6.0), (8.5, 12.0), (14.5, 18.0)]);
        }
        Icon::ChevronRight => {
            cr.set_line_width(2.4);
            p.line(&[(9.5, 6.0), (15.5, 12.0), (9.5, 18.0)]);
        }
        Icon::Headphones => {
            p.arc(12.0, 13.0, 9.0, 180.0, 360.0);
            p.stroke();
            p.rect(3.0, 13.0, 4.0, 7.0, 1.6);
            p.stroke();
            p.rect(17.0, 13.0, 4.0, 7.0, 1.6);
            p.stroke();
        }
        Icon::Phone => {
            p.rect(6.5, 2.5, 11.0, 19.0, 2.4);
            p.stroke();
            p.line(&[(11.0, 18.2), (13.0, 18.2)]);
        }
        Icon::Keyboard => {
            p.rect(2.0, 6.0, 20.0, 12.0, 2.4);
            p.stroke();
            for x in [6.5, 10.2, 13.8, 17.5] {
                p.dot(x, 10.0, 1.0);
            }
            p.line(&[(8.0, 14.3), (16.0, 14.3)]);
        }
        Icon::Mouse => {
            p.rect(6.0, 2.5, 12.0, 19.0, 6.0);
            p.stroke();
            p.line(&[(12.0, 6.5), (12.0, 10.0)]);
        }
        Icon::Computer => {
            p.rect(4.0, 4.5, 16.0, 11.0, 2.0);
            p.stroke();
            p.line(&[(2.0, 19.5), (22.0, 19.5)]);
        }
        Icon::Speaker => {
            p.rect(5.0, 2.5, 14.0, 19.0, 2.4);
            p.stroke();
            p.arc(12.0, 14.5, 3.6, 0.0, 360.0);
            p.stroke();
            p.dot(12.0, 6.8, 1.2);
        }
        Icon::Weather(code, day) => weather(&p, code, day),
    }
}

/// Cloud moved up to leave room for what falls out of it.
fn raised_cloud(p: &Pen) {
    let _ = p.cr.save();
    p.cr.translate(0.8, -2.8);
    p.cr.scale(0.93, 0.93);
    p.cloud();
    let _ = p.cr.restore();
}

fn weather(p: &Pen, code: u8, day: bool) {
    let cr = p.cr;
    match code {
        0 if day => p.sun(12.0, 12.0, 4.0, 7.5, 9.8),
        0 => p.moon(),
        1 | 2 => {
            // Sun or moon peeking out behind the cloud.
            let _ = cr.save();
            cr.rectangle(-2.0, -2.0, 28.0, 28.0);
            // Hole in the shape of the cloud (even-odd) so nothing shows through.
            cr.arc_negative(17.9, 16.2, 5.4, PI / 2.0, -PI / 2.0);
            cr.arc_negative(10.3, 14.9, 7.1, -0.35, -1.5 * PI);
            cr.close_path();
            cr.set_fill_rule(gtk4::cairo::FillRule::EvenOdd);
            cr.clip();
            if day {
                p.sun(15.6, 8.0, 3.8, 6.2, 7.6);
            } else {
                cr.translate(8.6, -0.6);
                cr.scale(0.62, 0.62);
                cr.set_line_width(2.6);
                p.moon();
            }
            let _ = cr.restore();
            let _ = cr.save();
            cr.translate(3.0, 5.2);
            cr.scale(0.80, 0.80);
            cr.set_line_width(2.2);
            p.cloud();
            let _ = cr.restore();
        }
        45 | 48 => {
            raised_cloud(p);
            p.line(&[(5.0, 18.6), (19.0, 18.6)]);
            p.line(&[(8.0, 22.0), (16.0, 22.0)]);
        }
        51..=57 => {
            raised_cloud(p);
            for x in [8.5, 12.5, 16.5] {
                p.line(&[(x, 18.6), (x, 19.8)]);
            }
        }
        61..=67 | 80..=82 => {
            raised_cloud(p);
            for x in [9.0, 13.0, 17.0] {
                p.line(&[(x, 18.2), (x - 1.6, 22.2)]);
            }
        }
        71..=77 | 85 | 86 => {
            raised_cloud(p);
            for (x, y) in [(8.0, 18.8), (12.5, 18.8), (17.0, 18.8), (10.2, 22.2), (14.8, 22.2)] {
                p.dot(x, y, 1.15);
            }
        }
        95..=99 => {
            raised_cloud(p);
            p.line(&[(13.6, 12.6), (10.6, 17.4), (14.2, 17.4), (11.4, 22.2)]);
        }
        _ => p.cloud(),
    }
}
