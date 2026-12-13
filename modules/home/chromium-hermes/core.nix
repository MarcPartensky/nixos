# The agent browser's derivations, shared by its two consumers: the home
# module (macOS, driven by home-manager inside nix-darwin) and the system
# module (Linux hosts, where marc's home profile is standalone and so out of
# `nixos-rebuild switch`'s reach). A plain function -- no module system -- so
# either side can import it.
#
# Driving it from another machine (the tunnel used by marc-mac-operations):
#   ssh -N -L 19222:127.0.0.1:9222 <host>     # then CDP on 127.0.0.1:19222
#   ssh <host> chromium-hermes-ensure         # start it if it is not up
{ pkgs, lib, port, profileDir, themeDir, extensions, extraFlags ? [ ] }:
let
  browser = import ./browser.nix { inherit pkgs lib; };
  package = browser.package;
  browserBinary = "${browser.package}/${browser.binary}";

  # --- extensions -------------------------------------------------------
  # Built by ./extension-dirs.nix so any other Chromium can reuse the exact
  # same set.
  extensionDirs = import ./extension-dirs.nix { inherit pkgs extensions; };

  # --- extension settings -----------------------------------------------
  # The declared per-extension preferences, rendered once: seed.py reads them as
  # JSON, so extensions.nix stays the only place a setting is written and the
  # script itself knows no particular extension.
  declaredSettings = pkgs.writeText "chromium-hermes-extensions.json" (builtins.toJSON (map (ext: {
    inherit (ext) name id probe;
    settings = ext.settings or { };
  }) extensions));

  # The only writer of extension preferences (./seed.py): `apply` writes the
  # declared keys and reads them back, `check` exits 1 on drift, `dump` prints
  # what the browser really holds -- the measurement the values in
  # extensions.nix come from.
  seeder = pkgs.writeShellScriptBin "chromium-hermes-extseed" ''
    exec ${pkgs.python3}/bin/python3 ${./seed.py} \
      --declared ${declaredSettings} \
      --port "''${CHROMIUM_HERMES_PORT:-${toString port}}" \
      --profile "''${CHROMIUM_HERMES_PROFILE:-${profileDir}}" \
      "$@"
  '';

  # Applies the declared settings. Without arguments it only runs when the
  # declaration changed since the last success -- the stamp is the hash of the
  # rendered JSON, so a rebuild that touches a `settings` block re-applies on the
  # next tick, and an unchanged config costs nothing (no page opened, no tab
  # flashed). `--force` skips that gate: chromium-hermes-ensure passes it when it
  # has just started the browser, so a UI change made in the meantime is reverted
  # at every fresh session.
  applySettings = pkgs.writeShellScriptBin "chromium-hermes-extseed-if-changed" ''
    set -uo pipefail
    stamp="''${XDG_STATE_HOME:-$HOME/.local/state}/chromium-hermes/extseed.sha256"
    force=0
    for argument in "$@"; do
      [ "$argument" = "--force" ] && force=1
    done
    ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$stamp")"
    want="$(${pkgs.coreutils}/bin/sha256sum ${declaredSettings} | ${pkgs.coreutils}/bin/cut -d' ' -f1)"
    if [ "$force" = 0 ] && [ "$(${pkgs.coreutils}/bin/cat "$stamp" 2>/dev/null || true)" = "$want" ]; then
      exit 0
    fi
    if ${seeder}/bin/chromium-hermes-extseed apply; then
      printf '%s\n' "$want" > "$stamp"
    else
      echo "chromium-hermes: declared extension settings NOT applied (will retry)" >&2
      exit 1
    fi
  '';

  # --- theme ------------------------------------------------------------
  # Catppuccin Mocha, lavender accent (marc's theme everywhere). Chromium
  # derives the ID of an unpacked extension from its path, so the theme has
  # to sit at a stable path: themeDir is a directory that outlives rebuilds
  # (a home file on macOS, a systemd tmpfiles symlink on Linux) pointing at
  # this store copy.
  themeManifest = builtins.toJSON {
    manifest_version = 3;
    name = "Catppuccin Mocha (Lavender)";
    version = "1.0";
    theme = {
      colors = {
        frame = [ 17 17 27 ]; # crust
        frame_inactive = [ 24 24 37 ]; # mantle
        toolbar = [ 30 30 46 ]; # base
        tab_text = [ 205 214 244 ]; # text
        tab_background_text = [ 166 173 200 ]; # subtext0
        tab_background_separator = [ 69 71 90 ]; # surface1
        toolbar_button_icon = [ 205 214 244 ]; # text
        bookmark_text = [ 205 214 244 ]; # text
        button_background = [ 49 50 68 ]; # surface0
        omnibox_background = [ 49 50 68 ]; # surface0
        omnibox_text = [ 205 214 244 ]; # text
        ntp_background = [ 30 30 46 ]; # base
        ntp_text = [ 205 214 244 ]; # text
        ntp_link = [ 180 190 254 ]; # lavender
      };
      tints = {
        buttons = [ (-1) (-1) (-1) ];
        frame = [ (-1) (-1) (-1) ];
        frame_inactive = [ (-1) (-1) (-1) ];
      };
    };
  };
  themeStoreDir = pkgs.writeTextDir "manifest.json" themeManifest;

  loadExtensions = lib.concatStringsSep "," ([ themeDir ] ++ extensionDirs);

  # --- flags ------------------------------------------------------------
  # macOS: the browser has to be started by LaunchServices. A launchd job is
  # torn down with its whole process group when the job exits, so a browser
  # started directly by the (short-lived) ensure agent gets killed seconds
  # after it came up. `open -n` hands it to LaunchServices, which outlives us.
  # Its stderr is then nobody's, hence --enable-logging/--log-file below.
  hermesLog = "/tmp/chromium-hermes.err";
  flags = [
    "--remote-debugging-address=127.0.0.1"
    "--no-first-run"
    "--no-default-browser-check"
    # Never let the browser announce automation: the flag has to be absent
    # rather than counteracted.
    "--disable-blink-features=AutomationControlled"
    "--force-dark-mode"
    "--lang=en-US"
    "--password-store=basic"
    "--load-extension=${loadExtensions}"
  ] ++ lib.optionals pkgs.stdenv.isLinux [ "--ozone-platform-hint=auto" ]
    ++ lib.optionals pkgs.stdenv.isDarwin [
      # Launched through LaunchServices, the browser's stderr goes nowhere:
      # write the startup log to a file so chromium-hermes-ensure can tell a
      # browser that is merely up from one frozen on a failed extension load.
      "--enable-logging"
      "--log-file=${hermesLog}"
    ]
    ++ extraFlags;

  # --- launcher ---------------------------------------------------------
  launcher = pkgs.writeShellScriptBin "chromium-hermes" ''
    set -euo pipefail
    profile="''${CHROMIUM_HERMES_PROFILE:-${profileDir}}"
    port="''${CHROMIUM_HERMES_PORT:-${toString port}}"
    mkdir -p "$profile"
    ${lib.optionalString pkgs.stdenv.isLinux ''
      # A service started by systemd inherits no display: pick the session's
      # first Wayland (or X) socket so the window is marc's.
      if [ -z "''${WAYLAND_DISPLAY:-}" ] && [ -z "''${DISPLAY:-}" ]; then
        for socket in "''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"/wayland-*; do
          if [ -S "$socket" ]; then
            export WAYLAND_DISPLAY="$(basename "$socket")"
            break
          fi
        done
      fi
    ''}
    ${lib.optionalString pkgs.stdenv.isDarwin ''
      # macOS: hand over to LaunchServices (see the note on hermesLog).
      exec /usr/bin/open -n -a "${package}/Applications/Chromium.app" --args \
        --user-data-dir="$profile" \
        --remote-debugging-port="$port" \
        ${lib.concatStringsSep " \\\n      " flags} \
        "$@"
    ''}
    ${lib.optionalString (!pkgs.stdenv.isDarwin) ''
      exec ${browserBinary} \
        --user-data-dir="$profile" \
        --remote-debugging-port="$port" \
        ${lib.concatStringsSep " \\\n      " flags} \
        "$@"
    ''}
  '';

  # Idempotent start, for Hermes over ssh: `ssh deck chromium-hermes-ensure`.
  # A live CDP port is not proof of health: the DevTools HTTP handler answers
  # from the IO thread, so a browser whose main thread is frozen on a modal
  # alert (an extension that failed to load) still serves /json/version while
  # being unusable. The startup log is what tells the two apart.
  ensure = pkgs.writeShellScriptBin "chromium-hermes-ensure" ''
    set -euo pipefail
    profile="''${CHROMIUM_HERMES_PROFILE:-${profileDir}}"
    port="''${CHROMIUM_HERMES_PORT:-${toString port}}"
    base="http://127.0.0.1:$port"
    curl=${pkgs.curl}/bin/curl
    log=${hermesLog}

    if $curl -fsS "$base/json/version" >/dev/null 2>&1 && ! grep -q "Extension error" "$log" 2>/dev/null; then
      echo "chromium-hermes already up, CDP on $base/json/version"
      ${applySettings}/bin/chromium-hermes-extseed-if-changed || true
      exit 0
    fi
    if grep -q "Extension error" "$log" 2>/dev/null; then
      # Restarting would only replay the alert: report and let a human fix
      # the extension list.
      echo "chromium-hermes is frozen on an extension load error (see $log)" >&2
      exit 1
    fi
    ${lib.optionalString pkgs.stdenv.isDarwin ''
      if pgrep -f -- "--user-data-dir=$profile" >/dev/null 2>&1; then
        echo "chromium-hermes is unresponsive, restarting it" >&2
        pkill -f -- "--user-data-dir=$profile" || true
        sleep 2
      fi
      : > "$log"
    ''}
    # On Linux the launcher has to be detached from the caller.
    ${lib.optionalString (!pkgs.stdenv.isDarwin) "${pkgs.util-linux}/bin/setsid "}${launcher}/bin/chromium-hermes >/dev/null 2>&1 </dev/null &
    for _ in $(seq 1 60); do
      if $curl -fsS "$base/json/version" >/dev/null 2>&1; then
        echo "chromium-hermes started, CDP on $base/json/version"
        ${applySettings}/bin/chromium-hermes-extseed-if-changed --force || true
        exit 0
      fi
      sleep 0.5
    done
    echo "chromium-hermes did not come up on $base" >&2
    exit 1
  '';
in {
  inherit extensionDirs declaredSettings seeder applySettings themeManifest themeStoreDir flags hermesLog launcher ensure;
}
