#!/usr/bin/env python3
"""services/finance-dashboard: live spending page for marc.

Chain: Pangolin (finance.marcpartensky.com, SSO) -> newt (site tower)
         -> 127.0.0.1:9142 (this service).

Every figure below is computed at request time from the raw transactions
returned by `finance_data.py` (Wise + Chase, EUR-normalised). Nothing is read
from a nightly snapshot: the 7-day, 30-day and month-to-date windows, the
projections and the weekday profile all move with the current local date, and
the data itself is refreshed in the background every FINANCE_REFRESH_SECONDS.

Rendering is server-side SVG, no JS, no CDN: the page opens even with the
network down, and a displayed number is always the one this process computed.
"""

import datetime as dt
import html
import json
import math
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import finance_data as fd

PORT = int(os.environ.get("FINANCE_DASHBOARD_PORT", "9142"))
HOST = os.environ.get("FINANCE_DASHBOARD_HOST", "0.0.0.0")
REFRESH = int(os.environ.get("FINANCE_REFRESH_SECONDS", "600"))
WINDOWS = (7, 30, 90, 0)  # 0 = everything the sources still have
WINDOW_LABEL = {7: "7 j", 30: "30 j", 90: "90 j", 0: "tout"}
# The rent is a single monthly hit: kept out of every rhythm figure.
RENT = "Logement"

DOW_FR = ("lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche")
DOW_SHORT = ("lun", "mar", "mer", "jeu", "ven", "sam", "dim")
MONTH_FR = ("janvier", "février", "mars", "avril", "mai", "juin", "juillet",
            "août", "septembre", "octobre", "novembre", "décembre")

# Semantic accents, on top of the per-category colours.
C = {
    "good": "#a6e3a1",
    "bad": "#f38ba8",
    "today": "#fab387",
    "week": "#89b4fa",
    "month": "#b4befe",
    "pace": "#cba6f7",
    "rent": "#eba0ac",
    "wise": "#94e2d5",
    "chase": "#f9e2af",
    "muted": "#6c7086",
}


# ---------------------------------------------------------------- formatting
def fmt(n, dec=0):
    """French amount: narrow no-break space as thousands separator."""
    try:
        v = float(n)
    except (TypeError, ValueError):
        return "?"
    s = f"{v:,.{dec}f}"
    return s.replace(",", "\u202f").replace(".", ",")


def eur(n, dec=0):
    return f"{fmt(n, dec)} €"


def pct(a, b):
    try:
        if not b:
            return None
        return 100.0 * (a - b) / b
    except (TypeError, ValueError):
        return None


def share_txt(share):
    """A 2 € category is not 0 %: it is below one percent."""
    if 0 < share < 0.5:
        return "<1 %"
    return f"{share:.0f} %"


def frdate(d):
    d = str(d or "")
    return f"{d[8:10]}/{d[5:7]}" if len(d) >= 10 else d


def esc(s):
    return html.escape(str(s if s is not None else ""))


def human_delay(seconds):
    if seconds is None or seconds == float("inf"):
        return "jamais"
    seconds = int(seconds)
    if seconds < 60:
        return f"il y a {seconds} s"
    if seconds < 3600:
        return f"il y a {seconds // 60} min"
    if seconds < 86400:
        return f"il y a {seconds // 3600} h"
    return f"il y a {seconds // 86400} j"


def nice_max(v):
    """Smallest readable ceiling above v: no 4 000 axis for a 2 400 curve."""
    v = max(float(v or 0), 1.0) * 1.06
    for step in (5, 10, 20, 25, 50, 75, 100, 150, 200, 250, 300, 400, 500,
                 750, 1000, 1250, 1500, 2000, 2500, 3000, 4000, 5000, 7500,
                 10000, 15000, 20000):
        if v <= step:
            return float(step)
    return float(int(v / 10000 + 1) * 10000)


# ---------------------------------------------------------------- aggregation
def month_bounds(day):
    first = day.replace(day=1)
    nxt = (first + dt.timedelta(days=32)).replace(day=1)
    return first, nxt - dt.timedelta(days=1)


def compute(ds, window=30):
    """Every number the page shows, relative to the LOCAL date of the request.

    Two scopes, never mixed:
    - the *rhythm* (7 j, 30 j, mois, courbes, barres, catégories) counts card
      and direct spending minus the rent, which lands once a month and crushes
      every comparison;
    - the rent is its own total, surfaced by its own KPI.
    Person-to-person transfers are counted separately and excluded throughout.
    """
    today = dt.date.today()
    stamp = today.isoformat()
    all_rows = [
        r
        for r in (ds.get("rows") or [])
        if r.get("eur") is not None and str(r.get("day")) <= stamp
    ]
    excluded = [r for r in all_rows if r.get("cat") in fd.NON_SPEND]
    rent_rows = [r for r in all_rows if r.get("cat") == RENT]
    rhythm = [
        r for r in all_rows if r.get("cat") not in fd.NON_SPEND and r.get("cat") != RENT
    ]

    def sel(start, end):
        a, b = start.isoformat(), end.isoformat()
        return [r for r in rhythm if a <= r["day"] <= b]

    def rent_sel(start, end):
        a, b = start.isoformat(), end.isoformat()
        return [r for r in rent_rows if a <= r["day"] <= b]

    def total(rows):
        return sum(r["eur"] for r in rows)

    def by_cat(rows):
        acc = {}
        for r in rows:
            acc[r["cat"]] = acc.get(r["cat"], 0.0) + r["eur"]
        return acc

    d1 = dt.timedelta(days=1)
    # Never promise a window deeper than the data: Wise keeps ~1 year of
    # activities, the SimpleFIN bridge 90 days and the Chase card far less.
    coverage = ds.get("coverage") or {}
    cov_days = [
        (today - dt.date.fromisoformat(v)).days + 1
        for v in coverage.values()
        if v
    ]
    max_days = max(cov_days) if cov_days else 30
    window = max_days if window <= 0 else min(window, max_days)
    window = max(window, 7)
    w_start = today - dt.timedelta(days=window - 1)
    w_prev_end = w_start - d1
    w_prev_start = w_prev_end - dt.timedelta(days=window - 1)

    month_first, month_last = month_bounds(today)
    prev_month_last = month_first - d1
    prev_month_first = prev_month_last.replace(day=1)
    prev_mtd_end = prev_month_first.replace(day=min(today.day, prev_month_last.day))

    today_rows = sel(today, today)
    week_rows = sel(today - dt.timedelta(days=6), today)
    prev_week_rows = sel(today - dt.timedelta(days=13), today - dt.timedelta(days=7))
    month_rows = sel(today - dt.timedelta(days=29), today)
    prev_month_rows = sel(today - dt.timedelta(days=59), today - dt.timedelta(days=30))
    mtd_rows = sel(month_first, today)
    prev_mtd_rows = sel(prev_month_first, prev_mtd_end)
    win_rows = sel(w_start, today)
    win_prev_rows = sel(w_prev_start, w_prev_end)

    rent_cat = "Logement"
    rent_mtd = total(rent_sel(month_first, today))
    rent_30 = total(rent_sel(today - dt.timedelta(days=29), today))
    rent_window = total(rent_sel(w_start, today))

    days_in_month = month_last.day
    day_of_month = today.day
    mtd_total = total(mtd_rows)
    # Pace projection: the rent is a single monthly hit, so projecting it
    # linearly would invent three rents by the 31st.
    pace = (mtd_total / day_of_month) * days_in_month if day_of_month else 0.0

    # ---- daily series of the selected window
    daily = []
    day = w_start
    while day <= today:
        iso = day.isoformat()
        per = {}
        for r in win_rows:
            if r["day"] == iso:
                per[r["cat"]] = per.get(r["cat"], 0.0) + r["eur"]
        daily.append({"date": iso, "eur": sum(per.values()), "cats": per})
        day += d1

    # ---- month cumulative, current + previous, and the rest of the month
    curve_cur, curve_prev, acc_cur = [], [], 0.0
    prev_by_day = {}
    for r in sel(prev_month_first, prev_month_last):
        prev_by_day[r["day"]] = prev_by_day.get(r["day"], 0.0) + r["eur"]
    cur_by_day = {}
    for r in mtd_rows:
        cur_by_day[r["day"]] = cur_by_day.get(r["day"], 0.0) + r["eur"]
    for i in range(days_in_month):
        d = month_first + dt.timedelta(days=i)
        if d > today:
            break
        acc_cur += cur_by_day.get(d.isoformat(), 0.0)
        curve_cur.append({"day": i + 1, "cum": round(acc_cur, 2)})
    acc_prev = 0.0
    for i in range(prev_month_last.day):
        acc_prev += prev_by_day.get((prev_month_first + dt.timedelta(days=i)).isoformat(), 0.0)
        curve_prev.append({"day": i + 1, "cum": round(acc_prev, 2)})
    curve_proj = [curve_cur[-1]] if curve_cur else []
    if curve_cur:
        for d in range(day_of_month + 1, days_in_month + 1):
            curve_proj.append({"day": d, "cum": round(pace, 2)})

    # ---- categories: window, previous window, and per-category trend
    win_cats, prev_cats = by_cat(win_rows), by_cat(win_prev_rows)
    win_total = total(win_rows) or 1.0
    names = sorted(win_cats, key=lambda k: -win_cats[k])
    cats = []
    for i, name in enumerate(names):
        v = win_cats[name]
        pv = prev_cats.get(name, 0.0)
        cats.append(
            {
                "name": name,
                "eur": round(v, 2),
                "share": 100.0 * v / win_total,
                "n": sum(1 for r in win_rows if r["cat"] == name),
                "color": fd.color_of(name, i),
                "prev": round(pv, 2),
                "delta": pct(v, pv),
                "per_month": round(v * 30.4 / max(window, 1), 2),
            }
        )

    # ---- merchants, big tickets
    merch = {}
    for r in win_rows:
        key = (r["name"], r["cat"])
        row = merch.setdefault(key, {"eur": 0.0, "n": 0})
        row["eur"] += r["eur"]
        row["n"] += 1
    merchants = sorted(
        (
            {
                "name": k[0],
                "cat": k[1],
                "eur": round(v["eur"], 2),
                "n": v["n"],
                "color": fd.color_of(k[1]),
            }
            for k, v in merch.items()
        ),
        key=lambda x: -x["eur"],
    )[:10]
    big = sorted(win_rows, key=lambda r: -r["eur"])[:8]

    # ---- recurring: a merchant seen in at least two distinct months
    seen = {}
    for r in rhythm:
        rec = seen.setdefault(r["name"], {"months": set(), "eur": 0.0, "n": 0, "cat": r["cat"]})
        rec["months"].add(r["day"][:7])
        rec["eur"] += r["eur"]
        rec["n"] += 1
    recurring = [
        {
            "name": k,
            "months": len(v["months"]),
            "per_month": round(v["eur"] / len(v["months"]), 2),
            "n": v["n"],
            "cat": v["cat"],
            "color": fd.color_of(v["cat"]),
        }
        for k, v in seen.items()
        if len(v["months"]) >= 2 and v["n"] >= 2 and v["cat"] not in ("Cash", "Frais")
    ]
    recurring.sort(key=lambda x: -x["per_month"])

    # ---- weekday profile over the window (average spent on that weekday)
    buckets = {i: [0.0, 0] for i in range(7)}
    for row in daily:
        d = dt.date.fromisoformat(row["date"])
        buckets[d.weekday()][0] += row["eur"]
        buckets[d.weekday()][1] += 1
    weekday = [
        {
            "dow": i,
            "label": DOW_SHORT[i],
            "avg": round(buckets[i][0] / buckets[i][1], 2) if buckets[i][1] else 0.0,
            "n": buckets[i][1],
        }
        for i in range(7)
    ]

    # ---- balance cards
    wise = [b for b in (ds.get("balances") or []) if b.get("amount")]
    wise_eur = next((b for b in wise if b.get("currency") == "EUR"), {})
    accounts = []
    for a in ds.get("accounts") or []:
        rows_acc = [r for r in win_rows if r["account"] == a.get("name")]
        accounts.append(
            {
                "name": a.get("name"),
                "balance": a.get("balance"),
                "currency": a.get("currency"),
                "debits": round(sum(r["eur"] for r in rows_acc), 2),
                "n": len(rows_acc),
                "since": (ds.get("coverage") or {}).get(a.get("name")),
            }
        )

    today_count = len(today_rows)
    last_tx = sorted(all_rows, key=lambda r: (r["day"], r.get("ts") or 0), reverse=True)[:14]

    return {
        "generated_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "today": today.isoformat(),
        "window": window,
        "max_days": max_days,
        "currency": "EUR",
        "excluded_eur": round(total(excluded), 2),
        "totals": {
            "today": round(total(today_rows), 2),
            "today_n": today_count,
            "d7": round(total(week_rows), 2),
            "prev7": round(total(prev_week_rows), 2),
            "d30": round(total(month_rows), 2),
            "prev30": round(total(prev_month_rows), 2),
            "count_30": len(month_rows),
            "mtd": round(total(mtd_rows), 2),
            "prev_mtd": round(total(prev_mtd_rows), 2),
            "rent_mtd": round(rent_mtd, 2),
            "rent_30": round(rent_30, 2),
            "rent_window": round(rent_window, 2),
            "pace": round(pace, 2),
            "day_of_month": day_of_month,
            "days_in_month": days_in_month,
            "days_left": days_in_month - day_of_month,
            "per_day_7": round(total(week_rows) / 7.0, 2),
            "per_day_30": round(total(month_rows) / 30.0, 2),
            "avg_ticket_30": round(total(month_rows) / max(len(month_rows), 1), 2),
            "peak": max(daily, key=lambda d: d["eur"]) if daily else {"date": "", "eur": 0},
            "win_total": round(total(win_rows), 2),
            "win_prev": round(total(win_prev_rows), 2),
            "win_n": len(win_rows),
        },
        "daily": daily,
        "cats": cats,
        "merchants": merchants,
        "big": big,
        "recurring": recurring,
        "weekday": weekday,
        "curve": {"current": curve_cur, "previous": curve_prev, "proj": curve_proj},
        "balances": {"wise": wise, "wise_eur": wise_eur, "accounts": accounts},
        "last": last_tx,
        "coverage": ds.get("coverage") or {},
        "freshness": {
            "fetched_at": ds.get("fetched_at", ""),
            "errors": ds.get("errors") or [],
        },
    }


# ---------------------------------------------------------------- SVG charts
def spark(values, color, w=148, h=34):
    """Mini daily bars inside a KPI card, same colour as the card."""
    if not values:
        return ""
    vmax = max(max(values), 1e-9)
    step = w / len(values)
    bw = max(1.2, step * 0.62)
    out = [f'<svg class="spark" viewBox="0 0 {w} {h}" preserveAspectRatio="none">']
    for i, v in enumerate(values):
        bh = max(h * (v / vmax), 0.8 if v else 0.0)
        out.append(
            f'<rect x="{i * step:.2f}" y="{h - bh:.2f}" width="{bw:.2f}" '
            f'height="{bh:.2f}" rx="{min(1.4, bw / 2):.2f}" fill="{color}" '
            f'opacity="{0.45 + 0.55 * (i + 1) / len(values):.2f}"/>'
        )
    out.append("</svg>")
    return "".join(out)


def stacked_bars(daily, order, w=940, h=250):
    """One bar per day, split by category colour: the rhythm at a glance."""
    if not daily:
        return '<p class="empty">pas encore de données</p>'
    pad_l, pad_r, pad_t, pad_b = 62, 14, 16, 30
    pw, ph = w - pad_l - pad_r, h - pad_t - pad_b
    totals = [d["eur"] for d in daily]
    vmax = nice_max(max(totals + [1.0]))
    step = pw / len(daily)
    bw = max(1.6, step * 0.68)
    out = [
        f'<svg viewBox="0 0 {w} {h}" role="img" aria-label="Dépenses par jour">',
        f'<defs><linearGradient id="barfade" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0%" stop-color="#cdd6f4" stop-opacity="0.16"/>'
        f'<stop offset="100%" stop-color="#cdd6f4" stop-opacity="0"/></linearGradient></defs>',
        f'<line x1="{pad_l}" y1="{pad_t + ph}" x2="{pad_l + pw}" y2="{pad_t + ph}" stroke="#45475a"/>',
    ]
    for frac in (0.5, 1.0):
        y = pad_t + ph - ph * frac
        out.append(
            f'<line x1="{pad_l}" y1="{y:.1f}" x2="{pad_l + pw}" y2="{y:.1f}" '
            f'stroke="#313244" stroke-dasharray="3 5"/>'
        )
        out.append(
            f'<text x="{pad_l - 8}" y="{y + 4:.1f}" text-anchor="end" class="axis">{eur(vmax * frac)}</text>'
        )
    for i, d in enumerate(daily):
        x = pad_l + i * step + (step - bw) / 2
        y = pad_t + ph
        parts = []
        for name in order:
            v = d["cats"].get(name)
            if not v:
                continue
            bh = ph * (v / vmax)
            y -= bh
            parts.append(
                f'<rect x="{x:.2f}" y="{y:.2f}" width="{bw:.2f}" height="{bh:.2f}" '
                f'fill="{fd.color_of(name)}" opacity="0.92"/>'
            )
        tip = f'{frdate(d["date"])} · {eur(d["eur"], 2)}'
        if parts:
            out.append(f'<g><title>{esc(tip)}</title>{"".join(parts)}</g>')
        # Keep the axis readable: never two labels within two bars of each
        # other, and let the last day win (it is the one marc looks for).
        every = 1 if len(daily) <= 10 else max(2, len(daily) // 7)
        if i == len(daily) - 1 or (i % every == 0 and (len(daily) - 1 - i) >= 2):
            out.append(
                f'<text x="{x + bw / 2:.1f}" y="{pad_t + ph + 19}" text-anchor="middle" '
                f'class="axis">{frdate(d["date"])}</text>'
            )
    # 7-day trailing mean: the only line that makes a spike readable.
    avg, pts = [], []
    for i in range(len(daily)):
        chunk = daily[max(0, i - 6): i + 1]
        avg.append(sum(d["eur"] for d in chunk) / len(chunk))
    for i, v in enumerate(avg):
        pts.append(f"{pad_l + i * step + step / 2:.1f},{pad_t + ph - ph * (v / vmax):.1f}")
    out.append(
        f'<polyline points="{" ".join(pts)}" fill="none" stroke="#cdd6f4" stroke-width="2" '
        f'stroke-opacity="0.75" stroke-linejoin="round"/>' 
    )
    out.append("</svg>")
    return "".join(out)


def curve_chart(curve, days_in_month, today_day=0):
    cur = curve.get("current") or []
    prev = curve.get("previous") or []
    proj = curve.get("proj") or []
    if not cur:
        return '<p class="empty">pas encore de dépense ce mois-ci</p>'
    w, h = 560, 250
    pad_l, pad_r, pad_t, pad_b = 58, 16, 18, 30
    pw, ph = w - pad_l - pad_r, h - pad_t - pad_b
    vmax = nice_max(max([p["cum"] for p in cur + prev + proj] + [1.0]))
    px = lambda d: pad_l + pw * ((d - 1) / max(days_in_month - 1, 1))  # noqa: E731
    py = lambda v: pad_t + ph - ph * min(v / vmax, 1.06)  # noqa: E731

    def path(series):
        return " ".join(f"{px(p['day']):.1f},{py(p['cum']):.1f}" for p in series)

    out = [
        f'<svg viewBox="0 0 {w} {h}" role="img" aria-label="Cumul du mois">',
        '<defs><linearGradient id="fillcur" x1="0" y1="0" x2="0" y2="1">'
        '<stop offset="0%" stop-color="#b4befe" stop-opacity="0.42"/>'
        '<stop offset="100%" stop-color="#b4befe" stop-opacity="0.02"/></linearGradient></defs>',
        f'<line x1="{pad_l}" y1="{pad_t + ph}" x2="{pad_l + pw}" y2="{pad_t + ph}" stroke="#45475a"/>',
    ]
    for frac in (0.25, 0.5, 0.75, 1.0):
        y = pad_t + ph - ph * frac
        out.append(
            f'<line x1="{pad_l}" y1="{y:.1f}" x2="{pad_l + pw}" y2="{y:.1f}" '
            f'stroke="#313244" stroke-dasharray="3 5"/>'
        )
        out.append(
            f'<text x="{pad_l - 8}" y="{y + 4:.1f}" text-anchor="end" class="axis">{eur(vmax * frac)}</text>'
        )
    out.append(
        f'<polygon points="{pad_l},{pad_t + ph} {path(cur)} {px(cur[-1]["day"]):.1f},{pad_t + ph}" fill="url(#fillcur)"/>'
    )
    out.append(f'<polyline points="{path(prev)}" fill="none" stroke="#a6adc8" stroke-width="1.8" stroke-opacity="0.9"/>')
    if len(proj) > 1:
        out.append(
            f'<polyline points="{path(proj)}" fill="none" stroke="#cba6f7" stroke-width="2.2" '
            f'stroke-dasharray="3 4"/>'
        )
        pe = proj[-1]
        out.append(
            f'<text x="{px(pe["day"]):.1f}" y="{py(pe["cum"]) - 7:.1f}" text-anchor="end" '
            f'class="lbl-proj">projection {eur(pe["cum"])}</text>'
        )
    out.append(f'<polyline points="{path(cur)}" fill="none" stroke="#89b4fa" stroke-width="2.8" stroke-linejoin="round"/>')
    for p in cur:
        out.append(
            f'<circle cx="{px(p["day"]):.1f}" cy="{py(p["cum"]):.1f}" r="2.6" fill="#89b4fa">'
            f'<title>jour {p["day"]} : {eur(p["cum"], 2)}</title></circle>'
        )
    # Annotate the two ends: a curve without its final value is just decoration.
    last = cur[-1]
    lx, ly = px(last["day"]), py(last["cum"])
    anchor = "start" if lx < pad_l + pw * 0.55 else "end"
    dx = 6 if anchor == "start" else -6
    out.append(
        f'<text x="{lx + dx:.1f}" y="{ly - 8:.1f}" text-anchor="{anchor}" class="lbl-cur">'
        f'{eur(last["cum"])}</text>'
    )
    if prev:
        pe = prev[-1]
        out.append(
            f'<text x="{px(pe["day"]) - 2:.1f}" y="{py(pe["cum"]) + 15:.1f}" '
            f'text-anchor="end" class="lbl-prev">mois dernier {eur(pe["cum"])}</text>'
        )
    if today_day:
        tx = px(today_day)
        out.append(
            f'<line x1="{tx:.1f}" y1="{pad_t}" x2="{tx:.1f}" y2="{pad_t + ph}" '
            f'stroke="#fab387" stroke-width="1" stroke-dasharray="2 4" stroke-opacity="0.7"/>'
        )
        out.append(
            f'<text x="{tx + 5:.1f}" y="{pad_t + ph - 7:.1f}" text-anchor="start" '
            f'class="lbl-today">aujourd\'hui</text>'
        )
    for day in (1, 10, 20, 28):
        if day <= days_in_month:
            out.append(
                f'<text x="{px(day):.1f}" y="{pad_t + ph + 19}" text-anchor="middle" class="axis">{day}</text>'
            )
    out.append("</svg>")
    return "".join(out)


def donut(cats, size=250):
    if not cats:
        return '<p class="empty">pas encore de données</p>'
    total = sum(c["eur"] for c in cats) or 1.0
    r = size / 2 - 24
    cx = cy = size / 2
    width = 24
    multi = sum(1 for c in cats if c["eur"] > 0) > 1
    out = [f'<svg viewBox="0 0 {size} {size}" class="donut" role="img" aria-label="Répartition">']
    angle = 0.0
    for c in cats:
        share = max(0.0, c["eur"]) / total
        sweep = 360.0 * share
        if sweep <= 0:
            continue
        gap = min(1.6, sweep * 0.15) if multi else 0.0
        a0 = math.radians(angle + gap / 2)
        a1 = math.radians(angle + sweep - gap / 2)
        if a1 <= a0:
            a1 = a0 + 0.01
        x0, y0 = cx + r * math.sin(a0), cy - r * math.cos(a0)
        x1, y1 = cx + r * math.sin(a1), cy - r * math.cos(a1)
        large = 1 if (a1 - a0) > math.pi else 0
        if not multi:
            out.append(
                f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="none" stroke="{c["color"]}" '
                f'stroke-width="{width}"><title>{esc(c["name"])} : {eur(c["eur"])}</title></circle>'
            )
        else:
            out.append(
                f'<path d="M {x0:.2f} {y0:.2f} A {r} {r} 0 {large} 1 {x1:.2f} {y1:.2f}" '
                f'fill="none" stroke="{c["color"]}" stroke-width="{width}" stroke-linecap="butt">'
                f'<title>{esc(c["name"])} : {eur(c["eur"])} ({c["share"]:.0f} %)</title></path>'
            )
        angle += sweep
    out.append(
        f'<text x="{cx}" y="{cy - 4}" text-anchor="middle" class="donut-val">{eur(total)}</text>'
    )
    out.append(
        f'<text x="{cx}" y="{cy + 16}" text-anchor="middle" class="donut-sub">{len(cats)} catégories</text>'
    )
    out.append("</svg>")
    return "".join(out)


def weekday_chart(weekday):
    w, h = 360, 190
    pad_l, pad_b, pad_t = 14, 26, 14
    pw, ph = w - pad_l - 8, h - pad_t - pad_b
    vmax = nice_max(max([d["avg"] for d in weekday] + [1.0]))
    step = pw / 7
    bw = step * 0.58
    ramps = ["#94e2d5", "#89b4fa", "#b4befe", "#cba6f7", "#f5c2e7", "#fab387", "#f38ba8"]
    out = [f'<svg viewBox="0 0 {w} {h}" role="img" aria-label="Profil hebdomadaire">']
    for i, d in enumerate(weekday):
        bh = ph * (d["avg"] / vmax)
        x = pad_l + i * step + (step - bw) / 2
        y = pad_t + ph - bh
        out.append(
            f'<rect x="{x:.1f}" y="{y:.1f}" width="{bw:.1f}" height="{max(bh, 1):.1f}" rx="3" '
            f'fill="{ramps[i]}" opacity="0.9"><title>{DOW_FR[i]} : moyenne {eur(d["avg"], 2)}</title></rect>'
        )
        out.append(
            f'<text x="{x + bw / 2:.1f}" y="{pad_t + ph + 17}" text-anchor="middle" class="axis">{d["label"]}</text>'
        )
        out.append(
            f'<text x="{x + bw / 2:.1f}" y="{y - 5:.1f}" text-anchor="middle" class="axis small">{fmt(d["avg"])}</text>'
        )
    out.append(f'<line x1="{pad_l}" y1="{pad_t + ph}" x2="{pad_l + pw}" y2="{pad_t + ph}" stroke="#45475a"/>')
    out.append("</svg>")
    return "".join(out)


# ---------------------------------------------------------------- page blocks
def delta_chip(value, invert=True):
    """Coloured ▲/▼ chip. invert=True: spending up is bad."""
    if value is None:
        return '<span class="chip mute">n/a</span>'
    up = value > 0
    good = (not up) if invert else up
    color = C["good"] if good else C["bad"]
    arrow = "▲" if up else "▼"
    return f'<span class="chip" style="color:{color};border-color:{color}55">{arrow} {abs(value):.0f} %</span>'


def kpi(label, value, sub, color, values=None, cls=""):
    sp = spark(values, color) if values else ""
    return (
        f'<div class="kpi {cls}" style="--c:{color}">'
        f'<div class="kpi-top"><span class="kpi-label">{label}</span></div>'
        f'<div class="kpi-value">{value}</div>'
        f'<div class="kpi-sub">{sub}</div>'
        f'{sp}</div>'
    )


def render(p, stale_note=""):
    t = p["totals"]
    daily = p["daily"]
    month_start = p["today"][:8] + "01"
    d7_values = [d["eur"] for d in daily][-14:]
    d30_values = [d["eur"] for d in daily][-30:]
    mtd_values = [d["eur"] for d in daily if d["date"] >= month_start]

    delta7 = pct(t["d7"], t["prev7"])
    delta30 = pct(t["d30"], t["prev30"])
    delta_mtd = pct(t["mtd"], t["prev_mtd"])
    delta_win = pct(t["win_total"], t["win_prev"])

    # KPI row -----------------------------------------------------------
    kpis = [
        kpi("Aujourd'hui", eur(t["today"], 2),
            f'{t["today_n"]} opération(s) · moy. 7 j {eur(t["per_day_7"], 2)}',
            C["today"], d7_values, "accent-today"),
        kpi("7 jours", eur(t["d7"]),
            f'{delta_chip(delta7)} vs {eur(t["prev7"])}', C["week"], d7_values),
        kpi("30 jours · hors loyer", eur(t["d30"]),
            f'{delta_chip(delta30)} vs {eur(t["prev30"])} · {t["count_30"]} op.',
            C["month"], d30_values),
        kpi("Mois en cours · hors loyer", eur(t["mtd"]),
            f'{delta_chip(delta_mtd)} · rythme {eur(t["pace"])}',
            C["pace"], mtd_values),
        kpi("Loyer ce mois", eur(t["rent_mtd"]),
            f'{eur(t["rent_30"])} sur 30 j · {t["days_left"]} j restants', C["rent"]),
        kpi("Wise", eur((p["balances"]["wise_eur"] or {}).get("amount"), 2),
            f'réservé {eur((p["balances"]["wise_eur"] or {}).get("reserved"), 2)}',
            C["wise"]),
    ]
    # The Chase balances live in their own card below: putting them here made a
    # second KPI row with four empty slots on a wide screen.

    # category order for the stacked bars: biggest on the bottom
    order = [c["name"] for c in p["cats"]]
    legend = "".join(
        f'<span class="lg"><i style="background:{c["color"]}"></i>{esc(c["name"])} '
        f'<b>{eur(c["eur"])}</b></span>'
        for c in p["cats"][:9]
    )

    cat_rows = []
    for c in p["cats"]:
        # The trend rides on the second line instead of its own column: a
        # dedicated column was clipping the chip on a narrow card.
        trend = ""
        if c["delta"] is not None:
            trend_color = C["good"] if c["delta"] < 0 else C["bad"]
            arrow = "▲" if c["delta"] > 0 else "▼"
            trend = (
                f' <span style="color:{trend_color}">'
                f'{arrow}{abs(c["delta"]):.0f} %</span>'
            )
        cat_rows.append(
            f'<div class="cat"><span class="dot" style="background:{c["color"]}"></span>'
            f'<span class="cat-name">{esc(c["name"])}</span>'
            f'<span class="cat-track"><i style="width:{max(2, c["share"]):.1f}%;background:{c["color"]}"></i></span>'
            f'<span class="cat-num"><b>{eur(c["eur"])}</b>'
            f'<em>{share_txt(c["share"])} · {c["n"]} op.{trend}</em></span></div>'
        )

    merch_rows = []
    mmax = max([m["eur"] for m in p["merchants"]] + [1.0])
    for m in p["merchants"]:
        merch_rows.append(
            f'<li><span class="dot" style="background:{m["color"]}"></span>'
            f'<span class="nm">{esc(m["name"])}</span>'
            f'<span class="mtrack"><i style="width:{100 * m["eur"] / mmax:.1f}%;'
            f'background:{m["color"]}"></i></span>'
            f'<b>{eur(m["eur"])}</b><em>{m["n"]}×</em></li>'
        )

    big_rows = "".join(
        f'<li><span class="dot" style="background:{fd.color_of(r["cat"])}"></span>'
        f'<span class="when">{frdate(r["day"])}</span>'
        f'<span class="nm">{esc(r["name"])}</span>'
        f'<b>{eur(r["eur"], 2)}</b></li>'
        for r in p["big"]
    )

    rec_rows = "".join(
        f'<li><span class="dot" style="background:{r["color"]}"></span>'
        f'<span class="nm">{esc(r["name"])}</span>'
        f'<span class="muted">sur {r["months"]} mois</span><b>{eur(r["per_month"], 2)}/mois</b></li>'
        for r in p["recurring"][:8]
    ) or '<li class="muted">aucun marchand récurrent sur 2 mois</li>'

    last_rows = "".join(
        f'<li><span class="dot" style="background:{fd.color_of(r["cat"])}"></span>'
        f'<span class="when">{frdate(r["day"])}</span>'
        f'<span class="nm">{esc(r["name"])}</span>'
        f'<span class="tag">{esc(r["cat"])}</span>'
        f'<span class="src {"wise" if r["source"] == "wise" else "chase"}">{esc(r["source"])}</span>'
        f'<b>{eur(r["eur"], 2)}</b></li>'
        for r in p["last"]
    )

    acc_cards = "".join(
        f'<div class="acc" style="--c:{C["chase"]}">'
        f'<div class="acc-name">{esc(a["name"])}</div>'
        f'<div class="acc-bal">{fmt(a["balance"], 2)} <span class="unit">{esc(a["currency"])}</span></div>'
        f'<div class="acc-sub">débits {p["window"]} j : <b>{eur(a["debits"])}</b> · {a["n"]} op.'
        f'{" · depuis " + frdate(a["since"]) if a["since"] else ""}</div></div>'
        for a in p["balances"]["accounts"]
    )

    coverage = " · ".join(
        f'{esc(k)} depuis {frdate(v)}' for k, v in (p["coverage"] or {}).items()
    )

    def seg_on(w):
        if w == 0:
            return p["window"] == p["max_days"]
        return w == p["window"]

    seg = "".join(
        f'<a class="{"on" if seg_on(w) else ""}" href="/?w={w}">{WINDOW_LABEL[w]}</a>'
        for w in WINDOWS
    )

    errors = p["freshness"]["errors"]
    banner = ""
    if errors or stale_note:
        items = "".join(f"<li>{esc(e)}</li>" for e in errors)
        banner = (
            f'<div class="banner"><b>Données partielles</b>{stale_note}'
            f'<ul>{items}</ul></div>'
        )

    peak = t["peak"]
    if t["mtd"] <= 0:
        curve_note = (
            f'Rien encore ce mois-ci hors loyer (le {MONTH_FR[dt.date.today().month - 1]} '
            f'vient de commencer) · le mois dernier est en gris. Loyer : '
            f'{eur(t["rent_mtd"])} ce mois-ci.'
        )
    else:
        curve_note = (
            f'Hors loyer · projection {eur(t["pace"])} à la fin du mois · '
            f'loyer {eur(t["rent_mtd"])} compté une seule fois.'
        )
    if p["window"] >= 28:
        weekday_note = (
            f'Moyenne par jour de la semaine sur {p["window"]} jours, loyer exclu.'
        )
    else:
        weekday_note = (
            f'Dépense de chaque jour de la semaine sur {p["window"]} jours '
            f'(fenêtre courte : une seule occurrence par jour), loyer exclu.'
        )
    return f"""<!doctype html>
<html lang="fr"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="180">
<title>Finances · {esc(MONTH_FR[dt.date.today().month - 1])} {dt.date.today().year}</title>
<style>{CSS}</style></head>
<body><main class="wrap">
<header>
  <div>
    <h1>Finances <span class="accent">· rythme</span></h1>
    <p class="sub">Wise + Chase · fenêtres glissantes relatives à aujourd'hui
    ({esc(p["generated_at"][11:16])}) · taux du {frdate(p["today"])}</p>
  </div>
  <nav class="seg">{seg}</nav>
</header>
{banner}

<section class="kpis">{''.join(kpis)}</section>

<section class="card">
  <div class="card-head">
    <h2><span class="bar" style="background:{C["month"]}"></span>Rythme quotidien · {p["window"]} jours</h2>
    <div class="legend">{legend}</div>
  </div>
  {stacked_bars(daily, order)}
  <p class="note">Barres empilées par catégorie · ligne claire = moyenne mobile 7 jours ·
  jour le plus cher : {frdate(peak["date"])} ({eur(peak["eur"], 2)}) ·
  {eur(t["per_day_30"], 2)}/jour sur 30 jours · loyer exclu du graphe.</p>
</section>

<section class="cols2">
  <div class="card">
    <div class="card-head">
      <h2><span class="bar" style="background:{C["pace"]}"></span>Cumul du mois</h2>
      <span class="chip" style="color:{C["today"]};border-color:{C["today"]}55">ce mois : {eur(t["mtd"])}</span>
      <div class="legend">
        <span class="lg"><i style="background:#b4befe"></i>ce mois</span>
        <span class="lg"><i style="background:#7f849c"></i>mois dernier</span>
        <span class="lg"><i class="dash" style="border-color:#cba6f7"></i>projection</span>
      </div>
    </div>
    {curve_chart(p["curve"], t["days_in_month"], t["day_of_month"])}
    <p class="note">{curve_note}</p>
    <h3><span class="bar" style="background:{C["today"]}"></span>Jour de la semaine</h3>
    {weekday_chart(p["weekday"])}
    <p class="note">{weekday_note}</p>
  </div>

  <div class="card">
    <h2><span class="bar" style="background:{C["week"]}"></span>Répartition · {p["window"]} jours hors loyer</h2>
    <div class="donut-wrap">
      {donut(p["cats"])}
      <div class="cats">{''.join(cat_rows)}</div>
    </div>
    <p class="note">Catégories = heuristique sur le nom du marchand (Wise + Chase),
    pas les catégories officielles de la banque.</p>
  </div>
</section>

<section class="cols3">
  <div class="card">
    <h2><span class="bar" style="background:{C["bad"]}"></span>Plus gros tickets · {p["window"]} j</h2>
    <ul class="list">{big_rows or '<li class="muted">rien sur la période</li>'}</ul>
  </div>
  <div class="card">
    <h2><span class="bar" style="background:{C["chase"]}"></span>Top marchands · {p["window"]} j</h2>
    <ul class="list merchants">{''.join(merch_rows) or '<li class="muted">rien sur la période</li>'}</ul>
  </div>
  <div class="card">
    <h2><span class="bar" style="background:{C["wise"]}"></span>Récurrents</h2>
    <ul class="list">{rec_rows}</ul>
  </div>
</section>

<section class="cols-side">
  <div class="card">
    <h2><span class="bar" style="background:{C["rent"]}"></span>Comptes Chase</h2>
    {acc_cards or '<p class="empty">SimpleFIN indisponible</p>'}
    <p class="note">Couverture : {esc(coverage)}</p>
  </div>
  <div class="card">
    <div class="card-head">
      <h2><span class="bar" style="background:{C["month"]}"></span>Dernières opérations</h2>
      <span class="muted">virements exclus : {eur(p["excluded_eur"], 2)}</span>
    </div>
    <ul class="list feed">{last_rows}</ul>
  </div>
</section>

<footer>
  <p>Wise (API, EUR au taux mid-market) + Chase (SimpleFIN, USD → EUR au taux du mois) ·
  rafraîchi {human_delay(0 if not p["freshness"]["fetched_at"] else
  (dt.datetime.now().astimezone() - dt.datetime.fromisoformat(p["freshness"]["fetched_at"])).total_seconds())}
  · recalculé à chaque chargement, fenêtres relatives à aujourd'hui.</p>
  <p class="muted">Fichier source : {esc(str(fd.DATASET))} · service finance-dashboard (tower).</p>
</footer>
</main></body></html>"""


CSS = """
:root{
  --base:#1e1e2e; --mantle:#181825; --crust:#11111b; --surface0:#313244;
  --surface1:#45475a; --surface2:#585b70; --overlay0:#6c7086; --overlay1:#7f849c;
  --subtext0:#a6adc8; --subtext1:#bac2de; --text:#cdd6f4;
  --lavender:#b4befe; --mauve:#cba6f7; --blue:#89b4fa; --sapphire:#74c7ec;
  --teal:#94e2d5; --green:#a6e3a1; --yellow:#f9e2af; --peach:#fab387;
  --maroon:#eba0ac; --red:#f38ba8; --pink:#f5c2e7;
}
*{box-sizing:border-box}
html,body{margin:0;padding:0}
body{background:
    radial-gradient(1200px 500px at 12% -8%, #2a2440 0%, transparent 60%),
    radial-gradient(900px 420px at 96% 0%, #1b2a3d 0%, transparent 55%),
    var(--base);
  color:var(--text);font:14.5px/1.55 ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;
  -webkit-font-smoothing:antialiased;min-height:100vh}
.wrap{max-width:1180px;margin:0 auto;padding:24px 20px 56px}
header{display:flex;justify-content:space-between;align-items:flex-end;gap:16px;
  flex-wrap:wrap;margin-bottom:18px}
h1{margin:0;font-size:26px;letter-spacing:-.3px;color:var(--text)}
h1 .accent{color:var(--lavender)}
.sub{margin:5px 0 0;color:var(--subtext0);font-size:12.5px}
.seg{display:inline-flex;border:1px solid var(--surface1);border-radius:9px;overflow:hidden}
.seg a{padding:6px 12px;font-size:12.5px;color:var(--subtext0);text-decoration:none}
.seg a+a{border-left:1px solid var(--surface1)}
.seg a:hover{color:var(--lavender)}
.seg a.on{background:var(--surface0);color:var(--lavender);font-weight:600}
.banner{border:1px solid var(--surface1);border-left:3px solid var(--yellow);
  background:var(--mantle);border-radius:9px;padding:9px 13px;margin-bottom:16px;
  color:var(--subtext1);font-size:12.5px}
.banner ul{margin:5px 0 0;padding-left:18px;color:var(--overlay1)}

.kpis{display:grid;grid-template-columns:repeat(auto-fit,minmax(178px,1fr));
  gap:12px;margin-bottom:16px}
.kpi{position:relative;overflow:hidden;background:var(--mantle);
  border:1px solid var(--surface0);border-radius:13px;padding:13px 15px 10px;
  background-image:radial-gradient(130% 110% at 100% 0%,
    color-mix(in srgb, var(--c) 16%, transparent) 0%, transparent 62%)}
.kpi::before{content:"";position:absolute;left:0;top:0;bottom:0;width:3px;
  background:var(--c);opacity:.85}
.kpi-top{display:flex;justify-content:space-between;align-items:center;gap:8px}
.kpi-label{font-size:11px;text-transform:uppercase;letter-spacing:.7px;color:var(--subtext0)}
.kpi-value{font-size:23px;font-weight:650;margin-top:5px;color:var(--c);
  font-variant-numeric:tabular-nums;letter-spacing:-.3px}
.kpi-sub{font-size:12px;color:var(--subtext0);margin-top:4px;min-height:18px;
  line-height:1.35;overflow-wrap:anywhere}
.kpi .unit{font-size:12px;color:var(--overlay0)}
.kpi .spark{display:block;width:100%;height:30px;margin-top:9px;opacity:.95}
.chip{display:inline-block;font-size:11px;padding:1px 6px;border-radius:99px;
  border:1px solid;font-variant-numeric:tabular-nums}
.chip.mute{color:var(--overlay0);border-color:var(--surface1)}

.card{background:var(--mantle);border:1px solid var(--surface0);border-radius:13px;
  padding:16px 18px 12px;margin-bottom:16px}
.card-head{display:flex;justify-content:space-between;align-items:baseline;
  gap:14px;flex-wrap:wrap}
h2{margin:0 0 12px;font-size:12px;font-weight:650;color:var(--subtext1);
  text-transform:uppercase;letter-spacing:.9px;display:flex;align-items:center;gap:8px}
h2 .bar,h3 .bar{display:inline-block;width:14px;height:4px;border-radius:2px}
h3{margin:18px 0 10px;font-size:11.5px;font-weight:650;color:var(--subtext0);
  text-transform:uppercase;letter-spacing:.9px;display:flex;align-items:center;gap:8px}
.legend{display:flex;gap:14px;flex-wrap:wrap;font-size:11.5px;color:var(--subtext0)}
.legend .lg{display:inline-flex;align-items:center;gap:5px;white-space:nowrap}
.legend .lg i{width:10px;height:10px;border-radius:3px;display:inline-block}
.legend .lg i.dash{background:none!important;border-top:2px dashed;border-radius:0;
  height:0;width:13px;vertical-align:3px}
.legend .lg b{color:var(--subtext1);font-weight:600;font-variant-numeric:tabular-nums}
.cols2{display:grid;grid-template-columns:1fr 1fr;gap:16px;align-items:start}
.cols-side{display:grid;grid-template-columns:330px minmax(0,1fr);gap:16px;align-items:start}
.cols3{display:grid;grid-template-columns:repeat(3,1fr);gap:16px;align-items:start}
svg{width:100%;height:auto;display:block}
.axis{fill:#a6adc8;font-size:11px;font-variant-numeric:tabular-nums}
.axis.small{font-size:9.5px;fill:#7f849c}

.donut-wrap{display:block}
.donut-wrap .donut{max-width:236px;margin:0 auto 10px}
.donut-val{fill:var(--text);font-size:21px;font-weight:650;
  font-variant-numeric:tabular-nums}
.donut-sub{fill:var(--overlay1);font-size:10.5px}
.lbl-cur{fill:#b4befe;font-size:11.5px;font-weight:600}
.lbl-prev{fill:#7f849c;font-size:10px}
.lbl-today{fill:#fab387;font-size:9.5px;letter-spacing:.4px}
.lbl-cur,.lbl-prev,.lbl-proj{paint-order:stroke;stroke:#181825;stroke-width:3.4;
  stroke-linejoin:round}
.lbl-proj{fill:#cba6f7;font-size:10.5px;font-weight:600}
.cats{display:flex;flex-direction:column;gap:2px;min-width:0}
.cat{display:grid;grid-template-columns:10px minmax(110px,1fr) 96px auto;
  align-items:center;gap:9px;padding:4px 0}
.cat .dot{width:9px;height:9px;border-radius:3px}
.cat-name{font-size:12.5px;color:var(--subtext1);overflow:hidden;
  text-overflow:ellipsis;white-space:nowrap}
.cat-track{background:var(--crust);border-radius:99px;height:7px;overflow:hidden}
.cat-track i{display:block;height:100%;border-radius:99px;min-width:3px}
.cat-num{display:flex;flex-direction:column;align-items:flex-end;
  font-variant-numeric:tabular-nums;line-height:1.25}
.cat-num b{font-size:12.5px;color:var(--text);font-weight:600}
.cat-num em{font-style:normal;font-size:10.5px;color:var(--overlay0)}
.cat-num em{white-space:nowrap}

.list{list-style:none;margin:0;padding:0}
.list li{display:flex;align-items:center;gap:8px;padding:6px 0;
  border-bottom:1px solid #24243a;font-size:12.5px;min-width:0}
.list li:last-child{border-bottom:0}
.list .dot{width:8px;height:8px;border-radius:3px;flex:none}
.list .nm{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;min-width:0}
.list .when{color:var(--overlay1);font-variant-numeric:tabular-nums;font-size:11.5px;flex:none}
.list b{color:var(--text);font-weight:600;font-variant-numeric:tabular-nums;flex:none}
.list em{font-style:normal;color:var(--overlay0);font-size:11px;flex:none;width:30px;text-align:right}
.mtrack{background:var(--crust);border-radius:99px;height:6px;width:70px;flex:none;overflow:hidden}
.mtrack i{display:block;height:100%;border-radius:99px;min-width:2px}
.tag{font-size:10px;color:var(--overlay1);border:1px solid var(--surface1);
  border-radius:99px;padding:1px 6px;flex:none}
.src{font-size:9.5px;text-transform:uppercase;letter-spacing:.5px;
  padding:1px 5px;border-radius:4px;flex:none}
.src.wise{background:#94e2d522;color:var(--teal)}
.src.chase{background:#f9e2af22;color:var(--yellow)}
.merchants li{padding:5px 0}
.acc{border:1px solid var(--surface1);border-left:3px solid var(--c);
  border-radius:10px;padding:10px 12px;margin-bottom:8px;background:var(--crust)}
.acc-name{font-size:11.5px;color:var(--subtext0);text-transform:uppercase;
  letter-spacing:.5px}
.acc-bal{font-size:19px;font-weight:650;color:var(--c);margin-top:3px;
  font-variant-numeric:tabular-nums}
.acc-sub{font-size:11.5px;color:var(--overlay1);margin-top:3px}
.acc-sub b{color:var(--subtext1)}
.unit{font-size:12px;color:var(--overlay0);font-weight:500}
.note{margin:9px 0 6px;color:#9399b2;font-size:11.5px}
.muted{color:var(--overlay1);font-size:12px}
.empty{color:var(--overlay0);padding:18px 0}
footer{margin-top:22px;color:var(--overlay0);font-size:11.5px}
footer p{margin:3px 0}
code{background:var(--crust);padding:1px 5px;border-radius:4px;font-size:11px}
@media(max-width:980px){
  .cols2,.cols3,.cols-side{grid-template-columns:1fr}
}
@media(max-width:640px){
  .wrap{padding:18px 14px 40px}
  h1{font-size:21px}
  .kpi-value{font-size:19px}
  .cat{grid-template-columns:10px 1fr auto}
  .cat-track,.cat-trend{display:none}
  .list .tag,.list em{display:none}
}
"""


# ---------------------------------------------------------------- serving
class Handler(BaseHTTPRequestHandler):
    server_version = "finance-dashboard/2.0"
    store: "fd.Store | None" = None  # injected in main()

    def _send(self, code, body, ctype="text/html; charset=utf-8"):
        raw = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):  # noqa: N802 - API BaseHTTPRequestHandler
        path, _, query = self.path.partition("?")
        if path == "/healthz":
            return self._send(200, "ok", "text/plain; charset=utf-8")
        store = self.store
        if store is None:
            return self._send(503, "starting", "text/plain; charset=utf-8")
        ds, error, _age = store.snapshot()
        if ds is None:
            msg = error or "aucune donnée"
            return self._send(
                503,
                f"<!doctype html><meta charset='utf-8'><title>Finances</title>"
                f"<style>{CSS}</style><main class='wrap'><h1>Finances</h1>"
                f"<p class='empty'>Aucune donnée pour l'instant : {esc(msg)}</p></main>",
            )
        window = 30
        for token in query.split("&"):
            if token.startswith("w="):
                try:
                    value = int(token[2:])
                except ValueError:
                    continue
                if value in WINDOWS:
                    window = value
        payload = compute(ds, window)
        if path == "/api/data":
            return self._send(
                200, json.dumps(payload, ensure_ascii=False, indent=1),
                "application/json; charset=utf-8",
            )
        if path == "/":
            stale = ""
            if error:
                stale = f" · dernier rafraîchissement en échec ({esc(error)})"
            try:
                return self._send(200, render(payload, stale))
            except Exception as e:  # noqa: BLE001 - the page must never 500 silently
                sys.stderr.write(f"render error: {e!r}\n")
                return self._send(500, f"<pre>render error: {esc(e)}</pre>")
        return self._send(404, "not found", "text/plain; charset=utf-8")

    def log_message(self, format, *args):  # noqa: A002, N802 - silence access logs
        return


def main():
    store = fd.Store(refresh_seconds=REFRESH)
    cached = store.load_cache()
    if cached is None:
        store.refresh(blocking=True)
    else:
        store.refresh()  # the cache answers immediately, the network catches up
    Handler.store = store
    srv = ThreadingHTTPServer((HOST, PORT), Handler)
    sys.stderr.write(
        f"finance-dashboard on http://{HOST}:{PORT} data={fd.DATASET} "
        f"refresh={REFRESH}s cached={'yes' if cached else 'no'}\n"
    )
    srv.serve_forever()


if __name__ == "__main__":
    main()
