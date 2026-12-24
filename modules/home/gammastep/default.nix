{config, lib, pkgs, ...}: let
  # gammastep has no IP-based provider: redshift/gammastep only know a fixed
  # latitude/longitude, or GeoClue2, which locates through a WiFi-scan database
  # and a session agent that this session does not run. The screen therefore
  # follows the location of the public IP, so a move or a trip never leaves the
  # night ramp on the coordinates of the old city.
  #
  # Both providers answer "lat,lon" (ipinfo through /loc, ipapi through
  # /latlong) and gammastep wants "lat:lon". ipapi answers 429 once a machine
  # has asked it too often, hence a second provider before the cached answer.
  ipLocation = pkgs.writeShellApplication {
    name = "gammastep-ip";
    runtimeInputs = [pkgs.curl pkgs.gammastep];
    text = ''
      providers=(
        https://ipinfo.io/loc
        https://ipapi.co/latlong/
      )
      # Last known good location, so a login without network still has one.
      cache="''${XDG_CACHE_HOME:-$HOME/.cache}/gammastep/location"
      fallback="40.68,-74.00" # NYC, overwritten by the first successful query

      is_coords() {
        case "$1" in
          [0-9-]*,[0-9.-]*) return 0 ;;
          *) return 1 ;;
        esac
      }

      loc=""
      for url in "''${providers[@]}"; do
        answer="$(curl -fsS --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        if is_coords "$answer"; then
          loc="$answer"
          mkdir -p "$(dirname "$cache")"
          printf '%s\n' "$loc" >"$cache"
          break
        fi
      done

      if [ -z "$loc" ] && [ -r "$cache" ]; then
        loc="$(tr -d '[:space:]' <"$cache")"
      fi
      if ! is_coords "$loc"; then loc="$fallback"; fi

      exec gammastep -v -c ${config.xdg.configHome}/gammastep/config.ini -l "''${loc/,/:}"
    '';
  };
in {
  services.gammastep = {
    enable = true;
    # Fallback coordinates only; the live ones are resolved from the IP below.
    provider = "manual";
    latitude = 40.68;
    longitude = -74.0;
    settings.general = {
      # Screen brightness of the day and of the night
      brightness-day = 1.0;
      brightness-night = 0.6;
      # Pin the output explicitly: gammastep fails silently (only a journal
      # warning, unit stays green) when the compositor refuses a gamma ramp,
      # so verbose logging above keeps a failure visible in journalctl.
      adjustment-method = "wayland";
    };
  };

  systemd.user.services.gammastep.Service = {
    ExecStart = lib.mkForce "${ipLocation}/bin/gammastep-ip";
    # Re-resolve the IP every 6 h: a move would otherwise keep the previous
    # city's sun until the next login (RuntimeMaxSec ends the unit and the
    # module's Restart=on-failure brings it back with fresh coordinates).
    RuntimeMaxSec = "6h";
  };
}
