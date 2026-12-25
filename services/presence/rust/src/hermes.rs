//! Incremental reader of Hermes' `state.db`.
//!
//! The database only grows and `messages.id` is AUTOINCREMENT, so a cursor on
//! that id is all it takes to see every new message exactly once. The previous
//! version replayed a join over the whole history on every tick, on a fresh
//! connection (cold page cache): most of the service's CPU went into `pread`.
//!
//! Three levels, from cheapest to dearest:
//!  1. nothing written since the last read (`stat` on the database and its
//!     WAL): no connection at all, the counters are recomputed from memory;
//!  2. something written: only the rows past the cursor are read;
//!  3. first start ever (no cursor file): one full scan, never repeated.
//!
//! The connection is opened for the read and closed right after: a long-lived
//! reader would keep Hermes from repairing or converting its own database.

use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::os::unix::fs::MetadataExt;
use std::time::Duration;

use crate::conf::Conf;
use crate::util::{now, read, write_atomic};

/// Channels the forecast learns from.
const MODEL_SOURCES: [&str; 10] = [
    "desktop", "matrix", "local", "cli", "tui", "api_server", "discord", "telegram", "signal",
    "whatsapp",
];
/// The activity counters look one hour back.
const WINDOW_S: f64 = 3600.0;
/// Safety net: read even when the files look untouched.
const FORCE_EVERY_S: i64 = 60;

/// (inode, size, mtime s, mtime ns) of the database and of its WAL.
type Stamp = [Option<(u64, u64, i64, i64)>; 2];

#[derive(Clone)]
struct Session {
    source: String,
    archived: bool,
    child: bool,
}

pub struct Feed {
    db: String,
    file: String,
    /// Highest `messages.id` already read.
    cursor: i64,
    /// User messages of the last hour: (timestamp, session id).
    recent: Vec<(f64, String)>,
    /// Sessions referenced by `recent`.
    sessions: HashMap<String, Session>,
    /// Minutes with at least one interactive user message.
    minutes: BTreeSet<i64>,
    /// Minutes the model has not consumed yet.
    fresh: Vec<i64>,
    stamp: Option<Stamp>,
    read_at: i64,
    error: Option<String>,
    dirty: bool,
}

fn stamp(db: &str) -> Stamp {
    let one = |p: &str| {
        std::fs::metadata(p)
            .ok()
            .map(|m| (m.ino(), m.size(), m.mtime(), m.mtime_nsec()))
    };
    [one(db), one(&format!("{db}-wal"))]
}

impl Feed {
    pub fn new(hermes_home: &str, state_dir: &str) -> Self {
        let mut f = Feed {
            db: format!("{hermes_home}/.hermes/state.db"),
            file: format!("{state_dir}/hermes_cursor.json"),
            cursor: 0,
            recent: Vec::new(),
            sessions: HashMap::new(),
            minutes: BTreeSet::new(),
            fresh: Vec::new(),
            stamp: None,
            read_at: 0,
            error: None,
            dirty: false,
        };
        f.restore();
        f
    }

    /// Cursor and minutes saved by the previous run. A missing or broken file
    /// only costs one full scan.
    fn restore(&mut self) {
        let Some(raw) = read(&self.file) else { return };
        let Ok(v) = serde_json::from_str::<Value>(&raw) else { return };
        let (Some(cursor), Some(minutes)) = (v["cursor"].as_i64(), v["minutes"].as_array()) else {
            return;
        };
        self.cursor = cursor;
        self.minutes = minutes.iter().filter_map(|m| m.as_i64()).collect();
        self.fresh = self.minutes.iter().copied().collect();
        self.recent = v["recent"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|e| Some((e.get(0)?.as_f64()?, e.get(1)?.as_str()?.to_string())))
                    .collect()
            })
            .unwrap_or_default();
    }

    /// Saves the cursor, only when it moved.
    pub fn save(&mut self) {
        if !self.dirty {
            return;
        }
        self.dirty = false;
        let body = json!({
            "cursor": self.cursor,
            "recent": self.recent,
            "minutes": self.minutes,
        });
        write_atomic(&self.file, &body.to_string());
    }

    /// Minutes learned since the last call.
    pub fn take_fresh(&mut self) -> Vec<i64> {
        std::mem::take(&mut self.fresh)
    }

    /// Reads what was written since the last call, if anything was.
    pub fn poll(&mut self) {
        let t = now();
        // Taken BEFORE the read: a write landing during the read changes the
        // stamp again and is picked up by the next call.
        let st = stamp(&self.db);
        let idle = self.stamp == Some(st) && self.error.is_none();
        if idle && (0..FORCE_EVERY_S).contains(&(t - self.read_at)) {
            return;
        }
        match self.read_new(t as f64) {
            Ok(()) => {
                self.error = None;
                self.stamp = Some(st);
                self.read_at = t;
            }
            Err(e) => {
                let e = format!("{}: {e}", self.db);
                if self.error.as_deref() != Some(e.as_str()) {
                    eprintln!("[presence] state.db unreadable: {e}");
                }
                self.error = Some(e);
            }
        }
    }

    fn read_new(&mut self, t: f64) -> rusqlite::Result<()> {
        let mut con = Connection::open_with_flags(
            &self.db,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        con.busy_timeout(Duration::from_secs(5))?;
        // One transaction: the upper bound and the rows see the same snapshot.
        let tx = con.transaction()?;
        let top: i64 = tx.query_row("select coalesce(max(id), 0) from messages", [], |r| r.get(0))?;
        // The database was recreated: start over.
        let from = if top < self.cursor { 0 } else { self.cursor };

        let mut rows: Vec<(String, f64)> = Vec::new();
        if top > from {
            let mut st = tx.prepare(
                "select session_id, timestamp from messages \
                 where id > ?1 and id <= ?2 and role = 'user'",
            )?;
            let mut it = st.query(params![from, top])?;
            while let Some(r) = it.next()? {
                rows.push((r.get(0)?, r.get(1)?));
            }
        }

        // Sessions of the last hour are read again every time (a session can be
        // archived after its message), the others once per batch.
        let mut sessions: HashMap<String, Session> = HashMap::new();
        {
            let mut st = tx.prepare(
                "select source, coalesce(archived, 1) <> 0, parent_session_id is not null \
                 from sessions where id = ?1",
            )?;
            let live = self.recent.iter().filter(|(ts, _)| *ts > t - WINDOW_S).map(|(_, s)| s);
            for sid in rows.iter().map(|(s, _)| s).chain(live) {
                if sessions.contains_key(sid) {
                    continue;
                }
                let found = st
                    .query_row([sid], |r| {
                        Ok(Session { source: r.get(0)?, archived: r.get(1)?, child: r.get(2)? })
                    })
                    .optional()?;
                if let Some(s) = found {
                    sessions.insert(sid.clone(), s);
                }
            }
        }
        drop(tx);

        // Everything was read: only now does the state move, so an error above
        // leaves the cursor where it was and the next call retries.
        if from == 0 {
            self.recent.clear();
        }
        for (sid, ts) in rows {
            let Some(s) = sessions.get(&sid) else { continue };
            if MODEL_SOURCES.contains(&s.source.as_str()) {
                let m = ts as i64 / 60;
                if self.minutes.insert(m) {
                    self.fresh.push(m);
                }
            }
            if ts > t - WINDOW_S {
                self.recent.push((ts, sid));
            }
        }
        self.recent.retain(|(ts, _)| *ts > t - WINDOW_S);
        sessions.retain(|sid, _| self.recent.iter().any(|(_, s)| s == sid));
        self.sessions = sessions;
        if self.cursor != top {
            self.cursor = top;
            self.dirty = true;
        }
        Ok(())
    }

    /// Hermes activity: USER messages only, cron/oneshot/subagent excluded.
    ///
    /// Two safeguards, not one: the allow-list of INTERACTIVE channels (from
    /// presence.json), and the explicit exclusion of automation sources and of
    /// child sessions, so that a cron writing a user message never makes marc
    /// present.
    pub fn activity(&self, conf: &Conf, t: f64) -> Value {
        // source -> (messages, messages of the last 15 min, last timestamp)
        let mut by: HashMap<&str, (i64, i64, f64)> = HashMap::new();
        for (ts, sid) in self.recent.iter().filter(|(ts, _)| *ts > t - WINDOW_S) {
            let Some(s) = self.sessions.get(sid) else { continue };
            let src = s.source.as_str();
            let known = conf.channels.iter().any(|(c, _)| c == src);
            if s.archived || s.child || !known || conf.is_automation(src) {
                continue;
            }
            let e = by.entry(src).or_insert((0, 0, f64::MIN));
            e.0 += 1;
            e.1 += (*ts > t - 900.0) as i64;
            e.2 = e.2.max(*ts);
        }
        let mut rows: Vec<(&str, (i64, i64, f64))> = by.into_iter().collect();
        rows.sort_by(|a, b| b.1 .2.total_cmp(&a.1 .2));
        let n15: i64 = rows.iter().map(|r| r.1 .1).sum();
        let n60: i64 = rows.iter().map(|r| r.1 .0).sum();
        let last_at = rows.first().map(|r| r.1 .2);
        let channels: Vec<Value> = rows
            .iter()
            .map(|(src, (n, _, at))| json!({"source": src, "at": at, "n": n}))
            .collect();
        json!({
            "ok": self.error.is_none(),
            "error": self.error,
            "sessions_15m": if n15 > 0 { 1 } else { 0 },
            "messages_15m": n15,
            "messages_60m": n60,
            "channels": channels,
            "last_message_at": last_at,
            "last_user_at": last_at,
            "last_user_source": rows.first().map(|r| r.0),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The query the service used to replay on every tick: the reference.
    fn reference(db: &str, conf: &Conf, t: f64) -> Vec<(String, i64, i64, f64)> {
        let con = Connection::open(db).unwrap();
        let q = format!(
            "select s.source, count(*), sum(case when m.timestamp > {t}-900 then 1 else 0 end), \
             max(m.timestamp) from messages m join sessions s on s.id=m.session_id \
             where s.archived=0 and m.role='user' and s.source in ({}) \
             and s.source not in ({}) and s.parent_session_id is null \
             and m.timestamp > {t}-3600 group by s.source order by 4 desc",
            conf.interactive_sources_sql(),
            conf.automation_sources_sql()
        );
        let mut st = con.prepare(&q).unwrap();
        let rows = st
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
            .unwrap();
        rows.map(|r| r.unwrap()).collect()
    }

    fn check(f: &Feed, conf: &Conf, t: f64) {
        let want = reference(&f.db, conf, t);
        let got = f.activity(conf, t);
        let ch: Vec<(String, i64, f64)> = got["channels"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| {
                (
                    c["source"].as_str().unwrap().to_string(),
                    c["n"].as_i64().unwrap(),
                    c["at"].as_f64().unwrap(),
                )
            })
            .collect();
        let exp: Vec<(String, i64, f64)> =
            want.iter().map(|r| (r.0.clone(), r.1, r.3)).collect();
        assert_eq!(ch, exp);
        assert_eq!(got["messages_15m"].as_i64().unwrap(), want.iter().map(|r| r.2).sum::<i64>());
        assert_eq!(got["messages_60m"].as_i64().unwrap(), want.iter().map(|r| r.1).sum::<i64>());
        assert_eq!(got["last_user_at"].as_f64(), want.first().map(|r| r.3));
        assert_eq!(got["last_user_source"].as_str(), want.first().map(|r| r.0.as_str()));
    }

    fn setup(name: &str) -> (String, Connection) {
        let home = format!("{}/presence-{name}-{}", std::env::temp_dir().display(), std::process::id());
        let _ = std::fs::remove_dir_all(&home);
        std::fs::create_dir_all(format!("{home}/.hermes")).unwrap();
        let con = Connection::open(format!("{home}/.hermes/state.db")).unwrap();
        con.execute_batch(
            "pragma journal_mode=wal;
             create table sessions (id text primary key, source text not null, system_prompt text,
                 parent_session_id text, archived integer not null default 0);
             create table messages (id integer primary key autoincrement, session_id text not null,
                 role text not null, content text, timestamp real not null);
             insert into sessions(id, source, parent_session_id, archived) values
                 ('d','desktop',null,0), ('m','matrix',null,0), ('c','cron',null,0),
                 ('k','desktop','d',0), ('a','cli',null,1), ('x','unknown',null,0);",
        )
        .unwrap();
        (home, con)
    }

    fn say(con: &Connection, sid: &str, role: &str, ts: f64) {
        con.execute(
            "insert into messages(session_id, role, content, timestamp) values (?1, ?2, 'x', ?3)",
            params![sid, role, ts],
        )
        .unwrap();
    }

    #[test]
    fn same_answer_as_the_full_query() {
        let (home, con) = setup("same");
        let conf = crate::conf::load(&home);
        let t = now() as f64;
        for (i, sid) in ["d", "m", "c", "k", "a", "x"].iter().cycle().take(60).enumerate() {
            say(&con, sid, if i % 4 == 0 { "assistant" } else { "user" }, t - 90.0 * i as f64);
        }
        let mut f = Feed::new(&home, &home);
        f.poll();
        check(&f, &conf, t);
        // new messages, across several polls
        for k in 1..6 {
            say(&con, "m", "user", t - 7.0 * k as f64);
            say(&con, "c", "user", t - 1.0);
            f.poll();
            check(&f, &conf, t);
        }
        // a session archived after its messages leaves the counters
        con.execute("update sessions set archived=1 where id='m'", []).unwrap();
        f.poll();
        check(&f, &conf, t);
        // time passes without a write
        check(&f, &conf, t + 1200.0);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn restart_resumes_from_the_cursor() {
        let (home, con) = setup("resume");
        let conf = crate::conf::load(&home);
        let t = now() as f64;
        say(&con, "d", "user", t - 86400.0);
        say(&con, "d", "user", t - 60.0);
        let mut f = Feed::new(&home, &home);
        f.poll();
        f.save();
        let known = f.minutes.clone();
        assert_eq!(known.len(), 2);
        // Proof that history is not read again: it is gone from the database.
        con.execute("delete from messages where id = 1", []).unwrap();
        say(&con, "m", "user", t - 5.0);
        let mut g = Feed::new(&home, &home);
        g.poll();
        assert!(known.is_subset(&g.minutes));
        assert_eq!(g.cursor, 3);
        check(&g, &conf, t);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn recreated_or_missing_database() {
        let (home, con) = setup("recreated");
        let conf = crate::conf::load(&home);
        let t = now() as f64;
        for _ in 0..5 {
            say(&con, "d", "user", t - 10.0);
        }
        let mut f = Feed::new(&home, &home);
        f.poll();
        assert_eq!(f.cursor, 5);
        con.execute_batch("delete from messages; delete from sqlite_sequence;").unwrap();
        say(&con, "m", "user", t - 3.0);
        f.poll();
        assert_eq!(f.cursor, 1);
        check(&f, &conf, t);
        // unreadable: reported, and the cursor does not move
        drop(con);
        std::fs::remove_dir_all(format!("{home}/.hermes")).unwrap();
        f.poll();
        assert_eq!(f.activity(&conf, t)["ok"], false);
        assert_eq!(f.cursor, 1);
        let _ = std::fs::remove_dir_all(&home);
    }
}
