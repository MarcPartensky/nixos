//! Slow data, polled every 5 min: weather (Open-Meteo), finances (the fin
//! database) and AI usage (the usage dashboard).
//!
//! Every fetch returns an error instead of a placeholder: the bar then keeps
//! the last known figures.

use crate::sys::{Day, Hour, Weather};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

type Error = Box<dyn std::error::Error + Send + Sync>;
/// "label, value" lines of a panel.
pub type Rows = Vec<(String, String)>;

fn fetch(url: &str) -> Result<Value, Error> {
    use ureq::tls::{RootCerts, TlsConfig};
    // Deprecated upstream for its lack of post-quantum key exchange only:
    // nothing here is worth recording today to decrypt in 2040.
    #[allow(deprecated)]
    let crypto = Arc::new(rustls::crypto::ring::default_provider());
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(10)))
        .user_agent("hermes-research")
        .tls_config(
            TlsConfig::builder()
                .root_certs(RootCerts::PlatformVerifier)
                .unversioned_rustls_crypto_provider(crypto)
                .build(),
        )
        .build()
        .into();
    let body = agent.get(url).call()?.body_mut().read_to_string()?;
    Ok(serde_json::from_str(&body)?)
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

fn cache(name: &str) -> PathBuf {
    let base = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".cache")))
        .unwrap_or_else(std::env::temp_dir);
    base.join("marcbar").join(name)
}

fn load(name: &str) -> Option<Value> {
    serde_json::from_str(&std::fs::read_to_string(cache(name)).ok()?).ok()
}

/// Best effort: a read-only cache only costs a request.
fn store(name: &str, value: &Value) {
    let path = cache(name);
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let _ = std::fs::write(path, value.to_string());
}

fn age(entry: &Value) -> u64 {
    now().saturating_sub(entry["ts"].as_f64().unwrap_or(0.0) as u64)
}

/// 1234567.891 -> "1 234 567,89" (narrow no-break spaces).
fn french(amount: f64, decimals: usize) -> String {
    let text = format!("{:.decimals$}", amount.abs());
    let (whole, fraction) = text.split_once('.').unwrap_or((&text, ""));
    let mut out = String::new();
    if amount < 0.0 && text.chars().any(|c| ('1'..='9').contains(&c)) {
        out.push('-');
    }
    for (i, digit) in whole.chars().enumerate() {
        if i > 0 && (whole.len() - i) % 3 == 0 {
            out.push('\u{202f}');
        }
        out.push(digit);
    }
    if !fraction.is_empty() {
        out.push(',');
        out.push_str(fraction);
    }
    out
}

fn row(label: &str, value: String) -> (String, String) {
    (label.to_string(), value)
}

// ---------------------------------------------------------------------------
// Weather
// ---------------------------------------------------------------------------

/// Position of the public IP, asked again every 6 h.
fn locate() -> Result<(f64, f64, String), Error> {
    const FRESH: u64 = 6 * 3600;
    let read = |v: &Value, lat: &str, lon: &str| {
        Some((v[lat].as_f64()?, v[lon].as_f64()?, v["city"].as_str().unwrap_or("").to_string()))
    };
    let cached = load("weather.json");
    let known = cached.as_ref().and_then(|c| read(c, "lat", "lon"));
    if let (Some(entry), Some(place)) = (&cached, &known) {
        if age(entry) < FRESH {
            return Ok(place.clone());
        }
    }
    let fresh = fetch("https://ipapi.co/json/").and_then(|v| {
        read(&v, "latitude", "longitude").ok_or_else(|| "ipapi: no position in the answer".into())
    });
    match (fresh, known) {
        (Ok((lat, lon, city)), _) => {
            store("weather.json", &json!({"lat": lat, "lon": lon, "city": city, "ts": now()}));
            Ok((lat, lon, city))
        }
        // ipapi answers 429 when asked too often: a stale city beats none.
        (Err(_), Some(place)) => Ok(place),
        (Err(e), None) => Err(e),
    }
}

pub fn weather() -> Result<Weather, Error> {
    let (lat, lon, city) = locate()?;
    let data = fetch(&format!(
        "https://api.open-meteo.com/v1/forecast?latitude={lat:.4}&longitude={lon:.4}\
         &current=temperature_2m,apparent_temperature,relative_humidity_2m,\
         is_day,weather_code,wind_speed_10m\
         &hourly=temperature_2m,precipitation_probability,weather_code,is_day\
         &daily=weather_code,temperature_2m_max,temperature_2m_min,\
         precipitation_probability_max,uv_index_max,sunrise,sunset\
         &timezone=auto&forecast_days=7"
    ))?;
    parse_weather(&data, city)
}

fn parse_weather(data: &Value, city: String) -> Result<Weather, Error> {
    // Open-Meteo sends null for a missing value.
    let n = |v: &Value| v.as_f64().unwrap_or(0.0).round() as i32;
    let clock = |v: &Value| v.as_str().and_then(|s| s.get(11..16)).unwrap_or("").to_string();
    let (cur, hourly, daily) = (&data["current"], &data["hourly"], &data["daily"]);
    let this_hour =
        cur["time"].as_str().and_then(|s| s.get(..13)).ok_or("open-meteo: no current weather")?;

    // Local ISO strings: the hour in progress compares as text.
    let hours = hourly["time"].as_array().into_iter().flatten().enumerate();
    let hours = hours
        .filter_map(|(i, t)| Some((i, t.as_str()?.get(..13)?)))
        .filter(|(_, t)| *t > this_hour)
        .take(8)
        .map(|(i, t)| Hour {
            hour: t[11..13].to_string(),
            code: n(&hourly["weather_code"][i]) as u8,
            day: n(&hourly["is_day"][i]) == 1,
            temp: n(&hourly["temperature_2m"][i]),
            rain: n(&hourly["precipitation_probability"][i]),
        })
        .collect();
    let days = daily["time"].as_array().into_iter().flatten().enumerate();
    let days = days
        .map(|(i, date)| Day {
            name: if i == 0 { "Auj.".into() } else { weekday(date.as_str().unwrap_or("")) },
            code: n(&daily["weather_code"][i]) as u8,
            min: n(&daily["temperature_2m_min"][i]),
            max: n(&daily["temperature_2m_max"][i]),
            rain: n(&daily["precipitation_probability_max"][i]),
        })
        .collect();
    Ok(Weather {
        code: n(&cur["weather_code"]) as u8,
        day: n(&cur["is_day"]) == 1,
        temp: n(&cur["temperature_2m"]),
        feels: n(&cur["apparent_temperature"]),
        min: n(&daily["temperature_2m_min"][0]),
        max: n(&daily["temperature_2m_max"][0]),
        rain: n(&daily["precipitation_probability_max"][0]),
        wind: n(&cur["wind_speed_10m"]),
        humidity: n(&cur["relative_humidity_2m"]),
        uv: n(&daily["uv_index_max"][0]),
        sunrise: clock(&daily["sunrise"][0]),
        sunset: clock(&daily["sunset"][0]),
        city: if city.is_empty() { "Ici".into() } else { city },
        hours,
        days,
    })
}

/// "2026-12-24" -> "Jeu."
fn weekday(iso: &str) -> String {
    let mut parts = iso.splitn(3, '-').map(|p| p.parse::<i32>().unwrap_or(0));
    let mut next = || parts.next().unwrap_or(0);
    let date = gtk4::glib::DateTime::from_utc(next(), next(), next(), 12, 0, 0.0);
    let names = ["Lun.", "Mar.", "Mer.", "Jeu.", "Ven.", "Sam.", "Dim."];
    date.map_or(String::new(), |d| names[d.day_of_week() as usize - 1].to_string())
}

// ---------------------------------------------------------------------------
// Finances
// ---------------------------------------------------------------------------

/// Same rules as fin.marcpartensky.com, read straight from its database:
/// - balance in EUR at the newest fx_rates month, as fin's query::accounts;
/// - spend over the last 30 UTC days, rent (Logement) and aside buckets
///   (Cash, Virements) excluded, pending excluded, as fin's query::overview
///   with include_rent=false.
const FIN_SQL: &str = "
select
  (select coalesce(sum(a.balance * coalesce(
      (select f.rate from fx_rates f where f.currency = a.currency
        and f.month = (select max(month) from fx_rates)), 1)), 0)
     from accounts a where a.balance is not null)::float8,
  (select coalesce(sum(-t.amount_eur), 0) from transactions t
     where t.ts >= ((now() at time zone 'UTC')::date - interval '29 days')
       and t.ts < ((now() at time zone 'UTC')::date + interval '1 day')
       and t.amount_eur < 0 and not t.pending
       and t.category not in ('Logement', 'Cash', 'Virements'))::float8";

pub fn finances() -> Result<Rows, Error> {
    // The database lives on this laptop, trust auth on the loopback.
    let mut db = postgres::Config::new()
        .host("127.0.0.1")
        .port(5433)
        .user("fin")
        .dbname("fin")
        .connect_timeout(Duration::from_secs(5))
        .options("-c statement_timeout=10000")
        .connect(postgres::NoTls)?;
    let figures = db.query_one(FIN_SQL, &[])?;
    let (balance, spent): (f64, f64) = (figures.try_get(0)?, figures.try_get(1)?);
    Ok(vec![
        row("Solde total", format!("{} €", french(balance, 0))),
        row("Dépenses sur 30 jours", format!("{} €", french(spent, 0))),
        row("Moyenne par jour", format!("{} €", french(spent / 30.0, 0))),
    ])
}

// ---------------------------------------------------------------------------
// AI usage
// ---------------------------------------------------------------------------

/// The dashboard caches its payload for 2 min. When it is down, the last
/// good answer is served for a day.
pub fn usage() -> Result<Rows, Error> {
    match fetch("https://usage.marcpartensky.com/api/data").and_then(|p| parse_usage(&p)) {
        Ok(rows) => {
            store("usage.json", &json!({"ts": now(), "rows": rows}));
            Ok(rows)
        }
        Err(e) => load("usage.json")
            .filter(|entry| age(entry) < 24 * 3600)
            .and_then(|entry| serde_json::from_value(entry["rows"].clone()).ok())
            .ok_or(e),
    }
}

/// Billing rule of the dashboard: only "cash" providers cost money per token.
/// Subscription usage is shown apart, as its API equivalent, never added up.
/// Amounts stay in USD, the currency the providers bill in.
fn parse_usage(payload: &Value) -> Result<Rows, Error> {
    let data = payload.get("data").ok_or("usage: no data in the answer")?;
    let today: f64 = data["windows"]["1"]["models"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|m| data["provider_meta"][m["provider"].as_str().unwrap_or("")]["kind"] == "cash")
        .filter_map(|m| m["cost"].as_f64())
        .sum();
    let total = |name: &str| data["totals"][name].as_f64().unwrap_or(0.0);
    let mut rows = vec![
        row("API aujourd'hui", format!("{} $", french(today, 2))),
        row("API sur 30 jours", format!("{} $", french(total("cash_30"), 0))),
    ];
    if total("subscription_30") > 0.0 {
        let value = format!("{} $", french(total("subscription_30"), 0));
        rows.push(row("Abonnements, équivalent API 30 j", value));
    }
    Ok(rows)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn french_numbers() {
        assert_eq!(french(1234567.891, 2), "1\u{202f}234\u{202f}567,89");
        assert_eq!(french(999.6, 0), "1\u{202f}000");
        assert_eq!(french(-42.0, 0), "-42");
        assert_eq!(french(-0.2, 0), "0");
    }

    #[test]
    fn weekdays() {
        assert_eq!(weekday("2026-12-24"), "Jeu.");
        assert_eq!(weekday("nonsense"), "");
    }

    #[test]
    fn weather_answer() {
        let data = json!({
            "current": {"time": "2026-12-23T22:45", "temperature_2m": 2.6, "apparent_temperature": -1.7,
                "relative_humidity_2m": 63, "is_day": 0, "weather_code": 2, "wind_speed_10m": 14.2},
            "hourly": {
                "time": ["2026-12-23T22:00", "2026-12-23T23:00", "2026-12-24T00:00"],
                "temperature_2m": [2.0, 1.5, -0.6], "precipitation_probability": [0, null, 40],
                "weather_code": [2, 61, 71], "is_day": [0, 0, 0]},
            "daily": {
                "time": ["2026-12-23", "2026-12-24"], "weather_code": [2, 73],
                "temperature_2m_max": [6.1, 3.0], "temperature_2m_min": [-1.2, -4.4],
                "precipitation_probability_max": [25, 85], "uv_index_max": [1.7, 1.2],
                "sunrise": ["2026-12-23T07:18", "2026-12-24T07:18"],
                "sunset": ["2026-12-23T16:32", "2026-12-24T16:33"]}
        });
        let w = parse_weather(&data, "New York".into()).unwrap();
        assert_eq!((w.temp, w.feels, w.min, w.max, w.rain, w.day), (3, -2, -1, 6, 25, false));
        assert_eq!((w.sunrise.as_str(), w.sunset.as_str()), ("07:18", "16:32"));
        // The hour in progress is left out, midnight is crossed.
        let hours: Vec<_> = w.hours.iter().map(|h| (h.hour.as_str(), h.temp, h.rain)).collect();
        assert_eq!(hours, [("23", 2, 0), ("00", -1, 40)]);
        let days: Vec<_> = w.days.iter().map(|d| (d.name.as_str(), d.min, d.max)).collect();
        assert_eq!(days, [("Auj.", -1, 6), ("Jeu.", -4, 3)]);
        assert!(parse_weather(&json!({"error": true}), String::new()).is_err());
    }

    #[test]
    fn usage_counts_cash_only() {
        let payload = json!({"data": {
            "provider_meta": {"openai": {"kind": "cash"}, "claude": {"kind": "subscription"}},
            "windows": {"1": {"models": [
                {"provider": "openai", "cost": 1.25}, {"provider": "openai", "cost": null},
                {"provider": "claude", "cost": 90.0}, {"provider": "unknown", "cost": 5.0}]}},
            "totals": {"cash_30": 42.4, "subscription_30": 1810.0}
        }});
        assert_eq!(parse_usage(&payload).unwrap(), [
            row("API aujourd'hui", "1,25 $".into()),
            row("API sur 30 jours", "42 $".into()),
            row("Abonnements, équivalent API 30 j", "1\u{202f}810 $".into()),
        ]);
        assert!(parse_usage(&json!({"detail": "boom"})).is_err());
    }
}
