#!/usr/bin/env python3
"""Weather label for marcbar: geolocate by public IP, then Open-Meteo.

Prints two lines: a short pill label, then a detail line for the
popover. Exits non-zero on any failure so marcbar keeps the last
known label. The IP position is cached 6 h in
~/.cache/marcbar/weather.json (Open-Meteo itself is keyless).
"""
import json
import os
import sys
import time
import urllib.request

UA = {"User-Agent": "hermes-research"}
CACHE = os.path.expanduser("~/.cache/marcbar/weather.json")
CACHE_TTL = 6 * 3600

CONDITIONS = {
    0: ("☀", "Dégagé"),
    1: ("🌤", "Plutôt dégagé"),
    2: ("⛅", "Partiellement nuageux"),
    3: ("☁", "Couvert"),
    45: ("🌫", "Brouillard"),
    48: ("🌫", "Brouillard givrant"),
    51: ("🌦", "Bruine légère"),
    53: ("🌦", "Bruine"),
    55: ("🌦", "Bruine dense"),
    56: ("🌦", "Bruine verglaçante"),
    57: ("🌦", "Bruine verglaçante"),
    61: ("🌧", "Pluie légère"),
    63: ("🌧", "Pluie"),
    65: ("🌧", "Pluie forte"),
    66: ("🌧", "Pluie verglaçante"),
    67: ("🌧", "Pluie verglaçante"),
    71: ("🌨", "Neige légère"),
    73: ("🌨", "Neige"),
    75: ("🌨", "Neige forte"),
    77: ("🌨", "Grains de neige"),
    80: ("🌦", "Averses légères"),
    81: ("🌧", "Averses"),
    82: ("🌧", "Averses fortes"),
    85: ("🌨", "Averses de neige"),
    86: ("🌨", "Averses de neige"),
    95: ("⛈", "Orage"),
    96: ("⛈", "Orage avec grêle"),
    99: ("⛈", "Orage avec grêle"),
}


def fetch_json(url):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=8) as resp:
        return json.load(resp)


def locate():
    try:
        with open(CACHE, encoding="utf-8") as fh:
            cached = json.load(fh)
        if time.time() - cached.get("ts", 0) < CACHE_TTL:
            return cached["lat"], cached["lon"], cached.get("city", "")
    except Exception:
        pass
    data = fetch_json("https://ipapi.co/json/")
    lat = float(data["latitude"])
    lon = float(data["longitude"])
    city = str(data.get("city", ""))
    try:
        os.makedirs(os.path.dirname(CACHE), exist_ok=True)
        with open(CACHE, "w", encoding="utf-8") as fh:
            json.dump({"lat": lat, "lon": lon, "city": city, "ts": time.time()}, fh)
    except Exception:
        pass
    return lat, lon, city


def main():
    lat, lon, city = locate()
    url = (
        "https://api.open-meteo.com/v1/forecast"
        f"?latitude={lat:.4f}&longitude={lon:.4f}"
        "&current=temperature_2m,relative_humidity_2m,weather_code,wind_speed_10m"
        "&forecast_days=1"
    )
    data = fetch_json(url)
    cur = data["current"]
    temp = round(float(cur["temperature_2m"]))
    code = int(cur["weather_code"])
    hum = int(cur["relative_humidity_2m"])
    wind = round(float(cur["wind_speed_10m"]))
    glyph, label = CONDITIONS.get(code, ("☁", "Nuageux"))
    where = city or "Ici"
    print(f"{glyph} {temp}° · {where}")
    print(f"{label} · {temp}° · vent {wind} km/h · humidité {hum}% · {where}")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # keep last label in the bar
        print(f"weather: {exc}", file=sys.stderr)
        sys.exit(1)
