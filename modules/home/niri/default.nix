{
  pkgs,
  lib,
  inputs,
  hostName ? "tower",
  ...
}: let
  # niri is pinned to the git build (niri-unstable) instead of pkgs.niri: the
  # 26.04 release ignores keys coming from a virtual keyboard for its own binds,
  # which is exactly what a remote session (wayvnc/RFB) sends. Fixed upstream in
  # niri-wm/niri#4548, unreleased so far. The pin lives in flake.nix.
  niriPkg = inputs.niri.packages.${pkgs.stdenv.hostPlatform.system}.niri-unstable;

  # --- SCREENSHOTS CONFIGURATION ---
  screenshotDir = "~/media/screenshots";
  # Format: Year-Month-Day_Hour-Min-Sec (e.g. 2024-05-20_14-30-05)
  screenshotFormat = "$(date +%Y-%m-%d_%H-%M-%S).png";

  # The workspace stack (app -> row) shared with the macOS OmniWM module.
  # Imported, not duplicated: see modules/shared/desktop-workspaces.nix.
  desktopWorkspaces = import ../../shared/desktop-workspaces.nix;

  # Brightness stepper bound to XF86MonBrightnessUp/Down (Fn+F8/F9 on the
  # laptop). flock serializes rapid presses so no step is lost to the
  # read-modify-write race; 5% steps so a single press is visible. Goes
  # through brightnessctl: a direct write to /sys/class/backlight/*/brightness
  # is refused on the laptop because the 0664 video udev rule in
  # profiles/common never fires there (it matches on ATTR{brightness}, an
  # attribute the intel_backlight uevent does not carry; measured: the file
  # stays root:root 0644 while brightnessctl, setgid video upstream, writes
  # fine as marc). Every step also saves the new value to the state file,
  # and `restore` (run by the brightness-restore user service at login,
  # laptop only) reapplies it: systemd-backlight only saves on a clean
  # shutdown, so a reboot or a crash would otherwise reset the panel to
  # the driver default. A missing state file is seeded with the current
  # value.
  brightnessStep = pkgs.writeShellScriptBin "brightness-step" ''
    set -eu
    lock="''${BRIGHTNESS_STEP_LOCK:-/tmp/niri-brightness.lock}"
    exec 9>"$lock"
    flock 9
    state="''${BRIGHTNESS_STEP_STATE:-''${XDG_STATE_HOME:-$HOME/.local/state}/niri-brightness}"
    mkdir -p "$(dirname "$state")" 2>/dev/null || true
    cur="$(brightnessctl g)"
    max="$(brightnessctl m)"
    step=$(( (max + 19) / 20 ))
    case "''${1:-}" in
      up)   val=$(( cur + step ));;
      down) val=$(( cur - step ));;
      restore)
        if [ -f "$state" ]; then
          val="$(cat "$state")"
        else
          printf '%s\n' "$cur" > "$state" 2>/dev/null || true
          exit 0
        fi
        case "$val" in (*[!0-9]*|"") exit 0;; esac
        ;;
      *) echo "usage: brightness-step up|down|restore" >&2; exit 2;;
    esac
    [ "$val" -gt "$max" ] && val="$max"
    [ "$val" -lt 1 ] && val=1
    brightnessctl s "$val" >/dev/null
    if [ "''${1:-}" != "restore" ]; then
      printf '%s\n' "$val" > "$state" 2>/dev/null || true
    fi
  '';
in {
  # Make sure niri and alacritty are installed
  home.packages = with pkgs; [
    pkgs.alacritty
    niriPkg
    pkgs.xwayland-satellite

    # Your "separate" script
    (writeShellScriptBin "niri-reset" ''
      ${bluez}/bin/bluetoothctl devices | cut -f2 -d' ' | while read -r uuid; do
        ${bluez}/bin/bluetoothctl connect "$uuid"
      done
      systemctl restart NetworkManager
    '')

    # Brightness stepper + restore (see brightnessStep in the let block).
    brightnessStep
  ];

  systemd.user.sessionVariables = {
    DISPLAY = ":0";
    NIXOS_OZONE_WL = "1";
    ELECTRON_OZONE_PLATFORM_HINT = "wayland";
    GDK_BACKEND = "wayland";
    QT_QPA_PLATFORM = "wayland";
    XDG_CURRENT_DESKTOP = "niri";
    XDG_SESSION_TYPE = "wayland";
  };

  # The vkms output ("Virtual-1", cf. boot.kernelModules = ["vkms"] in
  # profiles/tower) only exists so that the session still has a screen to capture
  # when the TV is off, because wayvnc cannot stream a compositor that has no
  # output. Left enabled it sits to the right of HDMI-A-1, and with
  # focus-follows-mouse the pointer crossing the right edge hands it the focus:
  # every workspace-scoped bind (Mod+H/J/K/L, Mod+1..9, Mod+Shift+arrows...) then
  # acts on that invisible empty workspace and looks dead, while global binds
  # (Mod+Space overview, Mod+D) keep working. So: real screen connected -> the
  # virtual one is turned off; real screen gone -> it comes back as a fallback.
  systemd.user.services.virtual-output-fallback = {
    Unit = {
      Description = "Keep the vkms virtual output off while a real screen is connected";
      After = ["graphical-session.target"];
      PartOf = ["graphical-session.target"];
    };
    Service = {
      ExecStart = "${pkgs.writeShellScript "virtual-output-fallback" ''
        while :; do
          socket=$(ls "$XDG_RUNTIME_DIR"/niri.wayland-*.sock 2>/dev/null | head -n 1)
          if [ -n "$socket" ]; then
            connector=disconnected
            for file in /sys/class/drm/card*-HDMI-A-*/status; do
              [ "$(cat "$file" 2>/dev/null)" = connected ] && connector=connected && break
            done
            if [ "$connector" = connected ]; then wanted=off; else wanted=on; fi
            NIRI_SOCKET=$socket ${niriPkg}/bin/niri msg output Virtual-1 "$wanted" \
              > /dev/null 2>&1
          fi
          sleep 3
        done
      ''}";
      Restart = "always";
      RestartSec = 2;
    };
    Install.WantedBy = ["graphical-session.target"];
  };

  # A TV is read from the couch, so it needs a bigger zoom than a desk monitor
  # of the same resolution. This watcher recognises one by the physical size it
  # announces (EDID), whatever the machine (tower, laptop) and the connector
  # (HDMI, or DP through a USB-C adapter), then derives the scale from its
  # resolution to get about 1920x1080 logical, so text keeps the same apparent
  # size: 4K -> 2, 1440p -> 1.25, 1080p -> 1 (4 in 4K is far too big for marc
  # on his 55", 24/12/2026). The video mode is never touched. A fixed block per
  # connector does not work: the same TV is HDMI-A-1 on tower and HDMI-A-4 on
  # the laptop.
  #   - 40" and more: TV.
  #   - no usable size (projector, or EDID giving only an aspect ratio, which
  #     reads as a few inches): TV when on HDMI.
  #   - anything else, built-in panels included: left to niri and to the
  #     `outputs` below. The 32S331 has its own block there.
  # It enforces the value: to try another scale by hand, stop the unit first.
  systemd.user.services.tv-auto-scale = {
    Unit = {
      Description = "Zoom TVs according to their size and resolution";
      After = ["graphical-session.target"];
      PartOf = ["graphical-session.target"];
    };
    Service = {
      ExecStart = "${pkgs.writeShellScript "tv-auto-scale" ''
        while :; do
          socket=$(ls "$XDG_RUNTIME_DIR"/niri.wayland-*.sock 2>/dev/null | head -n 1)
          if [ -n "$socket" ]; then
            export NIRI_SOCKET=$socket
            # Prints "<output> <scale>" for the TVs whose scale is wrong.
            ${niriPkg}/bin/niri msg --json outputs 2>/dev/null | ${pkgs.jq}/bin/jq -r '
              .[]
              | select(.name | test("^(eDP|LVDS|DSI|Virtual)") | not)
              | select(.model != "32S331")
              | select(.current_mode != null and .logical != null)
              | (.physical_size // [0, 0]) as $mm
              | (($mm[0] * $mm[0] + $mm[1] * $mm[1] | sqrt) / 25.4) as $inches
              | select($inches >= 40
                  or ($inches < 10 and (.name | startswith("HDMI"))))
              | .modes[.current_mode] as $m
              | ([$m.width / 1920, $m.height / 1080] | min) as $raw
              | ([($raw * 4 | round) / 4, 1] | max) as $scale
              | select(.logical.scale != $scale)
              | "\(.name) \($scale)"
            ' | while read -r output scale; do
              echo "$output: scale $scale"
              ${niriPkg}/bin/niri msg output "$output" scale "$scale" > /dev/null
            done
          fi
          sleep 3
        done
      ''}";
      Restart = "always";
      RestartSec = 2;
    };
    Install.WantedBy = ["graphical-session.target"];
  };

  # Restore the brightness saved by brightness-step at login (laptop only:
  # tower has no backlight device, the script exits 0 without one). Runs
  # before niri starts; a missing state file is seeded with the value the
  # driver picked at boot, so the first login after this lands is a no-op.
  systemd.user.services.brightness-restore =
    lib.optionalAttrs (hostName == "laptop") {
      Unit = {
        Description = "Restore the brightness saved by the Fn keys";
        After = ["graphical-session-pre.target"];
        PartOf = ["graphical-session.target"];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${brightnessStep}/bin/brightness-step restore";
      };
      Install.WantedBy = ["graphical-session.target"];
    };

  xdg.portal = {
    enable = true;
    config.common.default = "gtk";
    extraPortals = with pkgs; [
      xdg-desktop-portal-gtk # fallback UI
      xdg-desktop-portal-gnome
    ];
  };

  dconf.settings = {
    "org/gnome/desktop/interface" = {
      color-scheme = "prefer-dark";
    };
  };

  # Make sure the user dbus services are there
  #services.dbus.enable = true;
  home.sessionVariables = {
    # Force Electron/Chromium to use Wayland
    NIXOS_OZONE_WL = "1";
    # Tell Qt apps to use wayland
    QT_QPA_PLATFORM = "wayland";
    # Tell SDL apps to use wayland
    SDL_VIDEODRIVER = "wayland";
    # For Mozilla (if needed)
    MOZ_ENABLE_WAYLAND = "1";
    # Standard XDG variables
    XDG_SESSION_TYPE = "wayland";
    XDG_CURRENT_DESKTOP = "niri";
    GTK_IS_WIDGET = 0;
  };

  programs.niri = {
    package = niriPkg;
    settings = {
      outputs = {
        "eDP-1" = {
          mode = {
            width = 1920;
            height = 1080;
            refresh = 60.027;
          };
          position = {
            x = 0;
            y = 0;
          };
        };

        "DP-1" = {
          mode = {
            width = 2560;
            height = 1440;
            refresh = 59.951;
          };
          position = {
            x = -320;
            y = -1440;
          };
        };
        "Technical Concepts Ltd 32S331 Unknown" = {
          scale = 1.5;
        };

        # No entry for the TVs: their scale is computed from the screen plugged
        # in, see systemd.user.services.tv-auto-scale.
      };

      prefer-no-csd = true; # no bar

      # The shortcut overlay at startup goes away (marc knows his binds);
      # it stays reachable on demand with Mod+Shift+Slash.
      hotkey-overlay.skip-at-startup = true;

      input.keyboard.xkb = {
        layout = "fr";
        variant = "us"; # "us" to have the qwerty layout but typed FR
        # niri sets its own xkb map from this block, so the NixOS
        # fallback (caps:escape in profiles/common) never reaches the
        # Wayland session unless it is declared here too. keyd already
        # remaps Caps Lock below the compositor, this is the second
        # layer in case keyd is ever unloaded.
        options = "caps:escape";
      };

      input = {
        mod-key = "Super";
        # mod-key-nested = "Alt";
        mod-key-nested = "Super";
      };

      binds =
        {
          # --- Vim navigation ---
          # Columns (Left / Right)
          "Mod+H".action.focus-column-left = [];
          "Mod+L".action.focus-column-right = [];

          # Workspaces (Next / Previous)
          "Mod+J".action.focus-workspace-down = [];
          "Mod+K".action.focus-workspace-up = [];

          # --- Existing navigation ---
          "Mod+Q".action.close-window = [];
          "Mod+Left".action.focus-column-left = [];
          "Mod+Right".action.focus-column-right = [];
          "Mod+Up".action.focus-window-or-monitor-up = [];
          "Mod+Down".action.focus-window-or-monitor-down = [];
          "Mod+Shift+E".action.quit = [];
          "Mod+Space".action.toggle-overview = [];

          # --- Applications ---
          # Walker asks the resident elephant daemon for entries (D-Bus), so
          # Mod+D is a show call, not a cold GTK + .desktop rescan like wofi.
          "Mod+D".action.spawn = "walker";
          # Notification history drawer (swaync-client also on PATH):
          # toggle the control-center panel with the latest toasts.
          "Mod+N".action.spawn = ["swaync-client" "-t"];
          "Mod+Return".action.spawn = "alacritty";
          "Mod+F".action.spawn = "librewolf";
          "Mod+B".action.spawn = ["gtk-launch" "blueberry"];
          "Alt+L".action.spawn = "nautilus";

          # --- Window management ---
          "Mod+R".action.spawn = ["niri-reset"];
          "Mod+M".action.maximize-column = [];
          "Mod+V".action.toggle-window-floating = [];
          "Mod+C".action.close-window = [];
          "Mod+T".action.set-column-width = "50%";
          "Mod+Y".action.set-column-width = "33%";
          "Super+Shift+C".action.close-window = [];
          "Super+Shift+Q".action.quit.skip-confirmation = true;

          # PRINT: Direct -> Folder + Clipboard (Automatic)
          "Print".action.spawn = [
            "sh"
            "-c"
            "grim -g \"$(slurp)\" - | tee ${screenshotDir}/${screenshotFormat} | wl-copy"
          ];

          # MOD + PRINT: Edit -> Satty (Interactive)
          # Satty then lets you choose to save or copy via its interface
          "Mod+Print".action.spawn = [
            "sh"
            "-c"
            "grim -g \"$(slurp)\" - | satty -f - --output-filename ${screenshotDir}/${screenshotFormat}"
          ];

          # --- Multimedia ---
          "Prior".action.spawn = "wl-copy";
          "Next".action.spawn = "wl-paste";
          "Alt+D".action.spawn = ["playerctl" "-p" "spotify" "next"];
          "Alt+S".action.spawn = ["playerctl" "-p" "spotify" "previous"];
          "Alt+K".action.spawn = ["playerctl" "-p" "spotify" "play-pause"];
          "Alt+W".action.spawn = ["auto-wallpaper"];

          # --- Hardware ---
          "XF86AudioRaiseVolume".action.spawn = ["wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" "2%+"];
          "XF86AudioLowerVolume".action.spawn = ["wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" "2%-"];
          "XF86AudioMute".action.spawn = ["wpctl" "set-mute" "@DEFAULT_AUDIO_SINK@" "toggle"];
          # Brightness: 5% steps through the flocked brightness-step helper
          # below. Plain brightnessctl +/-1% steps are imperceptible per
          # press, and rapid presses race (read-modify-write) so most steps
          # are lost; the laptop's Fn+F8/F9 (KEY_BRIGHTNESSDOWN/UP, verified
          # live on the HASEE) then felt dead. allow-when-locked so the keys
          # also work with the screen locked. The helper goes through
          # brightnessctl (setgid video upstream) and saves every step, so
          # the level survives a reboot; see brightnessStep in the let block.
          "XF86MonBrightnessUp" = {
            allow-when-locked = true;
            action.spawn = ["brightness-step" "up"];
          };
          "XF86MonBrightnessDown" = {
            allow-when-locked = true;
            action.spawn = ["brightness-step" "down"];
          };
        }
        # Laptop (HASEE / Clevo NH5x_7xDPx): F8/F9 carry the brightness icons
        # but only emit KEY_BRIGHTNESSDOWN/UP with Fn held. Bound bare so that
        # no Fn is needed; Ctrl/Shift/Alt+F8/F9 still reach the applications.
        // lib.optionalAttrs (hostName == "laptop") {
          "F8" = {
            allow-when-locked = true;
            action.spawn = ["brightness-step" "down"];
          };
          "F9" = {
            allow-when-locked = true;
            action.spawn = ["brightness-step" "up"];
          };
        }
        # Same idea for the volume (Fn+F5/F6 on this chassis). `-l 1.0` caps F6
        # at 100%: without it wpctl keeps climbing past it into distortion.
        // lib.optionalAttrs (hostName == "laptop") {
          "F5" = {
            allow-when-locked = true;
            action.spawn = ["wpctl" "set-volume" "@DEFAULT_AUDIO_SINK@" "2%-"];
          };
          "F6" = {
            allow-when-locked = true;
            action.spawn = ["wpctl" "set-volume" "-l" "1.0" "@DEFAULT_AUDIO_SINK@" "2%+"];
          };
        }
        // lib.attrsets.mergeAttrsList (map (
          i: let
            ws = toString i;
          in {
            "Alt+${ws}".action.move-window-to-workspace = i;
            "Mod+${ws}".action.focus-workspace = i;
          }
        ) [1 2 3 4 5 6 7 8 9]);

      # Automatic startup. One row per app type (see the workspace stack
      # below): alacritty on 1, zen on 2, and on 3 the agent harness plus the
      # music client. Spotify is NOT spawned any more (marc, 22/12/2026): the
      # laptop gets hermes-desktop + supersonic instead, tower keeps spotify
      # and does not spawn the two laptop-only apps (my.hermesDesktop is
      # enabled there too, but its window stays manual on tower).
      spawn-at-startup =
        [
          {argv = ["${pkgs.xdg-desktop-portal}/libexec/xdg-desktop-portal"];}
          {argv = ["dbus-update-activation-environment" "--systemd" "all"];}
          {argv = ["systemctl" "--user" "import-environment" "PATH" "WAYLAND_DISPLAY" "XDG_CURRENT_DESKTOP"];}
          {argv = ["xwayland-satellite" ":"];}

          {argv = ["alacritty"];}
          {argv = ["zen"];}
        ]
        ++ lib.optional (hostName == "laptop") {argv = ["hermes-desktop"];}
        ++ lib.optional (hostName == "laptop") {argv = ["supersonic"];}
        ++ lib.optional (hostName == "laptop") {argv = ["element-desktop"];}
        ++ lib.optional (hostName != "laptop") {argv = ["spotify"];};

      overview.zoom = 0.2;

      # NOTE: frosted-glass blur for the ironbar layer is phase 2. The
      # pinned niri-flake submodule for layer-rules has no
      # `background-effect` option yet (niri 26.04 accepts it in raw
      # KDL), so the bar relies on its translucent CSS background.
      input.mouse.natural-scroll = true;
      input.focus-follows-mouse.enable = true;

      outputs = {
        "eDP-1" = {
          enable = true;
          scale = 1;
        };
      };

      # A few visual tweaks so you do not get lost
      layout = {
        default-column-width = {
          # proportion = 0.33;
          proportion = 0.5;
        };
        border.enable = false;
        focus-ring.enable = false;
        shadow.enable = true;
      };

      # Workspace stack: one row per kind of work, shared with OmniWM through
      # modules/shared/desktop-workspaces.nix (niri: app-id regexes, macOS:
      # bundle ids). 1 terminals, 2 the browser, 3 music + agent harnesses,
      # 4 the CDP browser and the messaging apps, 6 mail.
      window-rules =
        lib.concatMap
        (row: [
          (
            {
              matches = map (appId: {app-id = appId;}) row.niriAppIds;
              open-on-workspace = row.workspace;
            }
            // lib.optionalAttrs (row.maximized or false) {
              open-maximized = true;
            }
          )
        ])
        desktopWorkspaces
        # One border colour per Claude account, same colours as the icons
        # (modules/nixos/claude-desktop).
        ++ lib.mapAttrsToList
        (appId: color: {
          matches = [{app-id = "^com\\.anthropic\\.${appId}$";}];
          draw-border-with-background = false;
          border = {
            enable = true;
            width = 3;
            active.color = color;
            inactive.color = "${color}80";
          };
        })
        {
          Claude = "#d97757";
          Claud2 = "#5b45d9";
        }
        ++ [
          {
            matches = [{is-active = false;}];
            shadow = {
              enable = true;
              softness = 10;
              spread = 2;
              color = "#00000044";
            };
          }
        ];
    };
  };
}
