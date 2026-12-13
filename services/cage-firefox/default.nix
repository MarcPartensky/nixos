# services/cage-firefox/default.nix
# Headless cage session dedicated to VNC: a browser alone, without a desktop.
#
# Second VNC access path, IN ADDITION to the niri + wayvnc setup of
# modules/home/wayvnc. Comparison:
#
#   niri + wayvnc (modules/home/wayvnc)   cage + wayvnc (here)
#   ------------------------------------  -------------------------------------
#   captures the real niri desktop         captures a single app
#   requires vkms (kernel module, virtual output)  wlroots headless backend, nothing to load
#   the virtual output takes a workspace   no effect on the local session
#   dies if the output disappears          independent of the rest
#   starts with the niri session           k3s pod, starts on the first request
#
# Serves this kind of need: open a graphical browser on tower remotely, do a
# human login (Amazon, bank...), without depending on a plugged-in screen nor a
# locally opened session.
#
# Access:
#   tailnet    : https://cage  (or https://cage.intra.marcpartensky.com)
#   LAN        : http://192.168.1.44:6081/vnc.html  (port open in the profile)
#   SSH tunnel : ssh -L 6081:localhost:6081 marc@tower
#
# ON DEMAND (services/sablier, kubernetes provider): the 670 MB of firefox used
# to sit there all day for a handful of logins a week, so the session is a k3s
# Deployment that Sablier scales to zero after 10 idle minutes. Only the two
# front names wake it: a client that dials 192.168.1.44:6081 directly gets
# nothing when the pod is asleep.
#
# Tuning details, learned on the test bench:
#   - cage starts its own XWayland, so an X11 app works just as well as a
#     native Wayland app;
#   - the wlroots headless output (HEADLESS-1) announces ONLY 1280x720 but
#     accepts any size via --custom-mode. We are at 1920x1080;
#   - the mode must be set BEFORE wayvnc: wayvnc freezes the screen size at its
#     connection and does not re-read it afterwards, hence the order imposed in
#     the session script;
#   - the profile lives on the host (/var/lib/cage-firefox), so a recreated pod
#     keeps the logins: only the session process is disposable.
{
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  # Size of the virtual screen of this session.
  width = 1920;
  height = 1080;

  # noVNC + wayvnc, same packages as the niri session, in the stable pin.
  novncPort = 6081;
  rfbPort = 5901;

  # Dedicated browser profile: does not touch marc's usual firefox profile (two
  # firefox on the same profile fight over the lock).
  stateDir = "/var/lib/cage-firefox";

  namespace = "cage-firefox";

  # Session script: cage in the background, wait for its socket, set the mode,
  # then wayvnc takes over (exec) and stays the tracked process. wayvnc listens
  # on loopback, only websockify is on the LAN.
  session = pkgs.writeShellScript "cage-firefox-session" ''
    set -eu
    export XDG_RUNTIME_DIR=/run/cage-firefox
    export WAYLAND_DISPLAY=wayland-0

    # Firefox requires that the profile folder already exists, otherwise it
    # exits on a "Profile Missing" box instead of creating it.
    mkdir -p ${stateDir}/profile

    ${pkgs.cage}/bin/cage -- ${pkgs.firefox}/bin/firefox --no-remote -profile ${stateDir}/profile &
    cage_pid=$!

    # Wait for cage to have published its socket before talking to the
    # compositor.
    for _ in $(seq 1 100); do
      [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ] && break
      sleep 0.1
    done

    # Ignored if the output does not exist yet, the session stays usable at
    # 1280x720 rather than dying.
    ${pkgs.wlr-randr}/bin/wlr-randr --output HEADLESS-1 --custom-mode ${toString width}x${toString height} || true

    exec ${pkgs.wayvnc}/bin/wayvnc -o HEADLESS-1 127.0.0.1 ${toString rfbPort}
  '';

  # `alpine` is only the shell of the containers: every process is a store path
  # (cage, firefox, wayvnc, websockify) and /nix/store is bind-mounted, so there
  # is no image to rebuild when the browser is bumped.
  storeVolume = {
    name = "store";
    hostPath = {
      path = "/nix/store";
      type = "Directory";
    };
  };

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
        name = "cage-firefox";
        namespace = namespace;
        labels = {
          app = "cage-firefox";
          "sablierapp.dev/enable" = "true";
          "sablierapp.dev/group" = "cage";
        };
      };
      spec = {
        replicas = 1;
        # hostNetwork: two pods cannot hold the same host port, a RollingUpdate
        # would deadlock in CrashLoop.
        strategy.type = "Recreate";
        selector.matchLabels.app = "cage-firefox";
        template = {
          metadata.labels.app = "cage-firefox";
          spec = {
            hostNetwork = true;
            dnsPolicy = "ClusterFirstWithHostNet";
            # marc=1000, users=100: the firefox profile on the hostPath belongs
            # to him, and the session is his browser.
            securityContext = {
              runAsUser = 1000;
              runAsGroup = 100;
              fsGroup = 100;
            };
            containers = [
              {
                name = "session";
                image = "alpine:3.21";
                imagePullPolicy = "IfNotPresent";
                command = [ "${session}" ];
                env = [
                  {
                    name = "HOME";
                    value = stateDir;
                  }
                  {
                    name = "MOZ_ENABLE_WAYLAND";
                    value = "1";
                  }
                  {
                    name = "WLR_BACKENDS";
                    value = "headless";
                  }
                  {
                    name = "WLR_LIBINPUT_NO_DEVICES";
                    value = "1";
                  }
                  # No /dev/dri in the pod: the headless backend renders with
                  # pixman, which is what this session did anyway (720p/1080p
                  # browser, no video).
                  {
                    name = "WLR_RENDERER";
                    value = "pixman";
                  }
                ];
                volumeMounts = [
                  {
                    name = "store";
                    mountPath = "/nix/store";
                    readOnly = true;
                  }
                  {
                    name = "state";
                    mountPath = stateDir;
                  }
                  {
                    name = "runtime";
                    mountPath = "/run/cage-firefox";
                  }
                  # firefox expects a NSS entry for its uid (it warns
                  # getpwuid_r failed), a machine id for its D-Bus/a11y probes
                  # and the fontconfig index of the host. Without them it runs
                  # but logs errors and falls back to a default font stack.
                  {
                    name = "passwd";
                    mountPath = "/etc/passwd";
                    readOnly = true;
                  }
                  {
                    name = "group";
                    mountPath = "/etc/group";
                    readOnly = true;
                  }
                  {
                    name = "machine-id";
                    mountPath = "/etc/machine-id";
                    readOnly = true;
                  }
                  {
                    name = "fonts";
                    mountPath = "/etc/fonts";
                    readOnly = true;
                  }
                ];
                # The compositor is not an HTTP server: its liveness is "the
                # wayvnc process is still there", which kubelet checks through
                # the container state itself.
                resources = {
                  requests = {
                    cpu = "100m";
                    memory = "256Mi";
                  };
                  limits.memory = "2Gi";
                };
              }
              {
                name = "novnc";
                image = "alpine:3.21";
                imagePullPolicy = "IfNotPresent";
                command = [
                  "${pkgs.python3Packages.websockify}/bin/websockify"
                  "--file-only"
                  "--web"
                  "${pkgs.novnc}/share/webapps/novnc"
                  "0.0.0.0:${toString novncPort}"
                  "localhost:${toString rfbPort}"
                ];
                ports = [
                  {
                    name = "novnc";
                    containerPort = novncPort;
                    hostPort = novncPort;
                  }
                ];
                volumeMounts = [
                  {
                    name = "store";
                    mountPath = "/nix/store";
                    readOnly = true;
                  }
                ];
                readinessProbe = {
                  exec.command = [
                    "wget"
                    "-q"
                    "-O"
                    "/dev/null"
                    "http://127.0.0.1:${toString novncPort}/vnc.html"
                  ];
                  initialDelaySeconds = 3;
                  periodSeconds = 10;
                  timeoutSeconds = 3;
                  failureThreshold = 12;
                };
                resources = {
                  requests = {
                    cpu = "10m";
                    memory = "32Mi";
                  };
                  limits.memory = "256Mi";
                };
              }
            ];
            volumes = [
              storeVolume
              {
                name = "state";
                hostPath = {
                  path = stateDir;
                  type = "Directory";
                };
              }
              {
                name = "runtime";
                emptyDir = { };
              }
              {
                name = "passwd";
                hostPath = {
                  path = "/etc/passwd";
                  type = "File";
                };
              }
              {
                name = "group";
                hostPath = {
                  path = "/etc/group";
                  type = "File";
                };
              }
              {
                name = "machine-id";
                hostPath = {
                  path = "/etc/machine-id";
                  type = "File";
                };
              }
              {
                name = "fonts";
                hostPath = {
                  path = "/etc/fonts";
                  type = "Directory";
                };
              }
            ];
          };
        };
      };
    }
  ];
in {
  # The two units are replaced by the pod; the profile directory stays (it is
  # the only state this service has).
  systemd.services.cage-firefox.enable = false;
  systemd.services.novnc-cage.enable = false;

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0750 marc users - -"
  ];

  services.k3s.manifests.cage-firefox = lib.mkIf (options.services ? k3s) {
    target = "cage-firefox.yaml";
    content = manifest;
  };

  services.sablier.kubernetesFrontedServices.cage = {
    displayName = "Cage Firefox (VNC)";
    # No Pangolin resource: this is a browser session with marc's logins, it
    # does not belong on the public Internet. The tailnet name is the only
    # front.
    intraName = "cage";
    target = "http://127.0.0.1:${toString novncPort}";
    # A human login takes minutes, not seconds; too short a session would drop
    # the pod while the page is idle waiting for a password.
    sessionDuration = "15m";
  };

  networking.firewall.allowedTCPPorts = [novncPort]; # wayvnc stays on loopback
}
