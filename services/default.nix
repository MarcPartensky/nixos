{
  pkgs,
  config,
  ...
}: {
  imports = [
    ./nextcloud
    ./cpu-priority
    ./postgres
    # Browser hook lab (BeEF): operator console on
    # beef.marcpartensky.com (Pangolin SSO), lure served by a fast Cloudflare
    # tunnel. The module carries the three units (filter, tunnel, beef) and the
    # Pangolin resource. See services/beef/default.nix.
    ./beef
    # CS 1.6 dedicated server (HLDS, SteamCMD app 90) behind a Sablier door:
    # the control page wakes on HTTP, the game runs on UDP 27015 tailnet-only
    # and stops itself when empty. See services/cs16/default.nix.
    ./cs16
    # The in-house MCP servers (shorturl, meetup, mac, roku...) are NOT
    # imported here: their code is mounted by modules/nixos/mcp-host from the
    # .py files, and their binary remains available as a flake output
    # (`nix build .#shorturl-mcp`). Keeping them as a module only added an
    # `environment.systemPackages` for them, hence a package evaluation at each host
    # eval for a binary that no one called anymore.
    # An in-house MCP still in stdio (shlink in Rust, arena-elo, username-recon,
    # share, tts) keeps its module: it is its mcpServers declaration that
    # makes it live.
    # Encrypted backups of tower (pqbox: ML-KEM-768): three tiers,
    # core timers (daily) and volume (weekly). Details in the module.
    ./backup-pqbox
    # ./vaultwarden  # NO: the vault no longer lives on tower or on the laptop.
    # Single source of truth = the anywhere VPS instance (anywhere profile
    # imports ../../services/vaultwarden), served as the short name `vault` by
    # tower's internal proxy (modules/intra-hosts.nix -> 100.64.0.1:8222).
    # The public names vault[.vps].marcpartensky.com are decommissioned.
    # This module being shared, it ran one instance per host and a
    # laptop rebuild recreated a third empty DB. tower keeps the
    # secret of the agent's technical account (services/hermes) for vault-get.sh.
    # The local tower DBs are kept read-only: vw_old_* on the
    # VPS and tower's old DB (to be deleted after verification).
    ./newt
    # Capi "Benchmark" sub-app (Agent Arena Pareto): static page served on
    # loopback 9184 from the Capi tree, public without SSO on
    # benchmark.marcpartensky.com (Pangolin resource in services/newt).
    ./capi-benchmark
    # Remote coupe-circuit of Hugues's PC: relay served on
    # switch.marcpartensky.com (Pangolin, no SSO) that drives the token API
    # running on his Windows PC through a reverse ssh tunnel. The phone app
    # (workspace/hugues-switch-app) logs in with a password and can only ask
    # for Status|On|Off.
    ./hugues-switch
    # thClaws: agent harness in Rust (webapp + CLI), package of the project flake
    # /home/marc/git/thclaws, exposed on thclaws.marcpartensky.com via the
    # newt blueprint above (Pangolin SSO). State on disk, no DB.
    ./thclaws
    # Bookshelf (services/bookshelf): the maintained revival of Readarr, k3s
    # pod on demand (Sablier group `books`). 8088 is the port its own
    # config.xml carries and the pod binds it on loopback (hostNetwork).
    ./bookshelf
    ./radarr
    ./sonarr
    # Playerr: the "Radarr of games" (upstream .NET binary packaged in
    # services/playerr/package.nix). Headless on loopback 8090, library in
    # /srv/media/games, Pangolin SSO on playerr.marcpartensky.com.
    ./playerr
    ./prowlarr
    ./flaresolverr
    ./qbittorrent
    ./rqbit
    ./autossh
    ./wayvnc
    ./cage-firefox
    ./cage-waydroid
    # ./dnscrypt
    ./adguard
    ./matrix
    ./matrix-doublepuppet
    ./matrix-space-logos
    ./matrix-all-chats
    ./matrix-whatsapp
    ./matrix-signal
    ./matrix-discord
    ./matrix-meta
    ./matrix-linkedin
    ./matrix-marc-agent
    # Read-only copies of the bridges' DBs for the agent (E2EE reading):
    # without this the dumps froze on 26/09/2026 and only the first
    # megolm sessions of each portal stayed decryptable.
    ./matrix-dumps
    # Miam: Williamsburg in miniature, walked with friends (Rust + three.js,
    # real OSM town). k3s pod behind a Sablier door, group `miam`, loopback
    # 9181; the image is imported by hand into containerd (see the module).
    ./miam
    # ./matrix-telegram # wait for api_id/api_hash from my.telegram.org
    ./navidrome
    ./aonsoku.nix
    ./jellyfin
    # Camera stream aggregator (tablet, phone...) and a multi-stream web page
    # on cam.marcpartensky.com. See services/go2rtc/default.nix.
    ./go2rtc
    # Documentation platform comparison (5 static generators +
    # Wiki.js 3 on wiki.marcpartensky.com, Zitadel OIDC).
    ./docs-compare
    # Termix (SSH/server panel): k3s pod scaled to zero by Sablier, the old
    # rootless quadlet is retired (services/termix).
    ./termix
    ./capybara
    ./audiobookshelf
    ./media
    ./arr-mcp
    ./tor
    # ./minio
    # ./jupyterhub  # HOST ONLY (tower): declares
    # jupyterhub/secret_token, absent from secrets/common.yml. Imported by
    # profiles/tower, same pattern as ./gotify and ./discord-bot.
    ./hermes
    ./hermes-webui
    # Desktop front served in a browser (the REAL Hermes Desktop renderer)
    # on hermes.marcpartensky.com. See services/hermes-webapp/default.nix:
    # replaces the third-party WebUI on this domain, which stays reachable on loopback.
    ./hermes-webapp
    ./hermes-dashboard
    ./hermes-mobile
    # REAL web terminal on terminal.marcpartensky.com (ttyd + persistent
    # zellij session, Pangolin SSO). It is this domain that served before the Hermes
    # admin panel, moved to dash.marcpartensky.com.
    ./terminal
    # ./discord-bot  # HOST ONLY (tower): the module has no enable
    # option, so importing it here activated it on ALL hosts that import
    # ./services (laptop, laptop-iso). But its discord_bot_env secret only exists
    # in secrets/tower.yml: the laptop build failed with
    # "sops-install-secrets: the key 'discord_bot_env' cannot be found".
    # Moved to profiles/tower/configuration.nix.
    # ./discord-hermes-bridge  # useless: only one gateway per host, the one of the
    # default profile already serves the discord-bridge profile (the unit made
    # a second gateway crash-loop, exit 75 "The host gateway already serves
    # profile 'discord-bridge'"). The Discord cog hits the multiplexed route
    # http://127.0.0.1:8642/p/discord-bridge/v1/chat/completions.
    ./eternal-terminal
    ./nextcloud-mcp
    ./mcp-lan-access
    ./amazon-mcp
    ./hinge-auto
    # ./stalwart-mcp  # imported by profiles/tower only (see the comment
    # in the module: on anywhere the sops key conflicts with services/stalwart)
    # ./gotify  # HOST ONLY (tower): declares the secret
    # gotify_admin_password, absent from secrets/common.yml (so from laptop, deck
    # and anywhere). Same pattern as ./discord-bot: imported by profiles/tower.
    # Gotify <-> Matrix bridge (room "🪽 Hermes"): relay gotify-matrix-relay
    # + provisioning of the Gotify tokens. The Matrix -> Gotify hook is
    # vendored in services/hermes/hooks. See the module for the E2EE pitfalls.
    ./gotify-matrix
    ./zitadel
    # ./zitadel-mcp  # FIXME: zitadel_mcp_env secret missing in zitadel.yml
    # ./roku
    # Dead module: its only content was `mcpServers.roku` in stdio, and
    # services/roku/ is read-only for the agent (mask r--), so it could
    # not be emptied. The server now lives in services/roku-mcp.py,
    # mounted by modules/nixos/mcp-host. To delete the day the ACL becomes
    # writable again; the import is commented out so it does not come back.
    ./codeberg-mcp
    ./ibkr-mcp
    # ./vaultwarden-mcp  # ready and tested (binary + wrapper + secret): to
    # uncomment during a rebuild where cutting hermes-agent is not a problem, since
    # adding an mcpServer regenerates hermes-config.yaml and restarts the gateway.
    # Meanwhile, access goes through ~/.hermes/scripts/vault-get.sh (bw CLI).
    ./gitea
    ./gitea-mcp
    ./openrouter-mcp
    ./reactive-resume
    # Paperclip (paperclip.marcpartensky.com): agent orchestration app, official
    # ghcr image, external Postgres, Sablier door. See the module header.
    ./paperclip
    # Personal Vault (AI Vault): zero-knowledge context store for agents,
    # aivault.marcpartensky.com. k3s pod on loopback 9165 + Pangolin route;
    # the schema and the module live in the project repo
    # (/var/lib/hermes/workspace/personal-vault), copied here because that repo
    # has no flake input yet. The image is built off tower and imported at
    # activation from /var/lib/hermes/personal-vault/personal-vault-oci.tar.
    ./personal-vault
    # Sablier: start the rarely used web services on the first request and stop
    # them once idle (services/sablier). The daemon drives the rootful podman
    # containers; the intra proxy carries the waiting-page middleware.
    ./sablier
    # Crash-loop guard: stops a unit that keeps restarting while burning CPU
    # (systemd's 10 s start limit never fills when each attempt lasts longer)
    # and reports failed/hot units to the Matrix room "Hermes".
    ./system-health-guard
    ./open-notebook
    # Shlink: URL shortener (s.marcpartensky.com) + its hermes MCP.
    ./shlink
    # Shlink MCP server in Rust (stdio, mcp/shlink-mcp-rs): it is no longer
    # mounted by mcp-host, so its module must be imported for
    # mcpServers.shlink to exist.
    ./shlink-mcp
    # apis.io catalog MCP server in Rust (stdio, mcp/apis-io-mcp-rs): a package
    # output (`nix build .#apis-io-mcp`) plus the mcpServers.apis-io entry that
    # makes it live for hermes.
    ./apis-io-mcp
    # Shlink admin console (official PWA) on shlink.marcpartensky.com,
    # behind the Pangolin SSO.
    ./shlink-web-client
    # File sharing via short link: public Garage bucket exposed at
    # files.marcpartensky.com + `share` MCP (S3 -> Shlink -> x.gd facade).
    ./share-mcp
    # Arena Elo rankings (ex-LMArena) without auth, read from the public
    # dataset lmarena-ai/leaderboard-dataset (CC BY 4.0). hermes MCP "arena-elo".
    ./arena-elo-mcp
    # Garage: S3 for build artifacts (replaces rustfs, removed for its
    # idle CPU) + S3 MCP on the hermes side.
    ./garage
    # File manager on file.marcpartensky.com: FileBrowser Quantum (fork of
    # filebrowser), replaces the legacy filebrowser of the old docker repo.
    # The container itself lives in services/quadlets/containers.nix.
    ./filebrowser-quantum
    # Phone photos (camera, WhatsApp, Messenger): tree on the
    # media dataset + S3 mirror in Garage, one bucket per source.
    ./photos
    ./anki-sync-server
    ./anki-mcp
    # Winnie is NO LONGER in the host config (marc's decision of 13/11): the module
    # read the project flake with `builtins.getFlake`, which forced Nix to
    # re-read and hash the 16 GB of its working tree (11.5 GB of */target/,
    # 72,570 files) at EACH evaluation: tower eval measured at 863 s.
    # It is also this getFlake, and it alone, that made --impure mandatory.
    #
    # Warning: a switch starting from this state REMOVES the winnie units
    # (backend, front, dev, ingest, schema, bucket, jwt-secret) and its
    # Postgres provisioning. Winnie must therefore be redeployed outside the host
    # config BEFORE the next switch (same scheme as services/quadlets/containers.nix).
    # ./winnie
    ./wise-mcp
    ./bank-mcp
    # Enable Banking (PSD2 AIS, read-only: accounts, balances, transactions).
    # Declares sops.secrets.enable_banking_app (app_id + RSA key of the
    # production app) and the stdio MCP "enable-banking". Imported so the
    # secret exists on disk: the API probe can sign JWTs only with it.
    ./enable-banking-mcp
    # Account enumeration by username / email (sherlock + maigret +
    # socialscan) with negative control: hermes MCP "username-recon".
    ./sherlock-mcp
    # Zipline (services/zipline): self-hosted file CDN on
    # zipline.marcpartensky.com (Pangolin resource with SSO off, because the app
    # logs in through OIDC to Zitadel itself), also served on the tailnet as
    # https://zipline. Files only: interactive HTML pages stay on droplify
    # (Zipline's /raw forces `Content-Security-Policy: sandbox`, no JS).
    ./zipline
    ./llm-steamdeck
    ./android-capture
    # The only door to root for the agent: PAM password or WebAuthn passkey,
    # first valid proof wins, everything is audited. See services/hermes-broker.
    ./hermes-broker
    # ./kanidm
    # Firefox Sync storage + tokenserver (services/syncserver): sync.marcpartensky.com
    # via Pangolin, MariaDB on tower, secrets in secrets/firefox-sync.yml.
    ./syncserver
    # Firefox Accounts self-hosted (services/fxa): the account server the Sync
    # storage above verifies its tokens against, on
    # www/api/oauth/profile.fxa.marcpartensky.com. It exists because the client
    # has no OIDC option: signing in to Sync means the FxA WebChannel flow, and
    # the tokenserver only knows FxA OAuth tokens. Secrets in secrets/fxa.yml.
    ./fxa
    # ./newt # wait for flakes update

    # Remote desktop gateway & access (WIP, not enabled on any profile: the
    # modules only define the options, `enable` stays false everywhere.
    # Domains/secrets still placeholders in the modules, cf. internal TODOs.)
    ../modules/nixos/vault-rustguac
    ../modules/nixos/rustguac
    ../modules/nixos/kasmvnc
    ../modules/nixos/kasmvnc-chrome-cdp.nix
    ../modules/nixos/rustdesk
    ../modules/nixos/nginx/rustguac
    ../modules/nixos/nginx/kasmvnc
    # Local vhost that injects the Catppuccin theme into the AdGuard UI (the
    # resolver only listens on loopback: it is the only themed access, mesh
    # included).
    ../modules/nixos/nginx/adguard-theme
  ];
}
