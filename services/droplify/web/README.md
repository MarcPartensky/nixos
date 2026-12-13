# droplify front

React 18 UI for droplify, built into **one self-contained HTML file**
(`dist/index.html`) by esbuild: no CDN, no external font, no separate asset, and
no node at deploy time. `droplify.nix` bakes that file into the systemd unit as
`INDEX_HTML`, and `droplify.py` serves it for `/`.

    npm install
    npm run build        # -> dist/index.html (~166 KiB, commit it)

`dist/index.html` is committed on purpose: the service runs on the VPS from the
nix store, so a UI change must be a file in the repo, not a build step at
activation. Rebuild with `npm run build` and commit the result together with the
source change.

## What the UI does

- drop a file anywhere on the page, tap the zone, or paste from the clipboard;
- title prefilled from the filename, upload progress, then a copyable slug URL;
- library with instant search (`/` focuses it), copy link, open, inline rename,
  two-click delete;
- refreshes itself when the tab becomes visible again.

## End-to-end check

`test/e2e.mjs` drives a real browser over CDP and asserts search, upload,
rename and delete against a live instance (needs `node` and a chromium started
with `--remote-debugging-port`):

    CDP_HOST=http://127.0.0.1:9755 BASE=http://127.0.0.1:8080 node test/e2e.mjs

It prints one `PASS`/`FAIL` line per check and exits non-zero on failure.
