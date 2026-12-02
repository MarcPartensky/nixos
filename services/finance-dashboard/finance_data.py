#!/usr/bin/env python3
"""finance_data: Wise + Chase ingestion for the finance dashboard.

The dashboard computes every figure at request time from `Dataset.rows`, so
nothing here is aggregated: this module only fetches, converts to EUR and
categorises. Windows (7 days, MTD, projections) belong to the page.

Sources
-------
- Wise: personal profile balances + /v1/activities (card payments and direct
  debits, CANCELLED authorisations dropped).
- Chase: SimpleFIN Bridge, both accounts (Freedom Unlimited + Total Checking),
  pending included. The bridge caps a request at 90 days and the credit
  account comes back with roughly its last 100 transactions only, hence
  per-source coverage dates in the payload.

No secret is ever logged. Token files are read at each refresh, so a rotated
secret is picked up without a restart.
"""

import base64
import collections
import datetime as dt
import json
import os
import pathlib
import re
import ssl
import threading
import time
import urllib.parse
import urllib.request

STATE = pathlib.Path(
    os.environ.get("FINANCE_DATA_DIR", "/var/lib/hermes/workspace/finance")
)
CACHE_DIR = STATE / "cache"
DATASET = CACHE_DIR / "dataset.json"
FX_CACHE = STATE / "fx.json"

WISE_TOKEN_FILES = [
    pathlib.Path("/run/secrets/wise_api_token"),
    pathlib.Path("/var/lib/hermes/.hermes/wise-api-token"),
]
SIMPLEFIN_URL_FILES = [
    pathlib.Path("/run/secrets/simplefin_access_url"),
    pathlib.Path("/var/lib/hermes/.hermes/simplefin-access-url"),
]

WISE_DAYS = int(os.environ.get("FINANCE_WISE_DAYS", "400"))
CHASE_DAYS = int(os.environ.get("FINANCE_CHASE_DAYS", "90"))

# ---------------------------------------------------------------- categories
# Keyword rules, first match wins: the specific needles come before the generic
# ones (UBER EATS before UBER), otherwise a food order lands in Transport.
RULES = [
    ("Logement", ("ROOMORS", "ROOMORS LIVING", "BUILD-IUM", "BUILD IUM", "RENT PAYMENT")),
    ("Virements", ("ZELLE", "VENMO", "CASH APP", "PAYPAL TRANSFER")),
    ("Cash", ("ATM WITHDRAWAL", "NON-CHASE ATM WITHDRAW", "ATM CASH")),
    ("Frais", ("FOREIGN EXCHANGE RATE ADJ", "ATM FEE", "INTEREST WITHHELD",
               "SERVICE FEE", "MONTHLY FEE", "OVERDRAFT FEE")),
    ("IA", ("MOONSHOT", "DEEPSEEK", "OPENROUTER", "ANTHROPIC", "OPENAI", "CHATGPT",
            "MISTRAL", "PERPLEXITY", "CURSOR", "CLAUDE", "GEMINI", "TOGETHER AI",
            "GROQ", "FIREWORKS", "HUGGING FACE", "REPLICATE")),
    ("Abonnements", ("MINT MOBILE", "LINK.COM", "NETFLIX", "SPOTIFY", "APPLE.COM",
                     "ICLOUD", "GOOGLE ONE", "GOOGLE STORAGE", "YOUTUBE", "AMAZON PRIME",
                     "GITHUB", "NOTION", "ADOBE", "RACKNERD", "HETZNER", "SURGE",
                     "OPENROUTER CREDIT", "1PASSWORD", "PROTON", "NORDVPN")),
    # UBER EATS has to be caught before the UBER needle below, otherwise every
    # delivery order is filed as a ride.
    ("Restos/bars", ("UBER EATS", "UBER *EATS")),
    ("Transport", ("MTA", "OMNY", "NJTRANSIT", " NJ TRANSIT", "STM AEROPORT", "STM LIONEL",
                   "SOCIÉTÉ DE TRANSPORT", "SOCIETE DE TRANSPORT", "UBER", "LYFT",
                   "COACH USA", "AMTRAK", "CITI BIKE", "PARKING", "TOLL", "TRAINLINE",
                   "SNCF", "RATP")),
    ("Voyage", ("AIR CANADA", "KISSANDFLY", "CIRCLE LINE", "STATUE CITY", "TOP OF THE ROCK",
                "DICE", "ARLO", "ALIZ HOTEL", "HOTEL", "AIRBNB", "EXPEDIA", "BOOKING.COM",
                "FLIXBUS", "MUSEUM", "MET MUSEUM", "AMUSEMENT")),
    ("Courses", ("LIDL", "C-TOWN", "CTOWN", "TRADER JOE", "FOODTOWN", "COSTCO", "WINES",
                 "SPIRIT", "GROCERY", "MARKET", "SUPERMARKET", "DELI", "BODEGA",
                 "HANA FOOD", "LICEY", "UBI MARKET", "TOKYO MART", "CONVENIENCE",
                 "BAKERY BAKERY")),
    ("Santé", ("DUANE", "WALGREENS", "CHEMIST", "PHARMAPRIX", "PHARMACY", "CVS",
               "CLINIC", "DENTAL", "MEDICAL", "HOSPITAL")),
    ("Sport", ("ABSOLUTE POWER", "GYM", "FITNESS", "CLIMBING", "BJJ", "YOGA", "POOL")),
    ("Shopping", ("AMAZON", "UNIQLO", "MUJI", "MACYS", "MACY'S", "TARGET", "BEST BUY",
                  "IKEA", "ZARA", "H&M", "NIKE", "DECATHLON", "EBAY", "ETSY", "SHEIN",
                  "FOOT LOCKER", "SEPHORA")),
    ("Admin", ("USCIS", "EVISA", "SHERPA", "POST OFFICE", "USPS", "DMV", "NOTARY",
               "IRS ", "TAX")),
    ("Services", ("BARBERSHOP", "BARBER", "BROOKLYN PUBLIC LIBRAR", "LAUNDRY", "TAILOR",
                  "DRY CLEAN", "LOCKSMITH")),
    ("Restos/bars", ("TST*", "TST *", "SQ *", "SQ*", "PY *", "TOAST", "RESTAURANT",
                     "BAR ", " BAR", "PUB", "DINER", "SUSHI", "RAMEN", "PHO", "PIZZA",
                     "BAGEL", "CAFE", "COFFEE", "TAVERN", "LOUNGE", "GRILL", "KITCHEN",
                     "BAKERY", "BURGER", "TACO", "KEBAB", "DELICATESSEN", "COCKTAIL",
                     "BREW", "DONUT", "BRUNCH", "NOODLE", "POKE", "FOODTRUCK", "WINGS",
                     "DELI ", "SMITH", "SPANIARD", "MARQUEE", "K TOWN", "JACK DOYLES",
                     "GREY LADY", "EMMA PEEL")),
]
UNCATEGORISED = "Restos/bars"
# Default bucket: on real data the unmatched pins are bars, diners and cafés
# whose payee carries no generic token (« Buvette », « Bubby's »). Places that
# look like neither food nor a known merchant still land here, which is why the
# page labels the breakdown as a heuristic.

# Excluded from spending: person-to-person transfers are not consumption.
NON_SPEND = {"Virements"}

# Catppuccin Mocha hues, one per category, keyed by name so a category keeps
# its colour on the donut, the stacked bars, the weekday profile and the feed.
CAT_COLORS = {
    "Logement": "#cba6f7",      # mauve
    "Courses": "#a6e3a1",       # green
    "Restos/bars": "#fab387",   # peach
    "Transport": "#89b4fa",     # blue
    "IA": "#b4befe",            # lavender
    "Abonnements": "#74c7ec",   # sapphire
    "Shopping": "#f5c2e7",      # pink
    "Voyage": "#94e2d5",        # teal
    "Santé": "#f38ba8",         # red
    "Sport": "#f9e2af",         # yellow
    "Admin": "#eba0ac",         # maroon
    "Services": "#82aaff",      # sky
    "Cash": "#f2cdcd",          # flamingo
    "Frais": "#7f849c",         # overlay1
    "Virements": "#6c7086",     # overlay0
    UNCATEGORISED: "#585b70",   # surface2
}
COLOR_FALLBACK = ["#cba6f7", "#89b4fa", "#a6e3a1", "#f9e2af", "#fab387", "#f38ba8"]


def color_of(cat, index=0):
    return CAT_COLORS.get(cat) or COLOR_FALLBACK[index % len(COLOR_FALLBACK)]


def categorize(description, payee=""):
    hay = f"{description or ''} {payee or ''}".upper()
    for cat, needles in RULES:
        for needle in needles:
            if needle in hay:
                return cat
    return UNCATEGORISED


# ---------------------------------------------------------------- helpers
def clean(s):
    return re.sub(r"<[^>]+>", "", s or "").strip()


def parse_amount(s):
    s = clean(s).replace(",", "")
    m = re.match(r"([+-]?\s*[\d.]+)\s*([A-Z]{3})", s)
    if not m:
        return None, None
    return float(m.group(1).replace(" ", "")), m.group(2)


def local_day(value):
    """Timestamp (ISO UTC string or epoch seconds) -> local calendar date.

    Wise dates are UTC and Chase epochs are absolute: keeping the UTC day
    would file a 20:00 New York purchase on the next day.
    """
    if value in (None, "", 0):
        return None
    try:
        if isinstance(value, (int, float)) or str(value).isdigit():
            return dt.datetime.fromtimestamp(float(value)).date()
        s = str(value).replace("Z", "+00:00")
        return dt.datetime.fromisoformat(s).astimezone().date()
    except (ValueError, OSError, OverflowError):
        return None


def read_first(paths, env_var=""):
    value = (os.environ.get(env_var) or "").strip() if env_var else ""
    if value:
        return value
    for p in paths:
        try:
            text = p.read_text().strip()
        except OSError:
            continue
        if text:
            return text
    return ""


def http_json(url, headers=None, token=None, context=None, timeout=60):
    req = urllib.request.Request(url, headers=headers or {})
    if not any(k.lower() == "user-agent" for k in (headers or {})):
        req.add_header("User-Agent", "hermes-finance-dashboard/1.0")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=timeout, context=context) as r:
        return json.load(r)


# ---------------------------------------------------------------- Wise
class Wise:
    def __init__(self, token):
        self.token = token
        self.base = "https://api.wise.com"

    def get(self, path, **params):
        url = self.base + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        return http_json(url, token=self.token)

    def profile(self):
        profiles = self.get("/v2/profiles")
        return next((p for p in profiles if p.get("type") == "PERSONAL"), profiles[0])

    def balances(self, pid):
        out = []
        for kind in ("STANDARD", "SAVINGS"):
            for b in self.get(f"/v4/profiles/{pid}/balances", types=kind):
                out.append(
                    {
                        "currency": b.get("currency"),
                        "amount": b.get("amount", {}).get("value"),
                        "reserved": b.get("reservedAmount", {}).get("value") or 0,
                    }
                )
        return out

    def activities(self, pid, since, until):
        items, cursor, pages = [], None, 0
        while pages < 40:
            q = {
                "size": 100,
                "since": since.strftime("%Y-%m-%dT00:00:00.000Z"),
                "until": until.strftime("%Y-%m-%dT23:59:59.000Z"),
            }
            if cursor:
                q["nextCursor"] = cursor
            d = self.get(f"/v1/profiles/{pid}/activities", **q)
            batch = d.get("activities", [])
            items += batch
            cursor = d.get("cursor")
            pages += 1
            if not cursor or not batch:
                break
        return items

    def rate(self, source, target, month):
        r = self.get(
            "/v1/rates", source=source, target=target, time=f"{month}-15T12:00:00.000Z"
        )
        return r[0]["rate"] if r else None


class Fx:
    """Mid-market rates per (currency, month), cached on disk.

    A past month never changes: it is cached for good. The current month keeps
    moving, so it is fetched on every refresh and stored under «live».
    """

    def __init__(self, path=FX_CACHE):
        self.path = path
        self.cache = {}
        self.live = {}
        try:
            self.cache = json.loads(path.read_text())
        except (OSError, ValueError):
            self.cache = {}

    def rate(self, currency, month="", live=False):
        if currency == "EUR":
            return 1.0
        if live:
            if currency in self.live:
                return self.live[currency]
            month = dt.date.today().strftime("%Y-%m")
        key = f"{currency}/{month}"
        return self.cache.get(key)

    def refresh_live(self, wise, currencies=("USD", "CAD")):
        month = dt.date.today().strftime("%Y-%m")
        for cur in currencies:
            try:
                r = wise.rate(cur, "EUR", month)
            except Exception:  # noqa: BLE001 - a missing rate must not kill the page
                r = None
            if r:
                self.live[cur] = r
                self.cache[f"{cur}/{month}"] = r

    def save(self):
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text(json.dumps(self.cache, indent=1, sort_keys=True))
            tmp.replace(self.path)
        except OSError:
            pass

    def fill_months(self, wise, months):
        """Fetch and cache the months already in the past."""
        changed = False
        for month in months:
            for cur in ("USD", "CAD"):
                if f"{cur}/{month}" in self.cache:
                    continue
                try:
                    r = wise.rate(cur, "EUR", month)
                except Exception:  # noqa: BLE001
                    continue
                if r:
                    self.cache[f"{cur}/{month}"] = r
                    changed = True
        if changed:
            self.save()


# ---------------------------------------------------------------- Chase
def spend_ts(t):
    """Real payment date of a SimpleFIN transaction.

    `posted` is the posting batch, not the purchase: nine purchases spread
    over 10-12 November can share the same posted timestamp, and it is 0 on
    pending rows. `transacted_at` is the only correct base for a per-day total.
    """
    for key in ("transacted_at", "posted"):
        try:
            v = int(t.get(key) or 0)
        except (TypeError, ValueError):
            continue
        if v:
            return v
    return 0


def simplefin_accounts(days=CHASE_DAYS):
    access = read_first(SIMPLEFIN_URL_FILES, "SIMPLEFIN_ACCESS_URL")
    if not access:
        raise RuntimeError("SimpleFIN: no access URL configured")
    if "@" not in access:
        raise RuntimeError("SimpleFIN: access URL is unreadable")
    scheme, rest = access.split("//", 1)
    auth, host = rest.split("@", 1)
    user, pwd = auth.split(":", 1)
    base = f"{scheme}//{host}"
    basic = base64.b64encode(f"{user}:{pwd}".encode()).decode()
    start = int(
        dt.datetime.combine(
            dt.date.today() - dt.timedelta(days=days), dt.time(0, 0)
        ).replace(tzinfo=dt.timezone.utc).timestamp()
    )
    # pending=1: without it the bridge hides everything from today and most of
    # yesterday, which is exactly what a live page is asked to show.
    url = base + "/accounts?" + urllib.parse.urlencode(
        {"version": "2", "start-date": start, "pending": "1"}
    )
    last_err = None
    for timeout, pause in ((90, 4), (150, 8), (180, 0)):
        try:
            data = http_json(
                url, headers={"Authorization": "Basic " + basic}, timeout=timeout
            )
            return data.get("accounts") or [], [
                str(e.get("msg") or e) for e in (data.get("errlist") or [])
            ]
        except Exception as e:  # noqa: BLE001 - network, timeout, truncated JSON
            last_err = e
            if pause:
                time.sleep(pause)
    raise RuntimeError(f"SimpleFIN: {last_err}")


def chase_rows(accounts, fx, errors):
    rows = []
    for acc in accounts or []:
        name = acc.get("name") or "Chase"
        for t in acc.get("transactions", []):
            try:
                amount = float(t.get("amount", 0))
            except (TypeError, ValueError):
                continue
            if amount >= 0:
                continue  # income and refunds never count as spending
            when = spend_ts(t)
            day = local_day(when)
            if day is None:
                errors.append(f"{name}: 1 operation without a usable date, skipped")
                continue
            desc = clean(t.get("description"))
            payee = clean(t.get("payee")) or desc
            rate = fx.rate("USD", day.strftime("%Y-%m"), live=True) or 0.90
            rows.append(
                {
                    "day": day.isoformat(),
                    "ts": when,
                    "name": payee[:40],
                    "desc": desc[:80],
                    "cat": categorize(desc, payee),
                    "eur": round(-amount * rate, 2),
                    "amount": round(-amount, 2),
                    "cur": t.get("currency") or acc.get("currency") or "USD",
                    "source": "chase",
                    "account": name,
                    "pending": bool(t.get("pending")),
                }
            )
    return rows


# ---------------------------------------------------------------- Wise rows
def wise_rows(activities, fx):
    rows = []
    for a in activities:
        if a.get("type") not in ("CARD_PAYMENT", "DIRECT_DEBIT_TRANSACTION"):
            continue
        if a.get("status") == "CANCELLED":
            continue
        amount, cur = parse_amount(a.get("primaryAmount"))
        if amount is None:
            continue
        sec, seccur = parse_amount(a.get("secondaryAmount", ""))
        day = local_day(a.get("createdOn"))
        if day is None:
            continue
        if cur == "EUR":
            eur = abs(amount)
        elif seccur == "EUR" and sec is not None:
            eur = abs(sec)
        else:
            rate = fx.rate(cur, day.strftime("%Y-%m"))
            eur = abs(amount) * rate if rate else None
        title = clean(a.get("title")) or "?"
        rows.append(
            {
                "day": day.isoformat(),
                "ts": int(dt.datetime.combine(day, dt.time(12)).timestamp()),
                "name": title[:40],
                "desc": title[:80],
                "cat": categorize(title),
                "eur": round(eur, 2) if eur is not None else None,
                "amount": round(abs(amount), 2),
                "cur": cur,
                "source": "wise",
                "account": "Wise",
                "pending": False,
            }
        )
    return rows


# ---------------------------------------------------------------- dataset
def build_dataset():
    """Fetch everything. Raises on a fatal (Wise) failure, never on Chase."""
    errors = []
    fx = Fx()

    token = read_first(WISE_TOKEN_FILES, "WISE_API_TOKEN")
    if not token:
        raise RuntimeError("Wise: no API token configured")
    wise = Wise(token)
    profile = wise.profile()
    pid = profile["id"]
    balances = wise.balances(pid)
    today = dt.date.today()
    activities = wise.activities(pid, today - dt.timedelta(days=WISE_DAYS), today)
    months = sorted({a["createdOn"][:7] for a in activities})
    fx.fill_months(wise, months)
    fx.refresh_live(wise)

    rows = wise_rows(activities, fx)
    missing = sum(1 for r in rows if r["eur"] is None)
    if missing:
        errors.append(f"Wise: {missing} operation(s) without an FX rate, skipped")
    rows = [r for r in rows if r["eur"] is not None]

    try:
        accounts, sf_errors = simplefin_accounts()
        # The 90-day cap is a property of the bridge, not a failure: coverage
        # dates already say how far back each account goes.
        errors.extend(
            f"Chase: {e}" for e in sf_errors if "exceeds limit of 90 days" not in e
        )
        rows += chase_rows(accounts, fx, errors)
    except Exception as e:  # noqa: BLE001 - the page must survive a Chase outage
        accounts = []
        errors.append(f"Chase: {e}")

    accounts_meta = [
        {
            "name": a.get("name"),
            "balance": a.get("balance"),
            "currency": a.get("currency", "USD"),
            "count": len(a.get("transactions") or []),
        }
        for a in accounts or []
    ]
    coverage = {}
    for r in rows:
        key = r["account"]
        if key not in coverage or r["day"] < coverage[key]:
            coverage[key] = r["day"]

    return {
        "fetched_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "errors": errors,
        "balances": balances,
        "accounts": accounts_meta,
        "coverage": coverage,
        "fx": {k: v for k, v in sorted(fx.cache.items()) if k.endswith(today.strftime("%Y-%m"))},
        "rows": rows,
    }


class Store:
    """In-memory dataset with a background refresh.

    A request never waits on the network: it serves the last good dataset and
    asks for a refresh in the background when that dataset is older than the
    refresh interval. A failed refresh keeps the previous data and shows the
    error, so a SimpleFIN timeout cannot blank the page.
    """

    def __init__(self, refresh_seconds=600):
        self.refresh_seconds = refresh_seconds
        self.lock = threading.Lock()
        self.dataset = None
        self.error = None
        self.loaded_at = 0.0
        self._busy = False

    def load_cache(self):
        try:
            data = json.loads(DATASET.read_text())
        except (OSError, ValueError):
            return None
        if not data.get("rows"):
            return None
        self.dataset = data
        self.loaded_at = time.time()
        return data

    def age(self):
        if not self.dataset:
            return float("inf")
        try:
            when = dt.datetime.fromisoformat(self.dataset["fetched_at"])
        except (KeyError, ValueError):
            return float("inf")
        return (dt.datetime.now().astimezone() - when).total_seconds()

    def refresh(self, blocking=False):
        with self.lock:
            if self._busy:
                return False
            self._busy = True

        def run():
            try:
                data = build_dataset()
            except Exception as e:  # noqa: BLE001 - surfaced on the page
                self.error = f"{type(e).__name__}: {e}"
                return
            finally:
                with self.lock:
                    self._busy = False
            CACHE_DIR.mkdir(parents=True, exist_ok=True)
            tmp = DATASET.with_suffix(".tmp")
            try:
                tmp.write_text(json.dumps(data))
                tmp.replace(DATASET)
            except OSError:
                pass
            self.dataset = data
            self.loaded_at = time.time()
            self.error = None

        if blocking:
            run()
            return True
        threading.Thread(target=run, daemon=True).start()
        return True

    def snapshot(self):
        """Serve what we have, kick a refresh if stale, never block."""
        if self.dataset is None:
            self.refresh(blocking=True)
        elif self.age() > self.refresh_seconds:
            self.refresh()
        return self.dataset, self.error, self.age()


if __name__ == "__main__":  # manual probe: python3 finance_data.py
    d = build_dataset()
    by = collections.Counter(r["source"] for r in d["rows"])
    print(json.dumps({k: v for k, v in d.items() if k != "rows"}, indent=1, ensure_ascii=False))
    print("rows", dict(by), "coverage", d["coverage"])
