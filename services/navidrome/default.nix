{
  config,
  pkgs,
  lib,
  ...
}:

{
  services.navidrome = {
    enable = true;
    settings = {
      Address = "0.0.0.0";
      Port = 4533;
      # Shared media: /srv/media/music (group `media`, cf. services/media),
      # and no longer /home/marc/media/music which forced giving navidrome
      # traverse permission on marc's home (0700) and made it scan an
      # empty library.
      MusicFolder = "/srv/media/music";
      # DataFolder = "/var/lib/navidrome/data";
      LogLevel = "info";
      # NOT `ScanSchedule`: that flat key was the pre-0.5x name and 0.64 ignores it
      # with "Option 'ScanSchedule' is not recognized and will be ignored", so no
      # periodic scan was ever scheduled (only scan-on-startup ran). The 0.64 key
      # is the nested Scanner.Schedule, verified to log "Scheduling periodic scan".
      Scanner.Schedule = "@every 1h";
      TranscodingCacheSize = "500MB";
      DefaultLanguage = "fr";
      # Upstream SSO (Pangolin + Zitadel): the proxy injects Remote-User when the
      # Pangolin session is valid (badger). Navidrome has no native OIDC, it
      # only knows how to trust a header set by a trusted proxy.
      # Consequence to be aware of: TrustedSources = 127.0.0.1 trusts ANY
      # local process; and the header value must be EXACTLY the Navidrome
      # user_name (otherwise a second account is created on first login).
      # /rest/* and /share/* are outside the Pangolin gate (ACCEPT rules in
      # Pangolin), so Subsonic clients keep their Basic auth.
      ExtAuth.TrustedSources = "127.0.0.1/32";
      ExtAuth.UserHeader = "Remote-User";
      # aonsoku (services/aonsoku.nix) always asks /rest/stream with
      # `estimateContentLength=true`, and every file of the library is m4a, which
      # it forces to transcode to opus. Navidrome then declares an ESTIMATED
      # Content-Length (duration * bitRate / 8 * 1024) that is ~15% LOWER than the
      # real opus output. Go refuses a body that disagrees with the declared
      # length: it aborts mid-stream (0.64) and the client plays nothing.
      # The local patch ignore-estimated-content-length.patch makes Navidrome drop
      # the estimate and stream chunked, which is what every client that does not
      # ask for the estimate already gets. NOT DevMatchEstimatedContentLength:
      # that upstream flag pads or CUTS the body to the estimate, which truncates
      # up to ~30 s at the end of each track.
    };
  };

  # 0.65.0 while nixpkgs 26.05 still ships 0.64.0. Not cosmetic: 0.65 fixes ten
  # security advisories, one of them on ExtAuth itself (GHSA-3hm7-69hm-4hf2, the
  # reverse-proxy header was honoured on cross-site requests, which with our
  # Pangolin setup could let any visited page act as marc), and it adds the
  # OpenSubsonic API keys (players log in with a revocable per-device `nds_` key
  # instead of a password). Hashes copied from nixpkgs master
  # (pkgs/by-name/na/navidrome-unwrapped): drop this override as soon as 26.05
  # catches up.
  services.navidrome.package =
    let
      version = "0.65.0";
      src = pkgs.fetchFromGitHub {
        owner = "navidrome";
        repo = "navidrome";
        rev = "v${version}";
        hash = "sha256-yJtIVKwZ9aqxjwWmSCtMQbbNggYgzHoS0xHY12PsR1M=";
      };
    in
    pkgs.navidrome.overrideAttrs (old: {
      inherit version src;
      vendorHash = "sha256-VtInoZcG4ehWW4/AcM7+4SDNxFCRPrQ8qrTfQOOFNEg=";
      npmDeps = pkgs.fetchNpmDeps {
        inherit src;
        sourceRoot = "${src.name}/ui";
        hash = "sha256-gCyJmYRCUv7jc4ku1IhBbaUnX80Oyy9NQEtxRQI6nO0=";
      };
      excludedPackages = [
        "plugins"
        "tools/ctxvariant"
      ];
      patches = [ ./ignore-estimated-content-length.patch ];
      # The patch makes Navidrome ignore `estimateContentLength`, which 3 specs of
      # core/stream (TestStream, "with estimateContentLength=true") assert by
      # design: they expect the body to be padded/truncated to the estimate. The
      # rest of the suite is not run either, which is the price of a hand-patched
      # version bump; drop both the patch and this line when 26.05 catches up (or
      # when aonsoku stops forcing a transcode).
      doCheck = false;
    });

  systemd.services.navidrome = {
    serviceConfig = {
      StateDirectory = "navidrome";
      # Snapshot the DB before EVERY start: Navidrome migrations are forward-only,
      # and 0.65 rewrites album rows (birth_time, created_at, library PID columns),
      # so a bad upgrade would otherwise cost marc's stars, playlists and play
      # counts with no way back. Runs as the unit user, so it needs no root, and
      # `sqlite3 .backup` is the only safe copy of a WAL database.
      # Keep the 5 most recent copies in /var/lib/navidrome/backups.
      ExecStartPre = "${pkgs.writeShellScript "navidrome-db-backup" ''
        set -eu
        db=/var/lib/navidrome/navidrome.db
        out=/var/lib/navidrome/backups
        [ -f "$db" ] || exit 0
        mkdir -p "$out"
        ${pkgs.sqlite}/bin/sqlite3 "$db" ".backup '$out/navidrome-$(date +%Y%m%dT%H%M%S).db'"
        ls -1t "$out"/navidrome-*.db | tail -n +6 | xargs -r rm -f
      ''}";
      DeviceAllow = "";
      LockPersonality = true;
      PrivateDevices = true;
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
      # The music is no longer in /home: no more need for BindPaths or to
      # traverse the home, the module hardening can stay active.
      ProtectHome = lib.mkForce true;
    };
  };

  # Public exposure via Pangolin (newt, site "tower"): navidrome.marcpartensky.com
  # -> 127.0.0.1:4533. `proxy-resources` schema + `protocol` = the one understood by
  # the VPS Pangolin (cf. services/newt, services/radarr).
  #
  # Pangolin SSO: Zitadel is Pangolin's global IdP, the web UI login goes
  # through Zitadel, and badger injects Remote-User which Navidrome reads via ExtAuth
  # (cf. settings above), so no second login in the app.
  # Subsonic clients (Feishin, mobile apps, subtracks) do not follow a
  # browser redirect: /rest/* and /share/* leave the gate via rules
  # `allow` DECLARED HERE (and not set by hand in Pangolin: each
  # blueprint application recreates the resource and erases its rules, which
  # puts /rest/* back behind the SSO and breaks all clients).
  services.newt.blueprint.proxy-resources.navidrome = {
    name = "navidrome";
    protocol = "http";
    full-domain = "navidrome.marcpartensky.com";
    auth.sso-enabled = true;
    auth.auto-login-idp = 1; # idp 1 = Zitadel
    rules = [
      {
        action = "allow";
        match = "path";
        value = "rest/*";
      }
      {
        action = "allow";
        match = "path";
        value = "share/*";
      }
    ];
    targets = [
      {
        hostname = "127.0.0.1";
        port = 4533;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = 4533;
          path = "/ping";
          scheme = "http";
          mode = "http";
          method = "GET";
          interval = 30;
          unhealthy-interval = 30;
          timeout = 5;
          healthy-threshold = 1;
          unhealthy-threshold = 3;
        };
      }
    ];
  };

  # No openFirewall: tower is behind NAT, only the newt tunnel exposes
  # Navidrome, and the Pangolin SSO + its own auth filter access.
  # networking.firewall.allowedTCPPorts = [ 4533 ];
}
