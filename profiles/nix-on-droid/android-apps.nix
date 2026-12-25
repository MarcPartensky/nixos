{ config, lib, pkgs, ... }:

# Android apps declared in Nix, installed by the root service (root-ssh.nix).
#
# Nix-on-Droid cannot install an APK by itself: the app has no right to. The
# root service runs `nod-android-apps`, which downloads each APK, refuses it
# unless its sha256 is the one pinned here, and hands it to `pm install`.
#
#   - Runs at boot and within 5 minutes of a switch that changed the list;
#     at once with `ssh root@<device> nod-android-apps`.
#   - Never downgrades: an app that updated itself is left alone.
#   - Never uninstalls: removing an entry (or the app, by hand) is respected
#     until the list changes.
#   - Grants no permission: Android asks on the device, as for any app.
#
# Log: /data/adb/nod-apps/log

let
  cfg = config.nod-access;

  manifest = pkgs.writeText "android-apps.tsv" (lib.concatMapStrings
    (a: "${a.package}\t${toString a.versionCode}\t${a.sha256}\t${a.url}\n")
    cfg.androidApps);

  installer = pkgs.writeScriptBin "nod-android-apps" ''
    #!${pkgs.runtimeShell}
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl pkgs.gnugrep pkgs.gnused ]}:/system/bin
    export ANDROID_ROOT=/system ANDROID_DATA=/data
    export CURL_CA_BUNDLE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
    manifest=${manifest}
    dir=/data/adb/nod-apps
    [ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 1; }
    mkdir -p "$dir" && chmod 700 "$dir" || exit 1
    # --if-changed: the service's periodic call, silent once the list is applied.
    if [ "$1" = --if-changed ]; then
      [ "$(cat "$dir/applied" 2>/dev/null)" = "$manifest" ] && exit 0
      exec >> "$dir/log" 2>&1
      date
    fi
    exec 9> "$dir/lock"
    ${pkgs.util-linux}/bin/flock -n 9 || { echo "already running"; exit 1; }

    # Pipes only around `pm`: SELinux refuses to hand the package manager any
    # file of /data/adb, the log included ("Failed transaction").
    failed=0
    while IFS=$'\t' read -r pkg code sha url; do
      have=$(pm list packages --show-versioncode "$pkg" < /dev/null 2>&1 \
        | sed -n "s/^package:$pkg versionCode:\([0-9]*\).*/\1/p")
      if [ "''${have:-0}" -ge "$code" ]; then
        echo "$pkg: ok ($have)"
        continue
      fi
      apk="$dir/$sha.apk"
      if ! echo "$sha  $apk" | sha256sum -c --status 2>/dev/null; then
        rm -f "$apk"
        curl -fsSL --connect-timeout 15 --max-time 900 -o "$apk.part" "$url" < /dev/null \
          || { echo "$pkg: download failed"; failed=1; continue; }
        if ! echo "$sha  $apk.part" | sha256sum -c --status; then
          echo "$pkg: WRONG CHECKSUM, not installed"
          rm -f "$apk.part"; failed=1; continue
        fi
        mv "$apk.part" "$apk"
      fi
      if out=$(cat "$apk" | pm install -S "$(stat -c %s "$apk")" 2>&1); then
        echo "$pkg: installed ($code)"
        rm -f "$apk"
      else
        echo "$pkg: install failed: $out"; failed=1
      fi
    done < "$manifest"
    [ "$failed" = 0 ] && echo "$manifest" > "$dir/applied"
    exit "$failed"
  '';
in
{
  options.nod-access.androidApps = lib.mkOption {
    default = [ ];
    description = "APKs the root service installs on this device (needs rootSshd).";
    type = lib.types.listOf (lib.types.submodule {
      options = {
        package = lib.mkOption { type = lib.types.strMatching "[A-Za-z0-9_.]+"; };
        versionCode = lib.mkOption { type = lib.types.ints.positive; };
        sha256 = lib.mkOption { type = lib.types.strMatching "[0-9a-f]{64}"; };
        url = lib.mkOption { type = lib.types.strMatching "https://[^[:space:]]+"; };
      };
    });
  };

  config = lib.mkIf (cfg.rootSshd && cfg.androidApps != [ ]) {
    environment.packages = [ installer ];
  };
}
