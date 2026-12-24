# profiles/deck/brawl-stars.nix
#
# Brawl Stars on the Deck, played on marc's REAL phone (USB-C cable) and
# mirrored with scrcpy: picture and sound on the Deck, touches sent back.
#
# Why not Android on the Deck (waydroid): Supercell's terms of service (1.1)
# forbid emulators, with account termination as the penalty, and the game shows
# a black screen under waydroid (waydroid/waydroid issue 1123).
#
# Phone side, once (Xiaomi, Developer options):
#   - "USB debugging"
#   - "USB debugging (Security settings)": without it HyperOS shows the picture
#     but refuses every injected touch. Reboot the phone afterwards.
{
  lib,
  pkgs,
  ...
}: let
  brawl = pkgs.writeShellScriptBin "brawl-stars" ''
    # Steam injects its runtime libs, which can break a Nix binary
    unset LD_LIBRARY_PATH LD_PRELOAD
    export ADB=${lib.getExe' pkgs.android-tools "adb"}

    # In Gaming Mode there is no terminal: say what is wrong on screen.
    fail() {
      echo "brawl-stars: $1" >&2
      ${lib.getExe pkgs.zenity} --error --title="Brawl Stars" --width=600 --text="$1" 2>/dev/null
      exit 1
    }

    "$ADB" start-server >/dev/null 2>&1

    # 30 s to plug the phone in and accept the debugging prompt.
    state=""
    for _ in $(${pkgs.coreutils}/bin/seq 30); do
      state="$("$ADB" -d get-state 2>&1)"
      [ "$state" = device ] && break
      ${pkgs.coreutils}/bin/sleep 1
    done
    case "$state" in
      device) ;;
      *unauthorized*) fail "Unlock the phone and accept the USB debugging prompt, then start again." ;;
      *) fail "No phone found. Plug it into the USB-C port with USB debugging enabled, then start again." ;;
    esac

    "$ADB" -d shell pm path com.supercell.brawlstars 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q '^package:' \
      || fail "Brawl Stars is not installed on this phone."

    # 1280 = width of the Deck panel; H.264 is the lowest-latency path.
    exec ${lib.getExe pkgs.scrcpy} \
      --select-usb \
      --fullscreen \
      --max-size=1280 \
      --max-fps=60 \
      --video-codec=h264 \
      --video-bit-rate=12M \
      --turn-screen-off \
      --stay-awake \
      --window-title="Brawl Stars" \
      --start-app=com.supercell.brawlstars
  '';
in {
  environment.systemPackages = [brawl pkgs.scrcpy pkgs.android-tools];

  # Tile in Gaming Mode. For two thumbs at once: Steam button > Controller
  # settings of this tile > enable native touchscreen support.
  programs.steam.config.nonSteamApps."Brawl Stars".target = brawl;
}
