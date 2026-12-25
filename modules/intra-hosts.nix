# Single source of truth for the names served by the internal TLS proxy on
# tower (services/traefik-intra), reachable from the tailnet only.
#
# RULE: one name per service, the shortest possible: the first label of the
# service's public name (`music.marcpartensky.com` -> `https://music`). On the
# mesh there is nothing to type but the service name, no `marcpartensky.com`,
# and no second naming scheme to remember. Nested public names are joined with
# a dash (`dev.winnie.marcpartensky.com` -> `winnie-dev`).
#
# The backend is the same 127.0.0.1 target as the Pangolin resource (newt
# blueprint on tower), so a short name and its public name always serve the
# same service; a backend on another mesh node is fine too (see moshi).
#
# Every entry also answers as `<name>.intra.marcpartensky.com`, with the public
# Let's Encrypt wildcard, for devices that do not trust the internal CA
# (Android/phone, native apps, TVs): same backend, no root to install.
#
# Consumed twice:
#   - services/traefik-intra: router, internal-CA leaf, /etc/hosts entry;
#   - services/adguard/tailnet.nix: DNS rewrite, for clients that query AdGuard
#     directly (Android has no /etc/hosts, macOS keeps a manual resolver).
#
# Every name resolves to the proxy (100.64.0.3). The value is the backend the
# proxy forwards to, so a service living on another mesh node is fine.
{
  android = "http://127.0.0.1:6082";                 # novnc-waydroid
  anki = "http://127.0.0.1:27702";                    # anki sync
  atlas = "http://127.0.0.1:9151";                   # infra-atlas
  audiobookshelf = "http://127.0.0.1:8000";        
  # Zitadel (services/zitadel, auth.marcpartensky.com). Same instance, same
  # console. CAUTION: the twin alone is not a login door. Zitadel resolves the
  # instance FROM THE Host HEADER and rejects anything else (`Instance not found
  # (ExternalDomain is auth.marcpartensky.com)`), so `auth.intra.*` answers 404.
  # The intra OIDC path is the PUBLIC name served by this same proxy, declared in
  # modules/public-hosts.nix; this entry stays for the console twin.
  auth = "http://127.0.0.1:2080";
  # Account UI (services/zitadel-account-ui, account.marcpartensky.com, 9182): the form
  # every OIDC client is sent to. Backend only, the intra door is its public name
  # in modules/public-hosts.nix, for the same Host reason as `auth`.
  account = "http://127.0.0.1:9182";
  # AI Vault (personal-vault, aivault.marcpartensky.com). The public domain serves
  # the DEV loop, not the k3s pod: cargo watch on the laptop, started and stopped
  # by the Sablier door (services/personal-vault, group `aivault`). The entry has
  # to exist: the sablier module asserts every fronted service has an intra
  # router. It is NOT the door the capi tile uses: the vault's OIDC client is
  # registered on one origin only, so a login started on aivault.intra.* sets its
  # state cookie there and the callback lands on the public host, which reads as
  # "log me in again". The tile opens the public domain.
  aivault = "http://100.64.0.4:9167";
  # Arr (services.arr, own repo /home/marc/git/arr): the phone front for
  # Radarr and Sonarr. Public door arr.marcpartensky.com is behind the
  # Pangolin SSO; this twin is the loopback name the capi radarr/sonarr
  # tiles frame (no SSO hop on the mesh).
  arr = "http://127.0.0.1:9163";
  beef = "http://127.0.0.1:3010";                    # beef (browser exploit lab)
  # Bookshelf (services/bookshelf, k3s pod, on demand): the maintained Readarr
  # revival. Public door books.marcpartensky.com goes through Sablier; this
  # twin is the loopback name the tailnet router and the capi tile use.
  books = "http://127.0.0.1:8088";
  # Boomers (own repo /home/marc/git/boomers): wealth pivot age dashboard.
  # Public door boomers.marcpartensky.com without SSO; same loopback twin.
  boomers = "http://127.0.0.1:9172";
  broker = "http://127.0.0.1:9188";                  # hermes root-approval broker
  # Buildwatch (services/buildwatch, k3s pod hostNetwork). builds.marcpartensky.com
  # is behind the Pangolin SSO and its own OIDC, so the capi tile needs a twin.
  builds = "http://127.0.0.1:9161";
  cage = "http://127.0.0.1:6081";                    # cage+firefox VNC (k3s pod, on demand)
  cam = "http://127.0.0.1:1984";                     # camera stream
  # Capi, the shell. Backend = the vite dev loop (services.capi.dev),
  # the same process the public domain serves: the shell is the working tree, so
  # there is nothing to wake and no Sablier pause. Serving it here is what keeps
  # the phone off the Pangolin SSO hop (an APK cannot log in through a redirect)
  # and off the k3s image, which scale-to-zero keeps dropping.
  capi = "http://127.0.0.1:5173";
  capybara = "http://127.0.0.1:8917";                   # capybara runner (k3s pod; play needs SSO only on the public domain)
  # Matrix client (Cinny) served as static files by nginx; the homeserver is the
  # separate `matrix` name below. Public door: chat.marcpartensky.com, no SSO
  # (the Matrix login is the auth, see services/cinny).
  chat = "http://127.0.0.1:8094";
  # CS 1.6 control page (HLDS behind the Sablier door). The game itself is
  # UDP 27015 on the tailnet, never through this name.
  cs16 = "http://127.0.0.1:9199";                      # CS 1.6 (services/cs16)
  cv = "http://127.0.0.1:8098";                      # reactive-resume
  dash = "http://127.0.0.1:9121";                    # hermes-dashboard
  dioxus = "http://127.0.0.1:8888";                  # dioxus front
  event = "http://127.0.0.1:9180";                   # event app (NYC)
  fdroid = "http://127.0.0.1:8093";                    # f-droid repo
  feishin = "http://127.0.0.1:8101";                   # feishin (Navidrome client)
  # FileBrowser Quantum (services/filebrowser-quantum, k3s pod, on demand).
  # Short name = first label of file.marcpartensky.com; `files` below is a
  # different service (share-mcp), do not merge the two.
  file = "http://127.0.0.1:8091";
  files = "http://127.0.0.1:3902";                   # share-mcp
  finance = "http://127.0.0.1:9142";                 # finance dashboard
  # Fin (fin.marcpartensky.com, the Rust app on the LAPTOP): the backend is the
  # laptop's tailnet address, like moshi. 8180 is the Pangolin target's port.
  fin = "http://100.64.0.4:8180";
  git = "http://127.0.0.1:3001";                     # gitea
  hermes = "http://127.0.0.1:9124";                  # hermes webapp
  # Hermes API server (services.hermes, API_SERVER_PORT 8642). Loopback only
  # until now; Paperclip agents reach it through this name from a hostNetwork
  # pod, and it is the base the `hermes_gateway` adapter appends /v1/runs to.
  hermes-api = "http://127.0.0.1:8642";
  hermes-mobile = "http://127.0.0.1:9129";           # hermes mobile
  # Hermes Rust desktop backend (hermes-serve, services/hermes-rust-serve):
  # the Rust rebuild surface every Hermes Desktop seeds as `tower-rust`.
  # Loopback behind this proxy; moving the backend to another mesh node
  # (e.g. the laptop at 100.64.0.4) is this one line, no Desktop change.
  hermes-rust = "http://127.0.0.1:9128";              # hermes-serve Rust
  # Hermes Rust port progress dashboard (hermes-rust-dashboard, user unit,
  # port 9147). Public name hermes-rust.marcpartensky.com sits behind the
  # Pangolin SSO gate; this twin serves the same page with no login hop so
  # the capi tile can frame it on the mesh. Named hermes-rust-progress
  # because the short name above is the Desktop backend.
  hermes-rust-progress = "http://127.0.0.1:9147";     # hermes rust progress
  # Homarr (services/dashboards/homarr.nix): k3s pod, on demand (Sablier group
  # `homarr`). The port is published by the portmap CNI, not a host listener.
  homarr = "http://127.0.0.1:7615";
  homepage = "http://127.0.0.1:8672";                # homepage dashboard (on demand)
  jellyfin = "http://127.0.0.1:8096";              
  # Immich (services/immich, immich.marcpartensky.com behind the SSO gate):
  # same server, no login hop, so the capi tile can frame it.
  immich = "http://127.0.0.1:2283";
  karaoke = "http://127.0.0.1:5199";                 # karaoke app
  kasm = "http://127.0.0.1:8288";                    # kasm desktop
  # Kube (services.kube, own repo /home/marc/git/kube): the k3s deployment
  # panel. Public name behind the Pangolin SSO gate (it can scale and restart
  # anything); this twin serves the same page with no login hop so the capi tile
  # can frame it on the mesh, like proc and presence.
  kube = "http://127.0.0.1:9153";
  # Mcpdoc (services.mcpdoc, own repo /home/marc/git/mcpdoc): every MCP server
  # and its routes. Public name behind the Pangolin SSO gate (a route can be
  # called for real from the page); this twin serves the same page with no login
  # hop so the capi tile can frame it on the mesh, like kube.
  mcpdoc = "http://127.0.0.1:9154";
  legal = "http://127.0.0.1:8077";                   # legal pages
  # Matrix (Synapse, services/matrix). The backend is Synapse's own client API
  # port, so `https://matrix` is a real homeserver URL for a tailnet client
  # (Element: homeserver https://matrix, user id stays @x:matrix.marcpartensky.com).
  # The public name matrix.marcpartensky.com is untouched: it stays the Pangolin
  # resource, and the server_name above cannot change anyway.
  matrix = "http://127.0.0.1:8008";                   # matrix-synapse (client API)
  mesh = "http://127.0.0.1:9140";                    # mesh dashboard
  # Miam, the Williamsburg walk-with-friends game (miam.marcpartensky.com).
  # k3s pod behind the Sablier door (services/miam): the portmap CNI publishes
  # this loopback port while the pod runs, so the mesh twin, the public domain
  # and the Sablier target share one address and the pod sleeps between games.
  # The public door has no SSO (a game friends join by room code), so this mesh
  # twin is only about latency and the phone, not about auth.
  miam = "http://127.0.0.1:9181";
  mnemo = "http://127.0.0.1:9152";                   # mnemo (retention engine)
  music = "http://127.0.0.1:8099";                   # aonsoku -> navidrome
  navidrome = "http://127.0.0.1:4533";               # navidrome API
  notebook = "http://127.0.0.1:8556";                # open-notebook
  octo = "http://127.0.0.1:5274";                  
  # Pangolin dashboard (services/pangolin, on the VPS anywhere). The public door
  # is pangolin.vps.marcpartensky.com, TLS + Host handled by the VPS's own
  # Traefik; there is no SSO in front of it (this IS the SSO provider), so the
  # capi tile only needs the login hop to be short: the backend is the
  # dashboard's Next server on the VPS's tailnet address, reached over the mesh,
  # with no round trip through the public edge.
  pangolin = "http://100.64.0.1:3002";
  # Paperclip (agent orchestration, services/paperclip). `paperclip` is also the
  # short name of the Sablier door (frontedServices.paperclip). Browser doors
  # land on the nginx theme front (3102); the app on 3100 stays direct for
  # loopback API callers.
  paperclip = "http://127.0.0.1:3102";
  # Presence dashboard (services/presence, port 9143). Public name is behind
  # the Pangolin SSO gate; the twin serves the same page with no login hop, so
  # the capi tile can frame it on the mesh (entryTailnet).
  presence = "http://127.0.0.1:9143";
  # Glances (services/glances): the "web htop" of tower. The public name stays
  # behind the Pangolin SSO gate, which an iframe cannot pass; capi's template
  # tile therefore points at this twin, which serves the same UI with no login
  # hop, on the tailnet only.
  proc = "http://127.0.0.1:61208";
  radarr = "http://127.0.0.1:8086";
  # Playerr (services/playerr): the "Radarr of games". Public door is the
  # Pangolin SSO on playerr.marcpartensky.com; this twin is the loopback
  # name (no login in the app itself, so mesh-only like the other *arr).
  playerr = "http://127.0.0.1:8090";
  # RentScout (services/rentscout). Public door is behind the Pangolin SSO.
  rentscout = "http://127.0.0.1:8795";
  s = "http://127.0.0.1:8097";                       # shlink (liens courts)
  # Firefox Sync storage (services/syncserver): the documented public name
  # and the intranet twin both go through the Sablier front (9080), which
  # wakes the syncserver pod; the entry exists so the door has routers to
  # attach to. sync.intra.marcpartensky.com answers as well.
  sync = "http://127.0.0.1:9080";
  shlink = "http://127.0.0.1:8100";                  # shlink web client
  sonarr = "http://127.0.0.1:8006";                
  terminal = "http://127.0.0.1:9122";                # hermes terminal
  termix = "http://127.0.0.1:9160";                  # Termix panel (k3s pod, on demand)
  thclaws = "http://127.0.0.1:8453";               
  trynix = "http://127.0.0.1:9186";                  # nixpkgs in the browser (services/trynix)
  tunnel = "http://127.0.0.1:9144";                  # tunnel health
  typer = "http://127.0.0.1:9146";                 
  ucpa = "http://127.0.0.1:9175";                    # ucpa app
  usage = "http://127.0.0.1:9141";                   # usage dashboard
  # Vault Share (services.vault-share, own repo /home/marc/git/vault-share): the
  # page that moves a Vaultwarden item into the collection the Hermes account
  # reads. The public door sits behind the Pangolin SSO, which cannot be framed;
  # this twin answers directly, so the capi tile opens the unlock screen on the
  # mesh without a second login (the vault password remains the only one).
  vault-share = "http://127.0.0.1:9162";
  # Vaultwarden (Bitwarden server), on the VPS `anywhere`. The vault left the
  # public edge for good on 10/12/2026: `vault.marcpartensky.com` and
  # `vault.vps.marcpartensky.com` are decommissioned, this short name is the
  # only door. The backend is the VPS's tailnet address, reached over the mesh
  # (vaultwarden listens on 0.0.0.0:8222 there, and the VPS firewall only lets
  # 100.64.0.0/10 in because tailscale0 is a trusted interface).
  # The intra twin `vault.intra.marcpartensky.com` carries the public
  # Let's Encrypt wildcard: it is the door for clients that do not trust the
  # internal CA (Android/Bitwarden app, native clients).
  vault = "http://100.64.0.1:8222";
  vnc = "http://127.0.0.1:6080";                     # novnc-tower
  # Voice: the full-duplex gateway (qwen-audio-agent + Gemini Live + Hermes ACP)
  # serves voice.marcpartensky.com, so its short name is `voice` (port 3101).
  # The previous cascade bridge (whisper + Pocket TTS) moved to
  # voice-cascade.marcpartensky.com and keeps its own mesh door.
  voice = "http://127.0.0.1:3101";
  voice-cascade = "http://127.0.0.1:8999";            # hermes-voice (cascade, k3s pod)
  wiki = "http://127.0.0.1:8916";                    # docs-compare (wiki.js)
  windmill = "http://127.0.0.1:8010";              
  winnie = "http://127.0.0.1:8888";                  # winnie front
  winnie-api = "http://127.0.0.1:8787";              # winnie backend
  winnie-dev = "http://127.0.0.1:8080";              # winnie vite dev
  # Zipline (file CDN). Short name = first label of the public name zip.marcpartensky.com.
  zip = "http://127.0.0.1:3905";                      # zipline (file CDN)
  # Moshi (full duplex, la voix de marc) tourne sur le Mac, dans le tailnet.
  # Il doit ecouter sur 0.0.0.0 (ou l'adresse du tailnet), pas seulement 127.0.0.1.
  # `voice`, lui, suit la regle: voice.marcpartensky.com = hermes-voice sur tower.
  moshi = "http://100.64.0.5:8998";
}
