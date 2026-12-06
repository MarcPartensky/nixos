{
  config,
  pkgs,
  ...
}:

# Jellyfin on the LAPTOP: a second, independent instance.
#
# It cannot reuse services/jellyfin (tower): that module is tower-specific
# (AMD VA-API on /dev/dri/renderD128, the /srv/media ZFS tree, the Zitadel
# SSO-Auth plugin, the Pangolin blueprint for jellyfin.marcpartensky.com).
# The laptop has an NVIDIA RTX 3060 shared with llama-swap and tts-mcp, no
# media tree, and no public exposure: this instance is a plain local server
# on 8096, reachable on the LAN and on the tailnet (100.64.0.4:8096).
#
# The startup wizard is closed by a oneshot fed from the sops-held admin
# password. Without it the first visitor of http://<laptop>:8096 becomes the
# administrator, and on this host that visitor could be a LAN client or the
# agent itself. The account is "marc", the same name as on tower.
let
  port = 8096;
in
{
  services.jellyfin = {
    enable = true;
    dataDir = "/var/lib/jellyfin";
  };

  # Admin password of this instance only. Deliberately not shared with
  # tower's: the two servers have separate user databases, and a leaked
  # password must not open both. The file lists tower + laptop as age
  # recipients (cf. .sops.yaml).
  sops.secrets.jellyfin_laptop_admin_password = {
    sopsFile = ../../secrets/jellyfin-laptop.yml;
    owner = "root";
    mode = "0400";
  };

  # The wizard API is the only non-interactive way to create the first
  # account: POST /Startup/Configuration, /Startup/User, /Startup/RemoteAccess,
  # then /Startup/Complete (cf. skill nixos-media-stack). Idempotent: a
  # completed wizard is left alone, so a later boot never resets the account.
  systemd.services.jellyfin-admin-setup = {
    description = "Complete the Jellyfin startup wizard with the admin account";
    wantedBy = [ "multi-user.target" ];
    wants = [ "jellyfin.service" ];
    after = [
      "jellyfin.service"
      "sops-install-secrets.service"
    ];
    path = with pkgs; [
      curl
      jq
      coreutils
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      base=http://127.0.0.1:${toString port}

      info=""
      for _ in $(seq 1 90); do
        if info=$(curl -sf "$base/System/Info/Public"); then
          break
        fi
        sleep 2
      done
      if [ -z "$info" ]; then
        echo "Jellyfin did not answer on $base within 180 s" >&2
        exit 1
      fi
      if [ "$(printf '%s' "$info" | jq -r '.StartupWizardCompleted')" = "true" ]; then
        echo "startup wizard already completed, nothing to do"
        exit 0
      fi

      curl -sf -X POST "$base/Startup/Configuration" \
        -H 'Content-Type: application/json' \
        -d '{"UICulture":"fr-FR","MetadataCountryCode":"FR","PreferredMetadataLanguage":"fr"}'

      # GET /Startup/User materialises the default first account ("jellyfin")
      # in a fresh data dir. Without it the POST below answers 404 and the
      # wizard stays open, which is exactly how the first version of this
      # unit failed (verified 04/12/2026 on a blank /var/lib/jellyfin).
      curl -sf "$base/Startup/User" >/dev/null || true

      password=$(cat ${config.sops.secrets.jellyfin_laptop_admin_password.path})
      jq -n --arg name marc --arg password "$password" '{Name:$name,Password:$password}' \
        | curl -sf -X POST "$base/Startup/User" \
            -H 'Content-Type: application/json' -d @-

      curl -sf -X POST "$base/Startup/RemoteAccess" \
        -H 'Content-Type: application/json' \
        -d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}'

      curl -sf -X POST "$base/Startup/Complete"
      echo "startup wizard completed, admin account: marc"
    '';
  };

  # LAN clients (Roku, phone) and the tailnet hit the same port. 7359/udp is
  # automatic server discovery, which the phone and TV apps use.
  networking.firewall = {
    allowedTCPPorts = [ port ];
    allowedUDPPorts = [ 7359 ];
  };
}
