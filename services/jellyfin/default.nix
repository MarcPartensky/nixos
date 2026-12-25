{
  config,
  lib,
  options,
  pkgs,
  ...
}:

# Jellyfin media server.
#
# Hardware transcoding: the AMD Renoir iGPU (Radeon Vega) is exposed as VA-API
# by the mesa driver (radeonsi). Profiles actually announced by the hardware
# (measured with `vainfo --display drm --device /dev/dri/renderD128`):
#   VLD decoding: MPEG2, VC1, H264, HEVC Main/Main10, VP9 Profile0/2, JPEG
#   encoding    : H264, HEVC Main/Main10 (no AV1: Renoir = VCN 2.0)
# These are exactly the codecs enabled below. HDR tone mapping is not
# covered: it requires an OpenCL runtime absent here.
let
  # SSO-Auth plugin (9p4/jellyfin-plugin-sso) 4.0.0.4: the release built for
  # Jellyfin 10.11 (meta.json: guid 505ce9d1-d916-42fa-86ca-673ef241d7df,
  # targetAbi 10.11.0.0). Upstream is archived, so the version is pinned by hash
  # and no update is expected. Prebuilt DLLs: the archive is only unpacked,
  # nothing is compiled here.
  ssoAuthPlugin = pkgs.fetchurl {
    url = "https://github.com/9p4/jellyfin-plugin-sso/releases/download/v4.0.0.4/sso-authentication_4.0.0.4.zip";
    hash = "sha256-wJ8WujEFmkNN3X+BHk+WCNS0xFFMyApb8cozvuYeEQc=";
  };

  # Jellyfin derives a plugin's config file name from its ASSEMBLY file name
  # (BasePlugin.ConfigurationFileName = Path.ChangeExtension(AssemblyFileName)),
  # so SSO-Auth.dll => <datadir>/plugins/configurations/SSO-Auth.xml. The
  # Zitadel client secret cannot live in the store, so the XML is cut in two
  # around <OidSecret> and the jellyfin-sso-setup oneshot concatenates the
  # pieces with the sops secret in between.
  #
  # Provider "zitadel" (auth.marcpartensky.com), the settings that matter:
  #   SchemeOverride = https: the plugin builds its redirect_uri from the
  #     request URL, and behind Pangolin/newt Jellyfin only sees http. Without
  #     this the redirect_uri is http://... and Zitadel refuses it.
  #   EnableAuthorization = false: with it, the plugin REWRITES the user's
  #     permissions from the token (IsAdministrator = role match), which would
  #     demote marc's account: the Zitadel role claim
  #     (urn:zitadel:iam:org:project:roles) is a JSON object, not the array the
  #     plugin's role parser expects, so nothing ever matches. Access control
  #     stays with Zitadel, which decides who may log in (a basic app, see
  #     services/basic-profile); Jellyfin decides what they may do.
  #   DisablePushedAuthorization = true: Zitadel 2.71 serves no PAR endpoint.
  #   CanonicalLinks: the plugin's canonical name is the preferred_username
  #     claim, i.e. marc's Zitadel login (an email address), which does not match
  #     his existing Jellyfin account "marc". This mapping makes the SSO login
  #     land on that account instead of creating a second, empty one.
  ssoAuthConfigHead = pkgs.writeText "SSO-Auth.xml.head" ''
    <?xml version="1.0" encoding="utf-8"?>
    <PluginConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <SamlConfigs />
      <OidConfigs>
        <item>
          <key>
            <string>zitadel</string>
          </key>
          <value>
            <PluginConfiguration>
              <OidEndpoint>https://auth.marcpartensky.com</OidEndpoint>
              <OidClientId>401662260470153516</OidClientId>
              <OidSecret>'';
  ssoAuthConfigTail = pkgs.writeText "SSO-Auth.xml.tail" ''
    </OidSecret>
              <Enabled>true</Enabled>
              <EnableAuthorization>false</EnableAuthorization>
              <EnableAllFolders>true</EnableAllFolders>
              <EnabledFolders />
              <AdminRoles />
              <Roles />
              <EnableFolderRoles>false</EnableFolderRoles>
              <EnableLiveTvRoles>false</EnableLiveTvRoles>
              <EnableLiveTv>false</EnableLiveTv>
              <EnableLiveTvManagement>false</EnableLiveTvManagement>
              <LiveTvRoles />
              <LiveTvManagementRoles />
              <FolderRoleMappings />
              <RoleClaim />
              <OidScopes />
              <DefaultProvider />
              <SchemeOverride>https</SchemeOverride>
              <NewPath>true</NewPath>
              <CanonicalLinks>
                <item>
                  <key>
                    <string>marc@marcpartensky.com</string>
                  </key>
                  <value>
                    <guid>d94d73889ee64374a3aa4070e4407532</guid>
                  </value>
                </item>
              </CanonicalLinks>
              <DefaultUsernameClaim>preferred_username</DefaultUsernameClaim>
              <AvatarUrlFormat />
              <DisableHttps>false</DisableHttps>
              <DisablePushedAuthorization>true</DisablePushedAuthorization>
              <DoNotValidateEndpoints>false</DoNotValidateEndpoints>
              <DoNotValidateIssuerName>false</DoNotValidateIssuerName>
              <DoNotLoadProfile>false</DoNotLoadProfile>
            </PluginConfiguration>
          </value>
        </item>
      </OidConfigs>
    </PluginConfiguration>
  '';
  # The login page's only SSO affordance. Jellyfin has no option for it: the
  # SSO-Auth flow is started by a link to `/sso/OID/start/<provider>`, and the
  # one place a deployment can draw that link is the branding block (dashboard
  # "General -> Branding"). Without it the page shows the local form and nobody
  # but the local account can get in — which is what a ZITADEL member saw: her
  # password "did nothing" because no Jellyfin user of that name exists.
  #
  # Mounted from a ConfigMap rather than written by a oneshot so a fresh pod
  # always has it, and read-only on purpose: edit it here, the dashboard's save
  # would fail. `subPath` means a ConfigMap update does NOT reach a running
  # pod — the manifest change recreates it, which is the same moment Jellyfin
  # re-reads this file anyway.
  #
  # A relative `action` keeps both doors working (the SSO starts on whichever
  # host served the page), and the tile opens Jellyfin top-level because
  # account.marcpartensky.com sets a SameSite=Lax cookie: inside capi's frame the
  # silent-SSO cookie would not travel and the form would come back.
  branding = ''
    <?xml version="1.0" encoding="utf-8"?>
    <BrandingOptions xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <LoginDisclaimer><![CDATA[
        <form action="/sso/OID/start/zitadel" method="get">
          <button class="raised block emby-button button-submit">Sign in with Zitadel</button>
        </form>
      ]]></LoginDisclaimer>
      <CustomCss><![CDATA[
        a.raised.emby-button { padding: 0.9em 1em; color: inherit !important; }
        .disclaimerContainer { display: block; }
      ]]></CustomCss>
      <SplashscreenEnabled>false</SplashscreenEnabled>
    </BrandingOptions>
  '';
in
{
  services.jellyfin = {
    enable = true;

    hardwareAcceleration = {
      enable = true;
      type = "vaapi";
      device = "/dev/dri/renderD128";
    };

    transcoding = {
      hardwareDecodingCodecs = {
        h264 = true;
        hevc = true;
        hevc10bit = true;
        vp9 = true;
        mpeg2 = true;
        vc1 = true;
      };
      enableHardwareEncoding = true;
      hardwareEncodingCodecs.hevc = true;
    };
  };

  # The libraries live in /srv/media (group `media`, setgid folders,
  # created by systemd-tmpfiles: cf. services/media). Do NOT put them under
  # /home/marc: systemd-tmpfiles refuses to create a folder there
  # ("unsafe path transition", exit 73) and any service would need a
  # traverse permission on a home in 0700. The roots to select in
  # the web assistant are: /srv/media/movies, /srv/media/tvshows, /srv/media/music.
  #
  # UMask: the module sets 0077. The media is shared, so the files that
  # Jellyfin writes into the library (covers, NFO if enabled)
  # must remain readable and writable by the other members of the group.
  systemd.services.jellyfin.serviceConfig.UMask = lib.mkForce "0002";

  # ---------------------------------------------------------------------------
  # SSO OIDC via Zitadel (auth.marcpartensky.com)
  # ---------------------------------------------------------------------------
  # The nixpkgs module has no plugin option: the plugin folder is populated at
  # activation by the oneshot below, from the pinned release archive.
  sops.secrets."jellyfin_oidc_client_secret" = {
    sopsFile = ../../secrets/jellyfin-oidc.yml;
    owner = "jellyfin";
    group = "jellyfin";
    mode = "0400";
  };

  systemd.services.jellyfin-sso-setup = {
    description = "Install the Jellyfin SSO-Auth plugin and its Zitadel provider config";
    wantedBy = [ "multi-user.target" ];
    before = [ "jellyfin.service" ];
    path = with pkgs; [
      unzip
      coreutils
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "jellyfin";
      Group = "jellyfin";
      UMask = "0077";
    };
    script = ''
      set -eu
      plugins=/var/lib/jellyfin/plugins
      conf=$plugins/configurations
      rm -rf "$plugins/SSO-Auth"
      mkdir -p "$plugins/SSO-Auth" "$conf"
      unzip -q -o ${ssoAuthPlugin} -d "$plugins/SSO-Auth"
      cat ${ssoAuthConfigHead} ${config.sops.secrets."jellyfin_oidc_client_secret".path} ${ssoAuthConfigTail} \
        > "$conf/SSO-Auth.xml"
      chmod 600 "$conf/SSO-Auth.xml"
    '';
  };

  # The plugin folder and the provider config are read once, at startup: a new
  # plugin version or a new XML template only takes effect on a restart. Both
  # are store paths, so this fires exactly when one of them changes (a client
  # secret rotation is NOT covered: restart jellyfin-sso-setup and jellyfin
  # after a `sops` edit).
  systemd.services.jellyfin.restartTriggers = [
    ssoAuthPlugin
    ssoAuthConfigHead
    ssoAuthConfigTail
  ];

  # Public exposure via Pangolin (newt, site "tower"): jellyfin.marcpartensky.com
  # -> the Sablier front (9080), NOT the app port: the pod sleeps once its
  # session expires, and only a request through the front wakes it. The
  # healthcheck has to move with the target (/ping on 9080, answered by Traefik
  # before any router): a probe on /health of the app would wake it every 30 s,
  # forever, which is exactly what this migration removes.
  services.newt.blueprint.proxy-resources.jellyfin = {
    name = "jellyfin";
    protocol = "http";
    full-domain = "jellyfin.marcpartensky.com";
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

  networking.firewall = {
    allowedTCPPorts = [ 8096 ]; # web interface + clients (Roku, mobile)
    allowedUDPPorts = [ 7359 ]; # automatic server discovery on the LAN
  };

  # ---------------------------------------------------------------------------
  # k3s workload, scaled to zero by Sablier
  # ---------------------------------------------------------------------------
  # 650 MB of RSS for a library watched a few evenings a week: the service runs
  # as a k3s Deployment on hostNetwork and Sablier scales it back to 0 after a
  # session expires (services/sablier, kubernetes provider).
  #
  # The container is `alpine` + the store binary + /nix/store bind-mounted, the
  # same shape as the capybara pod and services/personal-vault: nothing is
  # rebuilt when jellyfin is bumped, the pod always runs the exact package the
  # NixOS config pins. State stays on the host (/var/lib/jellyfin,
  # /var/cache/jellyfin, /srv/media): a pod that is recreated finds its
  # database, its plugins and its libraries untouched.
  #
  # TRADE-OFF, explicit: a client that dials 192.168.1.44:8096 directly, and the
  # UDP auto-discovery on 7359, no longer wake the service. Only the two front
  # names do (jellyfin.marcpartensky.com through Pangolin, https://jellyfin on
  # the tailnet). Roku/mobile apps pointed at the public domain keep working,
  # the first request just waits on the Sablier page while the pod starts.
  # The unit is GONE, not merely unwatched: `wantedBy = []` kept the unit file
  # in the generation, so switch-to-configuration left the already-running
  # instance holding 8096 and the pod died on "address in use". `enable = false`
  # installs the "-disabled" unit, which systemd never loads, and the switch
  # stops the running one (same pattern as cage-firefox).
  # Kept enabled on purpose: services.jellyfin.package (the pod's command), the
  # jellyfin user/group, /var/lib/jellyfin and the SSO-Auth plugin oneshot.
  systemd.services.jellyfin.enable = false;

  services.k3s.manifests.jellyfin = lib.mkIf (options.services ? k3s) {
    target = "jellyfin.yaml";
    content = [
      {
        apiVersion = "v1";
        kind = "Namespace";
        metadata.name = "jellyfin";
      }
      {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = {
          name = "jellyfin-branding";
          namespace = "jellyfin";
        };
        data."branding.xml" = branding;
      }
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = {
          name = "jellyfin";
          namespace = "jellyfin";
          labels = {
            app = "jellyfin";
            "sablierapp.dev/enable" = "true";
            "sablierapp.dev/group" = "jellyfin";
          };
        };
        spec = {
          replicas = 1;
          strategy.type = "Recreate";
          selector.matchLabels.app = "jellyfin";
          template = {
            metadata.labels.app = "jellyfin";
            spec = {
              hostNetwork = true;
              dnsPolicy = "ClusterFirstWithHostNet";
              # jellyfin=977, jellyfin group=970; media=967 for the library and
              # render=303 for /dev/dri (VA-API on the Renoir iGPU).
              securityContext = {
                runAsUser = 977;
                runAsGroup = 970;
                supplementalGroups = [
                  967
                  303
                ];
                fsGroup = 967;
              };
              containers = [
                {
                  name = "jellyfin";
                  image = "alpine:3.21";
                  imagePullPolicy = "IfNotPresent";
                  command = [ "${config.services.jellyfin.package}/bin/jellyfin" ];
                  # Exactly the arguments of the systemd unit: same data,
                  # config, cache and log directories, so the pod and the unit
                  # are interchangeable on disk.
                  args = [
                    "--datadir"
                    "/var/lib/jellyfin"
                    "--configdir"
                    "/var/lib/jellyfin/config"
                    "--cachedir"
                    "/var/cache/jellyfin"
                    "--logdir"
                    "/var/lib/jellyfin/log"
                  ];
                  env = [
                    {
                      name = "HOME";
                      value = "/var/lib/jellyfin";
                    }
                  ];
                  ports = [
                    {
                      name = "http";
                      containerPort = 8096;
                      hostPort = 8096;
                    }
                  ];
                  volumeMounts = [
                    {
                      name = "store";
                      mountPath = "/nix/store";
                      readOnly = true;
                    }
                    {
                      name = "data";
                      mountPath = "/var/lib/jellyfin";
                    }
                    {
                      name = "cache";
                      mountPath = "/var/cache/jellyfin";
                    }
                    {
                      name = "media";
                      mountPath = "/srv/media";
                    }
                    {
                      name = "dri";
                      mountPath = "/dev/dri";
                    }
                    # Last, and on a deeper path than the `data` mount it sits
                    # inside: Kubernetes sorts mounts by path length, so the
                    # runner always overrides the directory it lives in.
                    {
                      name = "branding";
                      mountPath = "/var/lib/jellyfin/config/branding.xml";
                      subPath = "branding.xml";
                      readOnly = true;
                    }
                  ];
                  # Sablier reports the workload ready from this probe, and the
                  # first request after a wake must land on a serving instance.
                  readinessProbe = {
                    exec.command = [
                      "wget"
                      "-q"
                      "-O"
                      "/dev/null"
                      "http://127.0.0.1:8096/health"
                    ];
                    initialDelaySeconds = 5;
                    periodSeconds = 10;
                    timeoutSeconds = 3;
                    # migrations on a fresh major version are slow, not broken
                    failureThreshold = 30;
                  };
                  resources = {
                    requests = {
                      cpu = "100m";
                      memory = "256Mi";
                    };
                    limits.memory = "2Gi";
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
                  name = "data";
                  hostPath = {
                    path = "/var/lib/jellyfin";
                    type = "Directory";
                  };
                }
                {
                  name = "cache";
                  hostPath = {
                    path = "/var/cache/jellyfin";
                    type = "Directory";
                  };
                }
                {
                  name = "media";
                  hostPath = {
                    path = "/srv/media";
                    type = "Directory";
                    # /srv/media/tvshows is a bind mount to the external disk
                    # (cf. profiles/tower): private propagation would hide a
                    # mountpoint created or remounted after the pod started.
                    mountPropagation = "HostToContainer";
                  };
                }
                {
                  name = "dri";
                  hostPath = {
                    path = "/dev/dri";
                    type = "Directory";
                  };
                }
                {
                  name = "branding";
                  configMap.name = "jellyfin-branding";
                }
              ];
            };
          };
        };
      }
    ];
  };

  # The library scan is a scheduled task INSIDE Jellyfin: it only runs while the
  # process is up, so behind a door the pod would stay asleep all night and the
  # scan would simply never fire. This timer wakes it once a night THROUGH the
  # Sablier front (a plain request opens a session of `sessionDuration`), which
  # gives Jellyfin's own scheduled tasks their window; the door then puts the pod
  # back to sleep on its own after 30 idle minutes.
  systemd.services.jellyfin-nightly-wake = {
    description = "Wake Jellyfin through its Sablier door, for the nightly library scan";
    after = [
      "k3s.service"
      "network-online.target"
      "sablier.service"
    ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "jellyfin-nightly-wake" ''
        set -u
        front="http://127.0.0.1:${toString config.services.sablier.front.port}/"
        host="Host: jellyfin.marcpartensky.com"
        # First call asks the door to start the pod; the loop proves the app
        # actually answers before the scan window opens.
        curl -fsS -o /dev/null -H "$host" "$front" || true
        for i in $(seq 1 30); do
          sleep 5
          code=$(curl -s -o /dev/null -w '%{http_code}' -H "$host" "$front")
          # Sablier's waiting page is a 200; the app itself redirects "/" to
          # /web/ (302). So a 3xx is the proof the pod is up and serving.
          case "$code" in
            30[12378])
              echo "jellyfin awake after $((i * 5))s"
              exit 0
              ;;
          esac
        done
        echo "jellyfin still behind the door after 150s" >&2
        exit 1
      '';
    };
  };

  systemd.timers.jellyfin-nightly-wake = {
    description = "Nightly window for Jellyfin's scheduled library scan";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "03:30";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };

  services.sablier.kubernetesFrontedServices.jellyfin = {
    displayName = "Jellyfin";
    publicHost = "jellyfin.marcpartensky.com";
    intraName = "jellyfin";
    target = "http://127.0.0.1:8096";
    # A film pauses longer than five minutes: 30 min of silence before the pod
    # goes away, so a paused playback does not kill the session.
    sessionDuration = "30m";
  };

  # No direct opening to the Internet: tower is behind NAT, only the
  # Pangolin tunnel (newt) exposes Jellyfin, and the Jellyfin auth filters access.
}
