"""Event sources for the NYC events app.

Two public sources, no authentication required:

- Meetup GraphQL (https://api.meetup.com/gql-ext): `recommendedEvents` around a
  point plus `eventSearch` on a list of themes. Search is semantic and
  `totalCount` mirrors the page size, so the only way to see more is to walk
  `pageInfo.endCursor`.
- Luma public API (https://api.lu.ma/discover/get-paginated-events): city feed
  keyed by a discover place id, plus a `query` parameter for themes. The feed
  carries no description and no attendee count, so events are enriched through
  `https://api.lu.ma/event/get?event_api_id=...` (bounded, best effort).

Everything is normalized to a single dict shape (see `normalize_*`) so the web
app filters one list whatever the source.
"""

from __future__ import annotations

import json
import math
import re
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

UA = "hermes-research/1.0"
MEETUP_URL = "https://api.meetup.com/gql-ext"
LUMA_FEED = "https://api.lu.ma/discover/get-paginated-events"
LUMA_EVENT = "https://api.lu.ma/event/get"

TZ = ZoneInfo("America/New_York")

# Luma discover place for New York City (read off https://luma.com/nyc).
LUMA_PLACE = "discplace-Izx1rQVSh8njYpP"

# Anchors (see the local-event-discovery skill's nyc-anchors reference).
HOME = (40.7132722, -73.9477835)   # 273 Leonard St, Brooklyn
WORK = (40.7548227, -73.9750)      # 245 Park Ave, Manhattan

MEETUP_THEMES = [
    "social", "networking", "tech", "artificial intelligence", "startup",
    "music", "live music", "board games", "language exchange", "book club",
    "running", "hiking", "dance", "film", "photography", "cooking",
    "yoga", "crypto", "finance", "karaoke", "trivia", "wine",
    "volunteering", "career", "entrepreneur", "design", "writing", "singles",
]

LUMA_QUERIES = [
    "tech", "ai", "startup", "coworking", "hackathon", "networking",
    "music", "art", "run club", "yoga", "book club", "language",
    "dance", "film", "dinner", "board games",
]

# Themes asked of Meetup, mapped to a display tag. The search is semantic, so a
# theme word is an approximation; the returned event keeps its own topics.
MEETUP_LIST_FIELDS = (
    " id title dateTime endTime eventUrl eventType"
    " group { name urlname link }"
    " venue { name address city state lat lon }"
    " topics { edges { node { name } } }"
    " feeSettings { amount currency }"
    " featuredEventPhoto { highResUrl }"
    " rsvps { totalCount }"
)

# A Meetup event without feeSettings is usually free, but some organisers never
# set a fee and charge at the door: when the title says so, report the price as
# unknown instead of claiming "gratuit" (seen on "AfroDance ... | NOT FREE").
PAID_HINT = re.compile(r"\$\s?\d|prepaid|\bpaid\b|\bnot[- ]free\b", re.I)

# Groups that mass-post the same event at residential addresses with inflated
# RSVP counts (see the local-event-discovery skill). Flagged, hidden by default.
SPAM_PATTERNS = [
    re.compile(r"thinking through life over", re.I),
    re.compile(r"free dinner.{0,40}chance to win", re.I),
]


def log(msg: str) -> None:
    print(f"[sources] {msg}", flush=True)


# --------------------------------------------------------------------------- #
# HTTP helpers
# --------------------------------------------------------------------------- #

def _get(url: str, timeout: int = 30) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "*/*"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", "replace")


def _post_json(url: str, payload: dict, timeout: int = 30) -> dict:
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode(),
        method="POST",
        headers={"Content-Type": "application/json", "User-Agent": UA},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace"))


def haversine_km(a: tuple[float, float], b: tuple[float, float]) -> float:
    lat1, lon1 = a
    lat2, lon2 = b
    r = 6371.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    h = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(math.sqrt(h))


def _ny_iso(value: str | None) -> str | None:
    """Any ISO timestamp -> ISO 8601 with the America/New_York offset."""
    if not value:
        return None
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(TZ).isoformat()


# --------------------------------------------------------------------------- #
# Meetup
# --------------------------------------------------------------------------- #

def _meetup_gql(query: str, variables: dict) -> dict:
    body = _post_json(MEETUP_URL, {"query": query, "variables": variables})
    errors = body.get("errors") or []
    if errors:
        first = errors[0]
        kind = (first.get("extensions") or {}).get("classification", "?")
        raise RuntimeError(f"Meetup GraphQL error [{kind}]: {first.get('message')}")
    return body.get("data") or {}


def _meetup_price(node: dict) -> tuple[float | None, str | None]:
    """(price, currency) from feeSettings; 0.0 = free, None = unknown."""
    fee = node.get("feeSettings") or {}
    amount = fee.get("amount")
    if isinstance(amount, (int, float)):
        return float(amount), (fee.get("currency") or "USD")
    if PAID_HINT.search(node.get("title") or ""):
        return None, None
    return 0.0, "USD"


def _meetup_event(node: dict) -> dict:
    venue = node.get("venue") or {}
    group = node.get("group") or {}
    lat, lon = venue.get("lat"), venue.get("lon")
    price, currency = _meetup_price(node)
    return {
        "id": f"meetup:{node.get('id')}",
        "source": "meetup",
        "title": (node.get("title") or "").strip(),
        "url": node.get("eventUrl"),
        "start": _ny_iso(node.get("dateTime")),
        "end": _ny_iso(node.get("endTime")),
        "venue": venue.get("name"),
        "address": venue.get("address"),
        "city": venue.get("city"),
        "region": venue.get("state"),
        "lat": lat,
        "lon": lon,
        "online": (node.get("eventType") or "").upper() in ("ONLINE", "HYBRID") or not venue,
        "price": price,
        "currency": currency,
        "attendees": (node.get("rsvps") or {}).get("totalCount"),
        "group": group.get("name"),
        "group_url": group.get("link"),
        "tags": [((e.get("node") or {}).get("name")) for e in
                 ((node.get("topics") or {}).get("edges") or []) if (e.get("node") or {}).get("name")],
        "image": (node.get("featuredEventPhoto") or {}).get("highResUrl"),
        "description": None,
    }


def fetch_meetup(days: int = 45, pages: int = 5, search_pages: int = 2) -> list[dict]:
    """Recommended events (paged) + themed searches, deduplicated by id."""
    now = datetime.now(TZ)
    end = now + timedelta(days=days)
    events: dict[str, dict] = {}
    errors = []

    rec_q = (
        "query($f: RecommendedEventsFilter!, $n: Int, $after: String) {"
        " recommendedEvents(filter: $f, first: $n, after: $after) {"
        " pageInfo { endCursor } edges { node {" + MEETUP_LIST_FIELDS + "} } } }"
    )
    cursor = None
    for _ in range(pages):
        try:
            data = _meetup_gql(rec_q, {
                "f": {"lat": HOME[0], "lon": HOME[1], "radius": 25},
                "n": 50, "after": cursor,
            })
        except (urllib.error.URLError, RuntimeError, TimeoutError) as err:
            errors.append(f"recommendedEvents: {err}")
            break
        conn = data.get("recommendedEvents") or {}
        edges = conn.get("edges") or []
        for e in edges:
            ev = _meetup_event(e.get("node") or {})
            events[ev["id"]] = ev
        cursor = (conn.get("pageInfo") or {}).get("endCursor")
        if not cursor or not edges:
            break

    search_q = (
        "query($f: EventSearchFilter!, $n: Int, $after: String) {"
        " eventSearch(filter: $f, first: $n, after: $after,"
        " sort: {sortField: DATETIME, sortOrder: ASC}) {"
        " pageInfo { endCursor } edges { node {" + MEETUP_LIST_FIELDS + "} } } }"
    )
    for theme in MEETUP_THEMES:
        cursor = None
        for _ in range(search_pages):
            try:
                data = _meetup_gql(search_q, {
                    "f": {"query": theme, "lat": HOME[0], "lon": HOME[1], "radius": 25,
                          "eventType": "PHYSICAL",
                          "startDateRange": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                          "endDateRange": end.strftime("%Y-%m-%dT%H:%M:%SZ")},
                    "n": 50, "after": cursor,
                })
            except (urllib.error.URLError, RuntimeError, TimeoutError) as err:
                errors.append(f"eventSearch[{theme}]: {err}")
                break
            conn = data.get("eventSearch") or {}
            edges = conn.get("edges") or []
            for e in edges:
                ev = _meetup_event(e.get("node") or {})
                events[ev["id"]] = ev
            cursor = (conn.get("pageInfo") or {}).get("endCursor")
            if not cursor or not edges:
                break

    log(f"meetup: {len(events)} events ({len(errors)} errors)")
    return list(events.values()), errors


# --------------------------------------------------------------------------- #
# Luma
# --------------------------------------------------------------------------- #

def _luma_feed(query: str | None, pages: int = 2) -> list[dict]:
    out: list[dict] = []
    cursor = None
    for _ in range(pages):
        params = {
            "discover_place_api_id": LUMA_PLACE,
            "pagination_limit": "50",
        }
        if query:
            params["query"] = query
        if cursor:
            params["pagination_cursor"] = cursor
        try:
            data = json.loads(_get(f"{LUMA_FEED}?{urllib.parse.urlencode(params)}"))
        except (urllib.error.URLError, json.JSONDecodeError, TimeoutError) as err:
            log(f"luma feed [{query or 'default'}] error: {err}")
            break
        entries = data.get("entries") or []
        out.extend(e.get("event") or {} for e in entries)
        cursor = data.get("next_cursor")
        if not cursor or not entries:
            break
    return out


def _luma_detail(api_id: str) -> dict:
    """Full event payload.

    The response puts the detail fields at the TOP level (ticket_types,
    guest_count, calendar, description_mirror...) and repeats the feed summary
    under the `event` key: do not return `data["event"]`, it carries none of
    them.
    """
    try:
        data = json.loads(_get(f"{LUMA_EVENT}?event_api_id={api_id}", timeout=20))
    except (urllib.error.URLError, json.JSONDecodeError, TimeoutError):
        return {}
    return data if isinstance(data, dict) else {}


def _luma_price(detail: dict) -> tuple[float | None, str | None]:
    """Cheapest ticket in USD; 0.0 when the event is free, None when unknown.

    A ticket type with `type: "free"` and no `cents` is a free ticket, not an
    unknown price: every Luma event carries at least one ticket type.
    """
    tickets = detail.get("ticket_types") or []
    if not tickets:
        return None, None
    prices, currency = [], "USD"
    for t in tickets:
        if t.get("currency"):
            currency = t["currency"]
        cents = t.get("cents")
        if isinstance(cents, (int, float)):
            prices.append(float(cents) / 100.0)
        elif (t.get("type") or "") == "free":
            prices.append(0.0)
    if not prices:
        return None, None
    return min(prices), currency


def _luma_attendees(detail: dict) -> int | None:
    for key in ("guest_count", "ticket_count"):
        n = detail.get(key)
        if isinstance(n, (int, float)):
            return int(n)
    return None


def _luma_snippet(detail: dict) -> str | None:
    mirror = detail.get("description_mirror")
    if not isinstance(mirror, dict):
        return None
    text = []

    def walk(node):
        if isinstance(node, dict):
            if node.get("type") == "text" and node.get("text"):
                text.append(str(node["text"]))
            for child in node.get("content") or []:
                walk(child)
        elif isinstance(node, list):
            for child in node:
                walk(child)

    walk(mirror)
    joined = re.sub(r"\s+", " ", " ".join(text)).strip()
    return joined[:600] or None


def _luma_event(raw: dict, detail: dict | None = None) -> dict:
    # `detail` carries the feed summary again under its own `event` key, and the
    # detail fields (calendar, guest_count, ticket_types) at the top level.
    summary = (detail or {}).get("event") or {}
    geo = summary.get("geo_address_info") or raw.get("geo_address_info") or {}
    coord = (summary.get("coordinate") or raw.get("coordinate")
             or geo.get("place_coordinate") or {})
    price, currency = (None, None)
    attendees = None
    description = None
    if detail:
        price, currency = _luma_price(detail)
        attendees = _luma_attendees(detail)
        description = _luma_snippet(detail)
    calendar = (detail or {}).get("calendar") or {}
    return {
        "id": f"luma:{raw.get('api_id')}",
        "source": "luma",
        "title": (raw.get("name") or "").strip(),
        "url": f"https://lu.ma/{raw.get('url')}" if raw.get("url") else None,
        "start": _ny_iso(raw.get("start_at")),
        "end": _ny_iso(raw.get("end_at")),
        "venue": geo.get("description") or geo.get("place_name") or None,
        "address": geo.get("full_address") or geo.get("address"),
        "city": geo.get("city"),
        "region": geo.get("region_short") or geo.get("region"),
        "lat": coord.get("latitude"),
        "lon": coord.get("longitude"),
        "online": (raw.get("location_type") or "") != "offline",
        "price": price,
        "currency": currency,
        "attendees": attendees,
        "group": calendar.get("name"),
        "group_url": f"https://lu.ma/{raw.get('calendar_api_id')}" if raw.get("calendar_api_id") else None,
        "tags": [t for t in [(raw.get("event_type") or None)] if t],
        "image": raw.get("cover_url") or raw.get("social_image_url"),
        "description": description,
    }


def fetch_luma(days: int = 45, enrich_cap: int = 200) -> list[dict]:
    """City feed (paged) + themed queries, deduplicated, then enriched."""
    now = datetime.now(TZ)
    end = now + timedelta(days=days)
    raws: dict[str, dict] = {}

    for raw in _luma_feed(None, pages=3):
        if raw.get("api_id"):
            raws[raw["api_id"]] = raw
    for query in LUMA_QUERIES:
        for raw in _luma_feed(query, pages=2):
            if raw.get("api_id"):
                raws.setdefault(raw["api_id"], raw)

    kept = []
    for raw in raws.values():
        start = _ny_iso(raw.get("start_at"))
        if not start:
            continue
        try:
            when = datetime.fromisoformat(start)
        except ValueError:
            continue
        if when < now - timedelta(hours=6) or when > end:
            continue
        kept.append(raw)

    kept.sort(key=lambda r: r.get("start_at") or "")
    # The feed carries no price and no headcount: those two filters need a
    # per-event call. Only the soonest 200 are enriched (the ones anybody
    # actually filters on); the rest show as "unknown", never as free.
    enrich = kept[:enrich_cap]
    details: dict[str, dict] = {}
    if enrich:
        with ThreadPoolExecutor(max_workers=6) as pool:
            for raw, detail in zip(enrich, pool.map(lambda r: _luma_detail(r["api_id"]), enrich)):
                if detail:
                    details[raw["api_id"]] = detail

    events = [_luma_event(raw, details.get(raw["api_id"])) for raw in kept]
    log(f"luma: {len(events)} events ({len(details)} enriched)")
    return events, []


# --------------------------------------------------------------------------- #
# Assembly
# --------------------------------------------------------------------------- #

def _flag_spam(events: list[dict]) -> None:
    """Mark obvious noise so the front can hide it by default.

    Two signals, both narrow: a known spam title pattern, and one group posting
    three or more events the SAME DAY at the same address with a crowd already
    in the tens. A recurring group spread over the month (runners, hikers, book
    clubs) is normal and must not be flagged.
    """
    by_day: dict[tuple, int] = {}
    for ev in events:
        key = (ev.get("group"), ev.get("address"), (ev.get("start") or "")[:10])
        by_day[key] = by_day.get(key, 0) + 1
    for ev in events:
        flagged = any(p.search(ev.get("title") or "") for p in SPAM_PATTERNS)
        key = (ev.get("group"), ev.get("address"), (ev.get("start") or "")[:10])
        if ev.get("group") and by_day.get(key, 0) >= 3 and (ev.get("attendees") or 0) >= 25:
            flagged = True
        ev["suspicious"] = flagged


def build(days: int = 45) -> dict:
    meetup, meetup_errors = fetch_meetup(days=days)
    luma, luma_errors = fetch_luma(days=days)
    events = meetup + luma

    for ev in events:
        ev["distance_home_km"] = (
            round(haversine_km(HOME, (ev["lat"], ev["lon"])), 2)
            if ev.get("lat") and ev.get("lon") else None
        )
        ev["distance_work_km"] = (
            round(haversine_km(WORK, (ev["lat"], ev["lon"])), 2)
            if ev.get("lat") and ev.get("lon") else None
        )
    _flag_spam(events)
    events.sort(key=lambda e: e.get("start") or "")

    tags: dict[str, int] = {}
    cities: dict[str, int] = {}
    for ev in events:
        for tag in ev.get("tags") or []:
            tags[tag] = tags.get(tag, 0) + 1
        if ev.get("city"):
            cities[ev["city"]] = cities.get(ev["city"], 0) + 1

    return {
        "built_at": datetime.now(TZ).isoformat(),
        "window_days": days,
        "anchors": {"home": HOME, "work": WORK},
        "events": events,
        "facets": {
            "tags": sorted(tags.items(), key=lambda kv: -kv[1])[:60],
            "cities": sorted(cities.items(), key=lambda kv: -kv[1]),
            "suspicious": sum(1 for e in events if e.get("suspicious")),
        },
        "errors": meetup_errors + luma_errors,
    }


if __name__ == "__main__":
    import sys

    out = build(days=int(sys.argv[1]) if len(sys.argv) > 1 else 45)
    path = sys.argv[2] if len(sys.argv) > 2 else "/tmp/events-probe.json"
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(out, fh, ensure_ascii=False, indent=1)
    print(json.dumps({k: v for k, v in out.items() if k != "events"}, ensure_ascii=False, indent=1))
    print(f"events={len(out['events'])} -> {path}")
    for ev in out["events"][:6]:
        print(" -", ev["source"], ev["start"], "|", ev["title"][:48], "|", ev.get("city"),
              "| rsvp", ev.get("attendees"), "| $", ev.get("price"))
