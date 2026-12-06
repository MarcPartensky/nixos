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
  beef = "http://127.0.0.1:3010";                    # beef (browser exploit lab)
  broker = "http://127.0.0.1:9188";                  # hermes root-approval broker
  cam = "http://127.0.0.1:1984";                     # camera stream
  cv = "http://127.0.0.1:8098";                      # reactive-resume
  dash = "http://127.0.0.1:9121";                    # hermes-dashboard
  dioxus = "http://127.0.0.1:8888";                  # dioxus front
  event = "http://127.0.0.1:9180";                   # event app (NYC)
  fdroid = "http://127.0.0.1:8093";                  # f-droid repo
  files = "http://127.0.0.1:3902";                   # share-mcp
  finance = "http://127.0.0.1:9142";                 # finance dashboard
  git = "http://127.0.0.1:3001";                     # gitea
  hermes = "http://127.0.0.1:9124";                  # hermes webapp
  hermes-mobile = "http://127.0.0.1:9129";           # hermes mobile
  jellyfin = "http://127.0.0.1:8096";              
  karaoke = "http://127.0.0.1:5199";                 # karaoke app
  kasm = "http://127.0.0.1:8288";                    # kasm desktop
  legal = "http://127.0.0.1:8077";                   # legal pages
  # Matrix (Synapse, services/matrix). The backend is Synapse's own client API
  # port, so `https://matrix` is a real homeserver URL for a tailnet client
  # (Element: homeserver https://matrix, user id stays @x:matrix.marcpartensky.com).
  # The public name matrix.marcpartensky.com is untouched: it stays the Pangolin
  # resource, and the server_name above cannot change anyway.
  matrix = "http://127.0.0.1:8008";                   # matrix-synapse (client API)
  mesh = "http://127.0.0.1:9140";                    # mesh dashboard
  mnemo = "http://127.0.0.1:9152";                   # mnemo (retention engine)
  music = "http://127.0.0.1:8099";                   # aonsoku -> navidrome
  navidrome = "http://127.0.0.1:4533";               # navidrome API
  notebook = "http://127.0.0.1:8556";                # open-notebook
  octo = "http://127.0.0.1:5274";                  
  # Paperclip (agent orchestration, services/paperclip). `paperclip` is also the
  # short name of the Sablier door (frontedServices.paperclip).
  paperclip = "http://127.0.0.1:3100";
  radarr = "http://127.0.0.1:8086";                
  s = "http://127.0.0.1:8097";                       # shlink (liens courts)
  shlink = "http://127.0.0.1:8100";                  # shlink web client
  sonarr = "http://127.0.0.1:8006";                
  terminal = "http://127.0.0.1:9122";                # hermes terminal
  thclaws = "http://127.0.0.1:8453";               
  tunnel = "http://127.0.0.1:9144";                  # tunnel health
  typer = "http://127.0.0.1:9146";                 
  ucpa = "http://127.0.0.1:9175";                    # ucpa app
  usage = "http://127.0.0.1:9141";                   # usage dashboard
  vnc = "http://127.0.0.1:6080";                     # novnc-tower
  voice = "http://127.0.0.1:8999";                   # hermes-voice (tower)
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
