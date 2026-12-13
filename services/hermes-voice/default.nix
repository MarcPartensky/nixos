{ config, pkgs, lib, options, ... }:
# Hermes voice bridge: web page (browser mic) -> faster-whisper -> Hermes agent
# -> Pocket TTS French. The Python 3.12 venv lives outside the store (pocket-tts
# is not packaged in nixpkgs): /var/lib/hermes/hermes-voice, created with uv.
#
# It runs as a k3s Deployment on hostNetwork, not as a user unit any more: the
# 1.4 GB of torch + whisper + TTS weights only serve a handful of voice
# sessions a day, so Sablier scales the Deployment to zero when the session
# expires (services/sablier, kubernetes provider).
#
# Shape copied from services/personal-vault and the capybara pod: `alpine` is
# only the shell of the container, the process itself is the store path (the
# venv's python is a symlink into /nix/store), so /nix/store is bind-mounted
# read-only and there is no image to rebuild when the app changes.
let
  venv = "/var/lib/hermes/hermes-voice";
  app = "/var/lib/hermes/hermes-voice/app";
  envFile = "/var/lib/hermes/.config/hermes-voice.env";
  port = 8999;
  namespace = "hermes-voice";
  hasK3s = options.services ? k3s;

  env = name: value: { inherit name value; };

  manifest = [
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata.name = namespace;
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        name = "hermes-voice";
        namespace = namespace;
        labels = {
          app = "hermes-voice";
          # Sablier scales this Deployment; the group is what the Traefik
          # middleware of services/sablier asks for.
          "sablierapp.dev/enable" = "true";
          "sablierapp.dev/group" = "voice";
        };
      };
      spec = {
        replicas = 1;
        # hostNetwork: two pods cannot hold the same loopback port, so a
        # RollingUpdate would deadlock in CrashLoop.
        strategy.type = "Recreate";
        selector.matchLabels.app = "hermes-voice";
        template = {
          metadata.labels.app = "hermes-voice";
          spec = {
            # The Pangolin target, the tailnet name and the agent it calls
            # (127.0.0.1:8642) all live on the host loopback.
            hostNetwork = true;
            dnsPolicy = "ClusterFirstWithHostNet";
            # hermes=988, hermes group=982: the venv and the app are owned by
            # that user, and the Hugging Face cache is in its home.
            securityContext = {
              runAsUser = 988;
              runAsGroup = 982;
              fsGroup = 982;
            };
            containers = [
              {
                name = "voice";
                # debian and not alpine: the venv's interpreter is a uv build
                # linked against glibc (/lib64/ld-linux-x86-64.so.2), which
                # musl does not provide; the store binaries (jellyfin, cage,
                # firefox) carry a patched /nix/store interpreter and do not
                # care, this one does.
                image = "debian:12-slim";
                imagePullPolicy = "IfNotPresent";
                # The venv python is a store symlink, but the key is in an env
                # file owned by hermes: source it, then exec so the server is
                # PID 1 and its logs land in the pod log.
                command = [
                  "/bin/bash"
                  "-c"
                  "set -a; . /etc/hermes-voice.env; set +a; exec ${venv}/bin/python ${app}/hermes_voice.py"
                ];
                workingDir = app;
                env = [
                  (env "HOME" "/var/lib/hermes")
                  # debian has no CA bundle: without this, huggingface_hub
                  # fails every HEAD with CERTIFICATE_VERIFY_FAILED (the models
                  # are then read from the cache, but a new model never lands).
                  (env "SSL_CERT_FILE" "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt")
                  (env "HOST" "0.0.0.0")
                  (env "PORT" (toString port))
                  (env "WHISPER_SIZE" "small")
                  (env "TTS_LANG" "french")
                  (env "TTS_VOICE" "estelle")
                  # Loopback (newt) + tailnet (phone). The public domain arrives
                  # from newt on 127.0.0.1.
                  (env "ALLOW_NETS" "127.0.0.1/32,::1/128,100.64.0.0/10,fd7a:115c:a1e0::/48")
                ];
                ports = [
                  {
                    name = "http";
                    containerPort = port;
                    hostPort = port;
                  }
                ];
                volumeMounts = [
                  {
                    name = "store";
                    mountPath = "/nix/store";
                    readOnly = true;
                  }
                  {
                    name = "venv";
                    mountPath = venv;
                  }
                  # The venv's `bin/python` is a symlink to the uv-managed
                  # interpreter, which lives outside the venv
                  # (/var/lib/hermes/.local/share/uv/python/...): without this
                  # mount the exec fails with "python: not found".
                  {
                    name = "uv";
                    mountPath = "/var/lib/hermes/.local";
                  }
                  {
                    name = "cache";
                    mountPath = "/var/lib/hermes/.cache";
                  }
                  {
                    name = "env";
                    mountPath = "/etc/hermes-voice.env";
                    readOnly = true;
                  }
                ];
                readinessProbe = {
                  # debian-slim has neither wget nor curl: the store one is on
                  # /nix/store, which is mounted.
                  exec.command = [
                    "${pkgs.curl}/bin/curl"
                    "-fsS"
                    "-o"
                    "/dev/null"
                    "http://127.0.0.1:${toString port}/healthz"
                  ];
                  initialDelaySeconds = 5;
                  periodSeconds = 10;
                  timeoutSeconds = 3;
                  failureThreshold = 12;
                };
                resources = {
                  requests = {
                    cpu = "100m";
                    memory = "256Mi";
                  };
                  # First request after a wake reloads whisper small + pocket
                  # TTS: the ceiling covers the model, not a leak.
                  limits.memory = "4Gi";
                };
              }
            ];
            volumes = [
              {
                name = "store";
                hostPath = {
                  path = "/nix/store";
                  type = "Directory";
                };
              }
              {
                name = "venv";
                hostPath = {
                  path = venv;
                  type = "Directory";
                };
              }
              {
                name = "uv";
                hostPath = {
                  path = "/var/lib/hermes/.local";
                  type = "Directory";
                };
              }
              {
                name = "cache";
                hostPath = {
                  path = "/var/lib/hermes/.cache";
                  type = "Directory";
                };
              }
              {
                name = "env";
                hostPath = {
                  path = envFile;
                  type = "File";
                };
              }
            ];
          };
        };
      };
    }
  ];
in
{
  services.k3s.manifests.hermes-voice = lib.mkIf hasK3s {
    target = "hermes-voice.yaml";
    content = manifest;
  };

  # Sablier: the pod sleeps after five idle minutes. A voice session keeps an
  # open request (the NDJSON stream), so it does not expire mid-sentence.
  # This cascade bridge (whisper + Pocket TTS) is the previous generation: the
  # full-duplex gateway owns voice.marcpartensky.com now, so the cascade moved
  # to voice-cascade.marcpartensky.com.
  services.sablier.kubernetesFrontedServices.voice = {
    displayName = "Hermes Voice (cascade)";
    publicHost = "voice-cascade.marcpartensky.com";
    intraName = "voice";
    target = "http://127.0.0.1:${toString port}";
    sessionDuration = "5m";
  };

  # Pangolin: the target moves to the Sablier front (9080), and its healthcheck
  # moves to /ping on that same front. A healthcheck on the app itself would
  # wake the pod every 30 s, forever, which defeats the whole point.
  services.newt.blueprint.proxy-resources.hermes-voice = {
    name = "hermes-voice";
    protocol = "http";
    full-domain = "voice-cascade.marcpartensky.com";
    auth.sso-enabled = true;
    auth.auto-login-idp = 1; # idp 1 = Zitadel
    targets = [
      {
        hostname = "127.0.0.1";
        port = config.services.sablier.front.port;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = config.services.sablier.front.port;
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

  # Full-duplex voice gateway (qwen-audio-agent + Gemini Live + Hermes ACP).
  # It runs as a user unit under hermes (services/hermes-voice-* is the old
  # cascade), listens on 127.0.0.1:3101, and owns voice.marcpartensky.com.
  # No SSO on purpose: the app authenticates with a per-device token delivered
  # in the URL fragment (/c#d.<token>), and a Pangolin SSO hop can drop that
  # fragment before the SPA reads it. Health: /healthz is served by the SPA
  # fallback, so it answers 200 whenever the gateway is up.
  services.newt.blueprint.proxy-resources.hermes-duplex = {
    name = "hermes-duplex";
    protocol = "http";
    full-domain = "voice.marcpartensky.com";
    # Zitadel SSO in front (auto-login on idp 1), so a launcher tile or a
    # bookmark lands on the app with no device token to paste: the gateway
    # trusts the proxy's X-Gateway-Trust marker (see the gateway patch in
    # skill qwen-audio-agent-operations). The healthcheck path stays open.
    auth.sso-enabled = true;
    auth.auto-login-idp = 1; # idp 1 = Zitadel
    headers = [ { name = "X-Gateway-Trust"; value = "intra"; } ];
    targets = [
      {
        hostname = "127.0.0.1";
        port = 3101;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = 3101;
          path = "/healthz";
          scheme = "http";
          mode = "http";
          method = "GET";
          # 15 s, not 30: a voice page that silently points at a dead gateway is
          # worse than one that flips to 503 quickly.
          interval = 15;
          unhealthy-interval = 15;
          timeout = 5;
          healthy-threshold = 1;
          unhealthy-threshold = 3;
        };
      }
    ];
  };
}
