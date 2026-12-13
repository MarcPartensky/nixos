#!/usr/bin/env python3
# droplify.py - stdlib only, Python 3.13+ compatible

import http.server
import os
import uuid
import json
import time
import shutil
from pathlib import Path
from urllib.parse import urlparse

DATA_DIR = Path(os.environ.get("DATA_DIR", "/var/lib/droplify"))
BASE_URL  = os.environ.get("BASE_URL", "http://localhost:8080")
PORT      = int(os.environ.get("PORT", "8080"))

FAVICON_SVG = """<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 96 96'><rect width='96' height='96' rx='22' fill='%236366f1'/><path d='M48 18C48 18 28 42 28 56C28 67.6 37.4 77 49 77C60.6 77 70 67.6 70 56C70 42 50 18 48 18Z' fill='white' opacity='.95'/><line x1='48' y1='64' x2='48' y2='38' stroke='%236366f1' stroke-width='4.5' stroke-linecap='round'/><polyline points='40,47 48,37 56,47' fill='none' stroke='%236366f1' stroke-width='4.5' stroke-linecap='round' stroke-linejoin='round'/></svg>"""

OG_IMAGE_SVG = """<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 1200 630'><rect width='1200' height='630' fill='%23fafaf8'/><rect x='504' y='219' width='192' height='192' rx='44' fill='%236366f1'/><path d='M600 255C600 255 564 303 564 327C564 348.2 580.8 366 602 366C623.2 366 640 348.2 640 327C640 303 602 255 600 255Z' fill='white' opacity='.95'/><line x1='600' y1='350' x2='600' y2='298' stroke='%236366f1' stroke-width='9' stroke-linecap='round'/><polyline points='584,314 600,296 616,314' fill='none' stroke='%236366f1' stroke-width='9' stroke-linecap='round' stroke-linejoin='round'/><text x='600' y='462' font-family='monospace' font-size='64' font-weight='700' fill='%231a1a1a' text-anchor='middle' letter-spacing='-1'>drop</text><text x='756' y='462' font-family='monospace' font-size='64' font-weight='700' fill='%236366f1' text-anchor='start' letter-spacing='-1'>lify</text></svg>"""


def parse_multipart(fp, boundary: str, content_length: int) -> dict:
    data = fp.read(content_length)
    delim = ("--" + boundary).encode()
    fields = {}
    for part in data.split(delim)[1:]:
        if part.startswith(b"--"):
            break
        if part.startswith(b"\r\n"):
            part = part[2:]
        if part.endswith(b"\r\n"):
            part = part[:-2]
        if b"\r\n\r\n" not in part:
            continue
        headers_raw, body = part.split(b"\r\n\r\n", 1)
        headers = {}
        for line in headers_raw.decode("utf-8", errors="replace").split("\r\n"):
            if ":" in line:
                k, v = line.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        disp = headers.get("content-disposition", "")
        name = None
        filename = None
        for item in disp.split(";"):
            item = item.strip()
            if item.startswith("name="):
                name = item[5:].strip('"')
            if item.startswith("filename="):
                filename = item[9:].strip('"')
        if name:
            fields[name] = {"data": body, "filename": filename or ""}
    return fields


def read_meta(slug_dir: Path) -> dict:
    meta_path = slug_dir / "meta.json"
    if meta_path.exists():
        try:
            return json.loads(meta_path.read_text())
        except Exception:
            pass
    return {}


def write_meta(slug_dir: Path, meta: dict):
    (slug_dir / "meta.json").write_text(json.dumps(meta))


def list_files():
    entries = []
    if not DATA_DIR.exists():
        return entries
    for slug_dir in sorted(DATA_DIR.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True):
        if not slug_dir.is_dir():
            continue
        if not (slug_dir / "index.html").exists():
            continue
        meta = read_meta(slug_dir)
        entries.append({
            "slug": slug_dir.name,
            "url": f"{BASE_URL}/{slug_dir.name}",
            "name": meta.get("name", meta.get("filename", slug_dir.name)),
            "uploaded_at": meta.get("uploaded_at", int(slug_dir.stat().st_mtime)),
        })
    return entries


# The UI is a React app built into a single HTML file (web/dist/index.html):
# no CDN, no external font, no asset served next to it.
INDEX_HTML = Path(os.environ.get("INDEX_HTML", str(Path(__file__).parent / "web" / "dist" / "index.html")))
UI_MISSING = b"<!DOCTYPE html><meta charset=utf-8><title>droplify</title><p>UI not built: run <code>npm run build</code> in web/."
_UI_CACHE = None


def upload_page() -> bytes:
    """Read the built UI once; it cannot change while the unit runs."""
    global _UI_CACHE
    if _UI_CACHE is None:
        try:
            _UI_CACHE = INDEX_HTML.read_bytes()
        except OSError:
            return UI_MISSING
    return _UI_CACHE


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_GET(self):
        path = urlparse(self.path).path.strip("/")

        if path in ("", "index.html"):
            self._respond(200, "text/html; charset=utf-8", upload_page())
            return

        if path == "favicon.svg":
            self._respond(200, "image/svg+xml", FAVICON_SVG.encode())
            return

        if path == "og-image.svg":
            self._respond(200, "image/svg+xml", OG_IMAGE_SVG.encode())
            return

        if path == "files":
            self._respond(200, "application/json", json.dumps(list_files()).encode())
            return

        parts = path.split("/", 1)
        slug  = parts[0]
        fname = parts[1] if len(parts) > 1 else "index.html"
        fpath = DATA_DIR / slug / fname

        if not fpath.exists():
            self._respond(404, "text/plain", b"Not found")
            return

        ctype = "text/html; charset=utf-8" if fname.endswith((".html", ".htm")) else "application/octet-stream"
        self._respond(200, ctype, fpath.read_bytes())

    def do_POST(self):
        if self.path == "/upload":
            self._handle_upload()
        elif self.path == "/rename":
            self._handle_rename()
        elif self.path == "/delete":
            self._handle_delete()
        else:
            self._respond(404, "text/plain", b"Not found")

    def _handle_upload(self):
        ct = self.headers.get("Content-Type", "")
        if "multipart/form-data" not in ct:
            self._json(400, {"error": "multipart required"})
            return

        boundary = ""
        for part in ct.split(";"):
            part = part.strip()
            if part.startswith("boundary="):
                boundary = part[9:].strip('"')

        if not boundary:
            self._json(400, {"error": "missing boundary"})
            return

        length = int(self.headers.get("Content-Length", 0))
        fields = parse_multipart(self.rfile, boundary, length)

        field = fields.get("file")
        if field is None:
            self._json(400, {"error": "missing 'file' field"})
            return

        name_field = fields.get("name")
        name = name_field["data"].decode("utf-8", errors="replace").strip() if name_field else ""
        if not name:
            name = field["filename"] or "untitled"

        slug = uuid.uuid4().hex[:8]
        dest = DATA_DIR / slug
        dest.mkdir(parents=True, exist_ok=True)
        (dest / "index.html").write_bytes(field["data"])
        write_meta(dest, {
            "name": name,
            "filename": field["filename"],
            "uploaded_at": int(time.time()),
        })

        self._json(200, {"url": f"{BASE_URL}/{slug}", "slug": slug})

    def _handle_rename(self):
        length = int(self.headers.get("Content-Length", 0))
        try:
            data = json.loads(self.rfile.read(length))
        except Exception:
            self._json(400, {"error": "invalid JSON"})
            return

        slug = data.get("slug", "").strip()
        name = data.get("name", "").strip()

        if not slug or not name:
            self._json(400, {"error": "slug and name required"})
            return

        slug_dir = DATA_DIR / slug
        if not slug_dir.is_dir():
            self._json(404, {"error": "slug not found"})
            return

        meta = read_meta(slug_dir)
        meta["name"] = name
        write_meta(slug_dir, meta)
        self._json(200, {"ok": True})

    def _handle_delete(self):
        length = int(self.headers.get("Content-Length", 0))
        try:
            data = json.loads(self.rfile.read(length))
        except Exception:
            self._json(400, {"error": "invalid JSON"})
            return

        slug = data.get("slug", "").strip()
        if not slug:
            self._json(400, {"error": "slug required"})
            return

        # safety: slug must be hex only (prevents path traversal)
        if not all(c in "0123456789abcdef" for c in slug):
            self._json(400, {"error": "invalid slug"})
            return

        slug_dir = DATA_DIR / slug
        if not slug_dir.is_dir():
            self._json(404, {"error": "slug not found"})
            return

        shutil.rmtree(slug_dir)
        self._json(200, {"ok": True})

    def _respond(self, code, ctype, body):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", len(body))
        self.end_headers()
        self.wfile.write(body)

    def _json(self, code, data):
        body = json.dumps(data).encode()
        self._respond(code, "application/json", body)


if __name__ == "__main__":
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"droplify running at {BASE_URL} (port {PORT})")
    server.serve_forever()
