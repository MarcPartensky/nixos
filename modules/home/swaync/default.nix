{
  config,
  lib,
  pkgs,
  hostName ? "tower",
  ...
}: let
  # macOS system notification sound (marc, 23/12/2026): `Glass.aiff`
  # from /System/Library/Sounds, shipped verbatim in this directory
  # (the Mac was offline when the sound was requested, so the file
  # came from a mirror of the system sounds and is byte identical to
  # the stock sound: 475278 bytes, 1.65s, AIFF 48kHz stereo).
  # SwayNC itself ships no sound player (no canberra, no pw-play in
  # the binary), so the sound is played by a `scripts` hook below,
  # one per urgency level. `Glass.aiff` is the original; `pw-play`
  # reads AIFF natively, `Glass.wav` (same audio, pcm_s16le) is kept
  # here as a fallback if a future pw-play drops AIFF support.
  notificationSound = ./Glass.aiff;
  playSound = "${lib.getExe' pkgs.pipewire "pw-play"} ${notificationSound}";
in {
  # Notification daemon: SwayNC replaces mako (marc, 22/12/2026).
  #
  # Why the switch: mako has no animation at all (its wayland surfaces
  # appear and vanish instantly, there is no slide/fade setting to
  # enable) and no history. SwayNC animates its toasts natively
  # (AnimatedList glide from the right, driven by `transition-time`
  # below) and adds a control center with history, DND and grouped
  # notifications in one drawer. The look is Catppuccin Mocha with
  # the lavender accent (`style.css`, same palette as marcbar) so
  # the toasts match the bar instead of fighting it.
  #
  # Activation: both daemons own `org.freedesktop.Notifications` on
  # the session bus, so mako must stay disabled. home-manager's
  # `services.mako` is forced off here; the `mako` binary also
  # leaves `users/marc/packages.nix`. The old `modules/home/mako`
  # module is kept out of the import list (file left in the tree
  # for reference until marc confirms the switch).
  #
  # Layer: `overlay` for the floating toasts (above even fullscreen
  # windows, mako used `top`), `top` for the control center drawer
  # so the marcbar hotspot on the top edge still wins. The drawer
  # is toggled with Mod+N (see modules/home/niri) or
  # `swaync-client -t`.
  #
  # Tie-in with the bar: marcbar polls `wpctl`/NM/BT itself and is
  # untouched; the control center widgets here are the notification
  # ones only (title + DND switch + history), no volume/backlight
  # sliders duplicating the bar popovers.
  services.mako.enable = lib.mkForce false;

  services.swaync = {
    enable = true;

    settings = {
      positionX = "right";
      positionY = "top";
      layer = "overlay";
      control-center-layer = "top";
      layer-shell = true;
      cssPriority = "user";

      # Drawer margins: 10px on every side, same gap mako had.
      control-center-margin-top = 10;
      control-center-margin-bottom = 10;
      control-center-margin-right = 10;
      control-center-margin-left = 10;

      fit-to-screen = true;
      control-center-width = 380;
      notification-window-width = 360;

      # The glide. 250ms is the native slide-in/out of the toast
      # list (AnimatedList); `style.css` adds the opacity fade and
      # the control-center drawer entrance on top of it.
      transition-time = 250;

      # Same timeouts as the old mako settings (default 7s, low 5s,
      # critical sticky until dismissed).
      timeout = 7;
      timeout-low = 5;
      timeout-critical = 0;

      # Apple notification sound on every received notification.
      # SwayNC runs only the first matching script, hence one entry
      # per urgency level, all playing the same file. `run-on` stays
      # at the default ("receive") so the sound fires when the toast
      # appears, not when marc clicks an action. Known limit: the
      # hook also fires while DND is on (SwayNC has no DND gate for
      # scripts), so the sound can ring for a silent toast; turn the
      # sound off by removing this block.
      scripts = {
        apple-sound-critical = {
          urgency = "Critical";
          exec = playSound;
        };
        apple-sound-normal = {
          urgency = "Normal";
          exec = playSound;
        };
        apple-sound-low = {
          urgency = "Low";
          exec = playSound;
        };
      };

      widgets = [
        "title"
        "dnd"
        "notifications"
      ];
    };

    # Catppuccin Mocha + lavender, Inter 14px (macOS look: Inter is
    # the FOSS stand-in for SF Pro).
    # SwayNC loads its packaged CSS first, then this file on top
    # (cssPriority = "user"), so only the deltas from the packaged
    # sheet would be needed; the full theme is kept so the drawer
    # widgets (title/DND) are styled too. `mkForce`: the catppuccin
    # home module (imported in users/marc/home.nix) also defines
    # `services.swaync.style` (its own mocha.css derivation) whenever
    # swaync is enabled, hence the priority override.
    style = lib.mkForce ./style.css;
  };

  # `swaync-client` on PATH so the Mod+N bind and shell one-liners
  # resolve it by name. The package itself is pulled in by the
  # services.swaync module; this only documents the CLI surface.
  home.packages = [
    pkgs.swaynotificationcenter
    pkgs.inter
    # `pw-play` for the notification sound hook above. pipewire is
    # already the system audio server; this only puts the player on
    # marc's PATH (the hook uses the absolute store path anyway).
    pkgs.pipewire
  ];
}
