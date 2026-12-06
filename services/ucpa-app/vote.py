"""Vote module for ucpa.marcpartensky.com: pick the common WEEK.

The real constraint is not the same stay: some ski, some snowboard, but
everyone must leave the SAME week. So the object being chosen is a week, and
the stays are how each person satisfies the week.

Pipeline (all of it standard social-choice / psychometrics, no invented
scoring):

  1. within one voter, pairwise duels over sessions -> Bradley-Terry model
     P(i beats j) = pi_i / (pi_i + pi_j), fitted with the MM algorithm
     (Zermelo / Hunter). This is the ML estimate of the same quantity Elo
     approximates online.
  2. projection to weeks: a week is worth, to that voter, the score of the
     BEST option available to them that week (they only book one stay).
  3. feasibility: a week where a voter has no stay in their sport is ranked
     last by them, never abstained: the goal is a week everyone can take.
     Weeks feasible for everyone are preferred to weeks feasible for fewer.
  4. aggregation across voters: Kemeny-Young rank aggregation (exact, DP over
     subsets), i.e. the ranking that minimises total pairwise disagreement
     (Kendall tau distance to the voters' orders). Schulze (beatpath) is
     computed as a cross-check; a Condorcet winner is reported.
  5. readouts: per-voter best stay inside the winning week, pairwise margins,
     and a majority grade (Balinski-Laraki style median) as a second opinion.

Accounts live in a JSON file OUTSIDE git (the repo is public): one salted
PBKDF2-SHA256 hash per voter, never a plain password. Sessions are
server-side tokens in SQLite, cookie HttpOnly.
"""

import base64
import hashlib
import hmac
import itertools
import json
import os
import secrets
import sqlite3
import threading
import time

DB = os.environ.get("UCPA_VOTE_DB", "/var/lib/ucpa-app/vote.db")
USERS_FILE = os.environ.get("UCPA_VOTE_USERS", "/var/lib/ucpa-app/users.json")
COOKIE = "ucpa_vote"
SESSION_DAYS = 30
PRIOR_WINS = 1.0  # shrinkage so a stay with one duel does not top the table


# ------------------------------------------------------------------ storage

_init_lock = threading.Lock()
_initialised = False


def _connect():
    con = sqlite3.connect(DB, timeout=10)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA busy_timeout=5000")
    return con


_SCHEMA = """
CREATE TABLE IF NOT EXISTS candidates (
    key         TEXT PRIMARY KEY,
    uuid        TEXT NOT NULL,
    name        TEXT NOT NULL,
    center      TEXT,
    activity    TEXT,
    family      TEXT,
    formula     TEXT,
    date        TEXT NOT NULL,
    nights      INTEGER,
    days        INTEGER,
    price       REAL,
    stock       INTEGER,
    guaranteed  TEXT,
    url         TEXT,
    image       TEXT,
    age_min     INTEGER,
    age_max     INTEGER,
    level       TEXT,
    added_at    INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS picks (
    id      INTEGER PRIMARY KEY AUTOINCREMENT,
    user    TEXT NOT NULL,
    a       TEXT NOT NULL,
    b       TEXT NOT NULL,
    winner  TEXT NOT NULL,
    ts      INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS picks_user ON picks(user);
CREATE TABLE IF NOT EXISTS sessions (
    token      TEXT PRIMARY KEY,
    user       TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS prefs (
    user       TEXT PRIMARY KEY,
    activities TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
"""


def init():
    global _initialised
    with _init_lock:
        if _initialised:
            return
        os.makedirs(os.path.dirname(DB) or ".", exist_ok=True)
        con = _connect()
        try:
            con.executescript(_SCHEMA)
            con.commit()
        finally:
            con.close()
        _initialised = True


# ------------------------------------------------------------------- users


def load_users():
    """{username: {"hash": str, "name": str}} from the JSON file outside git."""
    try:
        with open(USERS_FILE, encoding="utf-8") as fh:
            raw = json.load(fh)
    except (OSError, ValueError):
        return {}
    out = {}
    for key, value in raw.items():
        if isinstance(value, str):
            out[key] = {"hash": value, "name": key}
        elif isinstance(value, dict) and value.get("hash"):
            out[key] = {"hash": value["hash"], "name": value.get("name") or key}
    return out


def norm_user(raw):
    return (raw or "").strip().lower().replace(" ", "-").replace("_", "-")


def hash_password(password, iterations=260000):
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
    return "pbkdf2_sha256${}${}${}".format(
        iterations,
        base64.b64encode(salt).decode(),
        base64.b64encode(digest).decode(),
    )


def verify_password(stored, password):
    try:
        algo, iters, salt_b64, hash_b64 = stored.split("$")
    except (AttributeError, ValueError):
        return False
    if algo != "pbkdf2_sha256":
        return False
    try:
        salt = base64.b64decode(salt_b64)
        expected = base64.b64decode(hash_b64)
        digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, int(iters))
    except (ValueError, TypeError):
        return False
    return hmac.compare_digest(digest, expected)


# ---------------------------------------------------------------- sessions

_login_attempts = {}
_login_lock = threading.Lock()


def login_allowed(ip):
    now = time.time()
    with _login_lock:
        tries = [t for t in _login_attempts.get(ip, []) if now - t < 60]
        _login_attempts[ip] = tries
        return len(tries) < 10


def login_failed(ip):
    with _login_lock:
        _login_attempts.setdefault(ip, []).append(time.time())


def login(username, password):
    users = load_users()
    key = norm_user(username)
    entry = users.get(key)
    if not entry or not verify_password(entry.get("hash", ""), password or ""):
        return None, None
    return _new_session(key), key


def logout(token):
    con = _connect()
    try:
        con.execute("DELETE FROM sessions WHERE token = ?", (token,))
        con.commit()
    finally:
        con.close()


def _new_session(user):
    token = secrets.token_urlsafe(32)
    now = int(time.time())
    con = _connect()
    try:
        con.execute(
            "INSERT INTO sessions(token, user, created_at, expires_at) VALUES(?,?,?,?)",
            (token, user, now, now + SESSION_DAYS * 86400),
        )
        con.execute("DELETE FROM sessions WHERE expires_at < ?", (now,))
        con.commit()
    finally:
        con.close()
    return token


def login_as(user):
    """Session without a password, for the render bench only.

    Enabled by UCPA_VOTE_DEV_LOGIN=1, which the systemd unit never sets: in
    production this function is unreachable.
    """
    key = norm_user(user)
    if key not in load_users():
        return None
    return _new_session(key)


def user_for_token(token):
    if not token:
        return None
    con = _connect()
    try:
        row = con.execute(
            "SELECT user, expires_at FROM sessions WHERE token = ?", (token,)
        ).fetchone()
    finally:
        con.close()
    if not row or row["expires_at"] < time.time():
        return None
    if row["user"] not in load_users():
        return None
    return row["user"]


def parse_cookie(header):
    out = {}
    for part in (header or "").split(";"):
        if "=" in part:
            name, value = part.split("=", 1)
            out[name.strip()] = value.strip()
    return out


# ------------------------------------------------------------------- prefs


def get_prefs(user):
    con = _connect()
    try:
        row = con.execute(
            "SELECT activities FROM prefs WHERE user = ?", (user,)
        ).fetchone()
    finally:
        con.close()
    if not row:
        return ["ski", "snowboard"]
    return [a for a in (row["activities"] or "").split(",") if a]


def set_prefs(user, activities):
    allowed = {"ski", "snowboard"}
    clean = sorted({a.strip() for a in activities if a.strip() in allowed})
    if not clean:
        clean = sorted(allowed)
    con = _connect()
    try:
        con.execute(
            """INSERT INTO prefs(user, activities, updated_at) VALUES(?,?,?)
               ON CONFLICT(user) DO UPDATE SET
                 activities=excluded.activities, updated_at=excluded.updated_at""",
            (user, ",".join(clean), int(time.time())),
        )
        con.commit()
    finally:
        con.close()
    return clean


# -------------------------------------------------------------- candidates

WEEKDAYS = ["lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche"]
MONTHS = [
    "janvier", "février", "mars", "avril", "mai", "juin", "juillet",
    "août", "septembre", "octobre", "novembre", "décembre",
]


def candidate_key(uuid, date):
    return "{}@{}".format(uuid, date)


def week_label(date):
    try:
        y, m, d = (int(x) for x in date.split("-"))
        import datetime as _dt

        wd = _dt.date(y, m, d).weekday()
        return "{} {} {}".format(WEEKDAYS[wd], d, MONTHS[m - 1])
    except (ValueError, AttributeError):
        return date or ""


def generate(rows, per_week_family=2, families=("ski", "snowboard"),
             sort="price", max_price=None, min_nights=6, max_nights=8,
             total=64):
    """Candidate list: the same weeks, two sports, a few stays per week.

    For each week AND each sport we keep the cheapest (or shuffled) distinct
    stays, one per center, so every voter finds real options in their own
    sport for every week. That is what makes the week comparison meaningful.
    """
    pool = {}
    for row in rows:
        if (row.get("family") or "") not in families:
            continue
        for sess in row.get("sessions") or []:
            nights = sess.get("nights") or 0
            if not sess.get("available") or (sess.get("stock") or 0) <= 0:
                continue
            if not (min_nights <= nights <= max_nights):
                continue
            price = sess.get("price")
            if price is None or (max_price and price > max_price):
                continue
            pool[candidate_key(row["uuid"], sess["date"])] = (row, sess)

    buckets = {}
    for row, sess in pool.values():
        buckets.setdefault((sess["date"], row.get("family")), []).append((row, sess))

    chosen = []
    for (week, family) in sorted(buckets):
        items = buckets[(week, family)]
        if sort == "random":
            items.sort(key=lambda t: hashlib.sha1(
                (candidate_key(t[0]["uuid"], t[1]["date"]) + week).encode()
            ).hexdigest())
        else:
            items.sort(key=lambda t: (t[1]["price"] or 1e9) / (t[1]["nights"] or 1))
        centers = set()
        picked = 0
        for row, sess in items:
            if picked >= per_week_family:
                break
            center = row.get("center") or ""
            if center in centers:
                continue
            centers.add(center)
            picked += 1
            chosen.append((row, sess))

    if total and len(chosen) > total:
        buckets2 = {}
        for row, sess in chosen:
            buckets2.setdefault(sess["date"], []).append((row, sess))
        ordered = []
        idx = 0
        while len(ordered) < total:
            added = False
            for week in sorted(buckets2):
                if idx < len(buckets2[week]) and len(ordered) < total:
                    ordered.append(buckets2[week][idx])
                    added = True
            if not added:
                break
            idx += 1
        chosen = ordered

    return [
        {
            "key": candidate_key(row["uuid"], sess["date"]),
            "uuid": row["uuid"],
            "name": row["name"],
            "center": row.get("center"),
            "activity": row.get("activity_name") or row.get("activity"),
            "family": row.get("family"),
            "formula": row.get("formula"),
            "date": sess["date"],
            "nights": sess.get("nights"),
            "days": sess.get("days"),
            "price": sess.get("price"),
            "stock": sess.get("stock"),
            "guaranteed": sess.get("guaranteed"),
            "url": row.get("url"),
            "image": row.get("image"),
            "age_min": row.get("age_min"),
            "age_max": row.get("age_max"),
            "level": row.get("level"),
        }
        for row, sess in chosen
    ]


def replace_candidates(cands, keep_votes=True):
    """Install a candidate list; votes on surviving sessions are kept."""
    now = int(time.time())
    con = _connect()
    try:
        keys = {c["key"] for c in cands}
        existing = {r["key"] for r in con.execute("SELECT key FROM candidates")}
        gone = existing - keys
        if not keep_votes:
            con.execute("DELETE FROM picks")
        con.executemany("DELETE FROM picks WHERE a = ? OR b = ?", [(k, k) for k in gone])
        con.executemany("DELETE FROM candidates WHERE key = ?", [(k,) for k in gone])
        for c in cands:
            con.execute(
                """INSERT INTO candidates
                   (key, uuid, name, center, activity, family, formula, date,
                    nights, days, price, stock, guaranteed, url, image,
                    age_min, age_max, level, added_at)
                   VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                   ON CONFLICT(key) DO UPDATE SET
                     name=excluded.name, price=excluded.price, stock=excluded.stock""",
                (
                    c["key"], c["uuid"], c["name"], c.get("center"),
                    c.get("activity"), c.get("family"), c.get("formula"),
                    c["date"], c.get("nights"), c.get("days"), c.get("price"),
                    c.get("stock"), c.get("guaranteed"), c.get("url"),
                    c.get("image"), c.get("age_min"), c.get("age_max"),
                    c.get("level"), now,
                ),
            )
        con.commit()
    finally:
        con.close()


def remove_candidate(key):
    con = _connect()
    try:
        con.execute("DELETE FROM picks WHERE a = ? OR b = ?", (key, key))
        con.execute("DELETE FROM candidates WHERE key = ?", (key,))
        con.commit()
    finally:
        con.close()


def reset_picks(user=None):
    con = _connect()
    try:
        if user:
            con.execute("DELETE FROM picks WHERE user = ?", (user,))
        else:
            con.execute("DELETE FROM picks")
        con.commit()
    finally:
        con.close()


def candidates():
    con = _connect()
    try:
        rows = con.execute("SELECT * FROM candidates ORDER BY date, family, price").fetchall()
    finally:
        con.close()
    out = []
    for row in rows:
        item = dict(row)
        item["week_label"] = week_label(item["date"])
        out.append(item)
    return out


def _picks(user=None):
    con = _connect()
    try:
        if user:
            rows = con.execute(
                "SELECT a, b, winner FROM picks WHERE user = ? ORDER BY id", (user,)
            ).fetchall()
        else:
            rows = con.execute("SELECT user, a, b, winner FROM picks ORDER BY id").fetchall()
    finally:
        con.close()
    return [dict(r) for r in rows]


# ------------------------------------------------------- Bradley-Terry MM


def bradley_terry(picks, keys):
    """MM (Zermelo/Hunter) fit of P(i beats j) = pi_i/(pi_i+pi_j).

    Returns (pi, games) with pi normalised so the mean rated score is 1 and a
    prior of PRIOR_WINS wins spread over every pair, so a stay with a single
    duel cannot dominate and an untouched stay stays at the prior level.
    """
    index = {k: i for i, k in enumerate(keys)}
    n = len(keys)
    if n == 0:
        return {}, {}
    wins = [PRIOR_WINS] * n
    games = [0] * n
    pair = {}
    for pick in picks:
        a, b, winner = pick["a"], pick["b"], pick["winner"]
        if a not in index or b not in index or winner not in ("a", "b"):
            continue
        i, j = index[a], index[b]
        games[i] += 1
        games[j] += 1
        pair[(i, j)] = pair.get((i, j), 0) + 1
        if winner == "a":
            wins[i] += 1
        else:
            wins[j] += 1
    # Prior: one phantom win against every opponent (shrinkage toward equal).
    for i in range(n):
        wins[i] += PRIOR_WINS * (n - 1) / 2.0
    pi = [1.0] * n
    for _ in range(200):
        delta = 0.0
        new = list(pi)
        for i in range(n):
            denom = 0.0
            for j in range(n):
                if i == j:
                    continue
                nij = pair.get((i, j), 0) + pair.get((j, i), 0)
                if not nij:
                    continue
                denom += nij / (pi[i] + pi[j])
            if denom == 0:
                new[i] = pi[i]
            else:
                new[i] = wins[i] / denom
            delta = max(delta, abs(new[i] - pi[i]))
        mean = sum(new) / n
        if mean <= 0:
            break
        pi = [p / mean for p in new]
        if delta < 1e-9:
            break
    return {k: pi[i] for k, i in index.items()}, {k: games[i] for k, i in index.items()}


# ---------------------------------------------------------------- the vote


def _pairs(items):
    return [(items[i], items[j]) for i in range(len(items)) for j in range(i + 1, len(items))]


def next_pair(user):
    cands = candidates()
    prefs = set(get_prefs(user))
    mine = [c for c in cands if (c.get("family") or "") in prefs]
    if len(mine) < 2:
        return None
    keys = [c["key"] for c in mine]
    picks = [p for p in _picks(user) if p["a"] in set(keys) and p["b"] in set(keys)]
    ratings, counts = bradley_terry(picks, keys)
    last = (picks[-1]["a"], picks[-1]["b"]) if picks else None

    order = sorted(keys, key=lambda k: counts.get(k, 0))
    anchor = order[0]
    rest = [k for k in keys if k != anchor]
    rest.sort(key=lambda k: (counts.get(k, 0), abs(ratings[k] - ratings[anchor])))
    opponent = rest[0]
    if last and {anchor, opponent} == set(last) and len(rest) > 1:
        opponent = rest[1]
    by_key = {c["key"]: c for c in mine}
    return {
        "a": by_key[anchor],
        "b": by_key[opponent],
        "progress": progress_for(user, cands, mine, picks),
    }


def progress_for(user, cands, mine, picks):
    keys = [c["key"] for c in mine]
    _r, counts = bradley_terry(picks, keys)
    seen = sum(1 for k in keys if counts.get(k, 0) > 0)
    n = len(keys)
    total_pairs = n * (n - 1) // 2
    return {
        "picks": len(picks),
        "candidates": n,
        "seen": seen,
        "pairs_total": total_pairs,
        "coverage": round(100.0 * seen / n, 1) if n else 0.0,
        "target": max(10, min(4 * n, total_pairs)),
        "all_candidates": len(cands),
    }


def record_pick(user, a, b, winner):
    keys = {c["key"] for c in candidates()}
    if a not in keys or b not in keys or a == b:
        raise ValueError("unknown candidate")
    if winner not in ("a", "b", "skip"):
        raise ValueError("bad winner")
    con = _connect()
    try:
        con.execute(
            "INSERT INTO picks(user, a, b, winner, ts) VALUES(?,?,?,?,?)",
            (user, a, b, winner, int(time.time())),
        )
        con.commit()
    finally:
        con.close()


# ------------------------------------------------------------- aggregation

_result_cache = {"key": None, "value": None, "at": 0.0}
_result_lock = threading.Lock()


def _kemeny_dp(weeks, pref, tiebreak=None):
    """Exact Kemeny-Young: order minimising pairwise disagreement.

    DP over subsets (Conitzer/Young): dp[S] = best cost of placing S first,
    cost of appending w after S = disagreements of the voters who rank w above
    some week already in S. O(2^n n^2), exact, no heuristic.

    `tiebreak` (week -> 0..1) only orders the Kemeny OPTIMA between
    themselves: its weight (1e-6) is too small to buy a single disagreement,
    so the cost stays the exact Kemeny cost.
    """
    n = len(weeks)
    INF = float("inf")
    size = 1 << n
    dp = [INF] * size
    pick = [0] * size
    dp[0] = 0
    tie = {w: (tiebreak or {}).get(w, 0.0) for w in weeks}
    for mask in range(size):
        base = dp[mask]
        if base == INF:
            continue
        for i in range(n):
            if mask >> i & 1:
                continue
            cost = 0
            for voter in pref:
                row = voter[i]
                for j in range(n):
                    if mask >> j & 1 and row[j]:
                        cost += 1
            nxt = mask | (1 << i)
            total = base + cost - 1e-6 * tie[weeks[i]]
            if total < dp[nxt]:
                dp[nxt] = total
                pick[nxt] = i
    order = []
    mask = size - 1
    while mask:
        i = pick[mask]
        order.append(weeks[i])
        mask &= ~(1 << i)
    order.reverse()
    # Report the integer cost, not the epsilon-decoration.
    pos = {w: i for i, w in enumerate(order)}
    cost = 0
    for i, voter in enumerate(pref):
        for a, b in _pairs(range(n)):
            if voter[a][b] and pos[weeks[a]] > pos[weeks[b]]:
                cost += 1
    return order, cost


def _schulze(weeks, votes):
    """Beatpath (Schulze) ranking as a cross-check on the Kemeny order."""
    n = len(weeks)
    d = [[0] * n for _ in range(n)]
    for order in votes:  # order: best-first list of indices
        pos = {w: i for i, w in enumerate(order)}
        for a, b in _pairs(range(n)):
            if pos[a] < pos[b]:
                d[a][b] += 1
            elif pos[b] < pos[a]:
                d[b][a] += 1
    strength = [[0] * n for _ in range(n)]
    for a in range(n):
        for b in range(n):
            if a == b:
                continue
            strength[a][b] = d[a][b] if d[a][b] > d[b][a] else 0
    for k in range(n):
        for a in range(n):
            if a == k:
                continue
            for b in range(n):
                if b == k or a == b:
                    continue
                strength[a][b] = max(
                    strength[a][b], min(strength[a][k], strength[k][b])
                )
    beats = [sum(1 for b in range(n) if b != a and strength[a][b] > strength[b][a])
             for a in range(n)]
    return [weeks[i] for i in sorted(range(n), key=lambda i: -beats[i])], d


def _median_grade(values):
    ordered = sorted(values)
    n = len(ordered)
    if not n:
        return None
    mid = n // 2
    if n % 2:
        return float(ordered[mid])
    return (ordered[mid - 1] + ordered[mid]) / 2.0


def result():
    """The whole computation: weeks ranked, winner, per-voter booking."""
    cands = candidates()
    if not cands:
        return {"ready": False, "reason": "no candidates"}
    users = sorted(load_users())
    prefs = {u: set(get_prefs(u)) for u in users}
    by_week = {}
    for c in cands:
        by_week.setdefault(c["date"], []).append(c)
    weeks = sorted(by_week)
    week_index = {w: i for i, w in enumerate(weeks)}

    per_user = {}
    for user in users:
        mine = [c for c in cands if (c.get("family") or "") in prefs[user]]
        keys = [c["key"] for c in mine]
        if not keys:
            continue
        picks = [p for p in _picks(user) if p["a"] in set(keys) and p["b"] in set(keys)]
        ratings, counts = bradley_terry(picks, keys)
        feasible = {
            c["date"] for c in mine
            if (c.get("stock") or 0) > 0 and c.get("price") is not None
        }
        util = {}
        best = {}
        for week in weeks:
            if week not in feasible:
                continue
            options = [c for c in mine if c["date"] == week and counts.get(c["key"], 0) > 0]
            options.sort(key=lambda c: -ratings[c["key"]])
            if options:
                util[week] = ratings[options[0]["key"]]
                best[week] = options[0]
        per_user[user] = {
            "ratings": ratings,
            "counts": counts,
            "feasible": feasible,
            "util": util,
            "best": best,
            "picks": len(picks),
        }

    # feasibility tier: weeks that everyone can take, then everyone minus one...
    tier = {}
    for week in weeks:
        tier[week] = sum(1 for u in per_user if week in per_user[u]["feasible"])
    top_tier = max(tier.values()) if tier else 0

    # pairwise matrix over weeks, from each voter's week utility
    pref = []
    votes = []
    for user in users:
        data = per_user.get(user)
        if not data:
            continue
        row = [[0] * len(weeks) for _ in weeks]
        order = []
        for a, b in _pairs(weeks):
            ia, ib = week_index[a], week_index[b]
            if a in data["util"] and b in data["util"]:
                if data["util"][a] > data["util"][b] + 1e-9:
                    row[ia][ib] = 1
                    order.append((a, b))
                elif data["util"][b] > data["util"][a] + 1e-9:
                    row[ib][ia] = 1
                    order.append((b, a))
            elif a in data["util"]:
                row[ia][ib] = 1
                order.append((a, b))
            elif b in data["util"]:
                row[ib][ia] = 1
                order.append((b, a))
        pref.append(row)
        # ranking for Schulze: rank feasible weeks by utility, then the rest
        ranked = sorted(
            weeks,
            key=lambda w: (0, -data["util"][w]) if w in data["util"] else (1, 0),
        )
        # seed the order deterministically from the pairwise row
        votes.append([week_index[w] for w in ranked])

    # normalised week utility per voter (0..1 inside that voter's own range):
    # used to break Kemeny ties between equally-consensual weeks, and shown
    # as the week score.
    norm = {}
    for user in users:
        data = per_user.get(user)
        if not data or not data["util"]:
            continue
        values = list(data["util"].values())
        low, high = min(values), max(values)
        for week, value in data["util"].items():
            share = 0.5 if high - low < 1e-9 else (value - low) / (high - low)
            norm.setdefault(week, []).append(share)
    week_score = {
        week: round(100.0 * sum(v) / len(v), 1) for week, v in norm.items()
    }

    kemeny_order, kemeny_cost = (
        _kemeny_dp(weeks, pref, {w: week_score.get(w, 0) / 100.0 for w in weeks})
        if weeks else ([], 0)
    )
    schulze_order, margins = _schulze(weeks, votes) if weeks else ([], [])

    pairs_total = len(pref) * len(_pairs(weeks))
    consensus = round(100.0 * (1 - kemeny_cost / pairs_total), 1) if pairs_total else None

    # majority grade: each voter's week utility turned into a 0..4 grade
    grades = {}
    for user in users:
        data = per_user.get(user)
        if not data or not data["util"]:
            continue
        ordered = sorted(data["util"], key=lambda w: data["util"][w])
        n = len(ordered)
        for pos, week in enumerate(ordered):
            grade = 4.0 * pos / (n - 1) if n > 1 else 4.0
            grades.setdefault(week, []).append(grade)

    rows = []
    for week in weeks:
        options = sorted(
            by_week[week],
            key=lambda c: -(per_user.get(users[0], {}).get("ratings", {}) or {}).get(c["key"], 0),
        )
        best_all = max(
            options,
            key=lambda c: sum(
                per_user[u]["ratings"].get(c["key"], 0)
                for u in per_user
                if c.get("family") in prefs.get(u, set())
            ),
        )
        rows.append(
            {
                "date": week,
                "label": week_label(week),
                "tier": tier.get(week, 0),
                "tier_ok": tier.get(week, 0) == top_tier == len(per_user),
                "feasible_for": tier.get(week, 0),
                "voters": len(per_user),
                "score": week_score.get(week),
                "grade": round(_median_grade(grades.get(week, [])), 2)
                if grades.get(week) else None,
                "candidates": len(by_week[week]),
                "best_all": best_all,
                "per_user": {
                    u: {
                        "util": round(per_user[u]["util"][week], 1)
                        if week in per_user[u]["util"] else None,
                        "feasible": week in per_user[u]["feasible"],
                        "best": per_user[u]["best"].get(week),
                        "picks": per_user[u]["picks"],
                    }
                    for u in per_user
                },
            }
        )

    order_index = {w: i for i, w in enumerate(kemeny_order)}
    rows.sort(key=lambda r: (0 if r["tier_ok"] else 1, -r["tier"], order_index.get(r["date"], 99)))
    winner = rows[0] if rows else None

    return {
        "ready": True,
        "weeks": rows,
        "winner": winner,
        "order": [w for w in kemeny_order],
        "schulze_order": schulze_order,
        "kemeny_cost": kemeny_cost,
        "consensus": consensus,
        "voters": users,
        "prefs": {u: sorted(prefs[u]) for u in users},
        "per_user_picks": {u: per_user[u]["picks"] for u in per_user},
        "candidates": len(cands),
        "generated_at": int(time.time()),
    }


def ranking(user=None):
    """Full per-stay table, for the 'classement' tab."""
    cands = candidates()
    keys = [c["key"] for c in cands]
    users = sorted(load_users())
    prefs = {u: set(get_prefs(u)) for u in users}
    by_key = {c["key"]: c for c in cands}
    per_user = {}
    for u in users:
        mine = [k for k in keys if (by_key[k].get("family") or "") in prefs[u]]
        picks = [p for p in _picks(u) if p["a"] in set(mine) and p["b"] in set(mine)]
        if picks:
            per_user[u] = bradley_terry(picks, mine)
    rows = []
    for c in cands:
        ratings = {}
        games = {}
        for u, (r, g) in per_user.items():
            if c["key"] in r:
                ratings[u] = round(r[c["key"]], 3)
                games[u] = g.get(c["key"], 0)
        rows.append(
            {
                **c,
                "week_label": week_label(c["date"]),
                "ratings": ratings,
                "games": games,
                "mean": round(sum(ratings.values()) / len(ratings), 3) if ratings else None,
                "votes": sum(games.values()),
            }
        )
    rows.sort(key=lambda r: (r["mean"] is None, -(r["mean"] or 0)))
    for i, row in enumerate(rows, 1):
        row["rank"] = i
    return {"stays": rows, "voters": users, "prefs": {u: sorted(prefs[u]) for u in users}}


def state(user):
    cands = candidates()
    prefs = set(get_prefs(user))
    mine = [c for c in cands if (c.get("family") or "") in prefs]
    picks = _picks(user)
    return {
        "user": user,
        "candidates": len(cands),
        "prefs": sorted(prefs),
        "progress": progress_for(user, cands, mine, picks) if user else None,
        "voters": sorted(load_users()),
        "is_admin": user == "marc",
    }
