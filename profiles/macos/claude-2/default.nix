# "Claude 2": a second Claude Desktop for a second account, next to
# /Applications/Claude.app. Linux counterpart: modules/nixos/claude-desktop.
#
# /Applications/Claude 2.app is a real bundle (own name, identifier and icon),
# copied there like the other store apps: Spotlight and Launchpad ignore
# symlinks. Its executable starts a clone of Claude.app with its own
# --user-data-dir, because:
#   * the Dock and Cmd+Tab show the icon of the bundle that runs, so the second
#     account needs its own bundle to be recognisable;
#   * the clone gets a Finder custom icon, which leaves the bundle contents and
#     Anthropic's signature untouched (editing Info.plist would break it).
# The clone is an APFS copy-on-write one (0.1 s, no disk space), one per version
# of Claude.app, made at the first start after an update: nothing to bump here.
{
  pkgs,
  lib,
  ...
}: let
  home = "/Users/marc";
  source = "/Applications/Claude.app";
  profile = "${home}/Library/Application Support/Claude-2";
  cache = "${home}/Library/Caches/claude-2";

  setIcon = pkgs.writeText "set-icon.js" ''
    ObjC.import("AppKit");
    function run(argv) {
      const image = $.NSImage.alloc.initWithContentsOfFile(argv[0]);
      return $.NSWorkspace.sharedWorkspace.setIconForFileOptions(image, argv[1], 0);
    }
  '';

  launcher = pkgs.writeScript "claude-2" ''
    #!/bin/bash
    set -u
    cache="${cache}"
    version=$(/usr/bin/plutil -extract CFBundleVersion raw "${source}/Contents/Info.plist") || exit 1
    clone="$cache/$version/Claude 2.app"
    if [ ! -d "$clone" ]; then
      # Clones of older versions go away, unless one is still running.
      if ! /usr/bin/pgrep -qf "^$cache/.*/Contents/MacOS/Claude"; then
        /bin/rm -rf "$cache"
      fi
      /bin/mkdir -p "$cache/$version"
      /bin/cp -Rc "${source}" "$clone.part" || exit 1
      /bin/mv "$clone.part" "$clone"
      /usr/bin/osascript -l JavaScript ${setIcon} ${./claude-2.icns} "$clone" >/dev/null
    fi
    # Already running with this profile: Claude only brings its window forward.
    exec "$clone/Contents/MacOS/Claude" --user-data-dir="${profile}" "$@"
  '';

  infoPlist = lib.generators.toPlist {escape = true;} {
    CFBundleIdentifier = "com.marcpartensky.claude-2";
    CFBundleName = "Claude 2";
    CFBundleDisplayName = "Claude 2";
    CFBundleExecutable = "claude-2";
    CFBundleIconFile = "claude-2";
    CFBundlePackageType = "APPL";
    CFBundleShortVersionString = "1.0";
    NSHighResolutionCapable = true;
  };

  app = pkgs.runCommandLocal "claude-2-launcher" {} ''
    contents="$out/Applications/Claude 2.app/Contents"
    mkdir -p "$contents/MacOS" "$contents/Resources"
    cp ${launcher} "$contents/MacOS/claude-2"
    cp ${./claude-2.icns} "$contents/Resources/claude-2.icns"
    cp ${pkgs.writeText "Info.plist" infoPlist} "$contents/Info.plist"
  '';
in {
  system.activationScripts.postActivation.text = ''
    # --- Claude 2 (second Claude Desktop account) -----------------------------
    stamp=/Applications/.claude-2-nix-version
    want="${app}"
    if [ "$(/bin/cat "$stamp" 2>/dev/null)" != "$want" ]; then
      /bin/rm -rf "/Applications/Claude 2.app"
      /bin/cp -R "${app}/Applications/Claude 2.app" /Applications/
      /bin/chmod -R u+w "/Applications/Claude 2.app"
      /bin/echo "$want" > "$stamp"
    fi
  '';
}
