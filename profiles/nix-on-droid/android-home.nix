{ config, lib, pkgs, ... }:

# Home screen declared in Nix, written into the launcher by the root service.
#
# Android has no API to place icons: `nod-android-home` writes them straight
# into the database of Launcher3 (the LineageOS launcher), then restarts it.
#
#   - It replaces the whole home screen: icons, folders and widgets. Only the
#     widgets above `firstRow` stay: that space is theirs.
#   - An app that is not installed yet leaves its cell empty. It takes its
#     place within 5 minutes of being installed.
#   - Nothing is rewritten while neither the layout nor the set of installed
#     apps has changed: icons moved by hand stay until then.
#   - The database is saved first: /data/adb/nod-home/before.db is the home
#     screen as it was before the very first run.
#
# At once: `ssh root@<device> nod-android-home`. Log: /data/adb/nod-home/log

let
  cfg = config.nod-access;
  home = cfg.androidHome;

  # The dock is container -101, the desktop -100. In the dock, `screen` and
  # `cellX` are both the position.
  rows =
    lib.concatLists (lib.imap0 (page: lines:
      lib.concatLists (lib.imap0 (y: line:
        lib.imap0 (x: package: { inherit package x; container = -100; screen = page; y = y + home.firstRow; }) line
      ) lines)) home.pages)
    ++ lib.imap0 (x: package: { inherit package x; container = -101; screen = x; y = 0; }) home.dock;

  layout = pkgs.writeText "android-home.tsv" (lib.concatMapStrings
    (r: "${r.package}\t${toString r.container}\t${toString r.screen}\t${toString r.x}\t${toString r.y}\n")
    (lib.filter (r: r.package != null) rows));

  apply = pkgs.writeScriptBin "nod-android-home" ''
    #!${pkgs.runtimeShell}
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.sqlite ]}:/system/bin
    export ANDROID_ROOT=/system ANDROID_DATA=/data
    layout=${layout}
    launcher=com.android.launcher3
    db=/data/data/$launcher/databases/${home.database}
    dir=/data/adb/nod-home
    [ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 1; }
    mkdir -p "$dir" && chmod 700 "$dir" || exit 1
    exec 9> "$dir/lock"
    ${pkgs.util-linux}/bin/flock -n 9 || { echo "already running"; exit 1; }

    installed=$(pm list packages < /dev/null 2>/dev/null | sed -n 's/^package://p')
    # An empty list means that Android is not ready, not that there is no app.
    [ -n "$installed" ] && [ -f "$db" ] || exit 1

    present=$(while IFS=$'\t' read -r pkg rest; do
      grep -qxF -- "$pkg" <<< "$installed" && printf '%s\t%s\n' "$pkg" "$rest"
    done < "$layout")
    state=$(printf '%s\n%s\n' "$layout" "$present" | sha256sum | cut -d' ' -f1)
    # --if-changed: the service's periodic call.
    if [ "$1" = --if-changed ]; then
      [ "$(cat "$dir/applied" 2>/dev/null)" = "$state" ] && exit 0
      exec >> "$dir/log" 2>&1
      date
    fi

    sql="$dir/home.sql"
    {
      echo 'BEGIN IMMEDIATE;'
      # 4: widget
      echo 'DELETE FROM favorites WHERE NOT (itemType = 4 AND container = -100 AND cellY + spanY <= ${toString home.firstRow});'
      while IFS=$'\t' read -r pkg container screen x y; do
        [ -n "$pkg" ] || continue
        # Asked on the device: the entry point of an app is not always the same
        # (the Fossify apps have one per icon color).
        entry=$(pm resolve-activity --brief -a android.intent.action.MAIN \
          -c android.intent.category.LAUNCHER "$pkg" < /dev/null 2>/dev/null | tail -n 1)
        [[ "$entry" =~ ^[A-Za-z0-9_.]+/[A-Za-z0-9_.$]+$ ]] || { echo "$pkg: no entry point" >&2; continue; }
        echo "INSERT INTO favorites (title,intent,container,screen,cellX,cellY,spanX,spanY,itemType) VALUES (''','#Intent;action=android.intent.action.MAIN;category=android.intent.category.LAUNCHER;launchFlags=0x10200000;component=$entry;end',$container,$screen,$x,$y,1,1,0);"
      done <<< "$present"
      echo 'COMMIT;'
    } > "$sql"

    [ -f "$dir/before.db" ] || sqlite3 "$db" ".backup $dir/before.db" || exit 1
    sqlite3 -bail "$db" < "$sql" || { echo "home screen not written"; exit 1; }
    # sqlite may have recreated its journal as root: the launcher must own it.
    chown --reference="$(dirname "$db")" "$db" "$db"-* 2>/dev/null
    # Android starts it again by itself, and it reads the new layout. Through a
    # pipe: SELinux refuses to hand `am` a file of /data/adb, the log included.
    am force-stop "$launcher" < /dev/null 2>&1 | cat
    echo "$state" > "$dir/applied"
    echo "home screen: $(grep -c INSERT "$sql") of $(wc -l < "$layout") apps in place"
  '';

  package = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9_.]+");
in
{
  options.nod-access.androidHome = {
    pages = lib.mkOption {
      type = lib.types.listOf (lib.types.listOf (lib.types.listOf package));
      default = [ ];
      description = "Home screen pages, each a list of rows of packages (null: empty cell).";
    };
    dock = lib.mkOption {
      type = lib.types.listOf package;
      default = [ ];
      description = "Packages of the bar at the bottom, from left to right.";
    };
    firstRow = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = "Row of the grid where each page starts. The rows above are left to widgets.";
    };
    columns = lib.mkOption {
      type = lib.types.ints.positive;
      default = 6;
      description = "Columns of the launcher grid.";
    };
    rows = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Rows of the launcher grid.";
    };
    database = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9_]+\\.db";
      default = "launcher_${toString home.columns}_by_${toString home.rows}.db";
      description = "Database of that grid, in the launcher's data.";
    };
  };

  config = lib.mkIf (cfg.rootSshd && home.pages != [ ]) {
    assertions = [
      {
        assertion = lib.all (p: home.firstRow + lib.length p <= home.rows && lib.all (l: lib.length l <= home.columns) p) home.pages
          && lib.length home.dock <= home.columns;
        message = "nod-access.androidHome does not fit in a ${toString home.columns}x${toString home.rows} grid.";
      }
    ];
    environment.packages = [ apply ];
  };
}
