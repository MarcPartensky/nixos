{
  config,
  lib,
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
  #     stays where it is today: projectRoleCheck on the Zitadel project decides
  #     who may log in, Jellyfin decides what they may do.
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
  # -> 127.0.0.1:8096. `site` omitted: Pangolin assigns the site that applies the
  # blueprint. `proxy-resources` key + `protocol` field = schema actually
  # understood by the VPS Pangolin (cf. detailed comment in services/newt).
  # No Pangolin auth: Jellyfin has its own authentication (now including the
  # Zitadel SSO) and the native apps (Roku, mobile) do not know how to go
  # through a browser SSO.
  services.newt.blueprint.proxy-resources.jellyfin = {
    name = "jellyfin";
    protocol = "http";
    full-domain = "jellyfin.marcpartensky.com";
    targets = [
      {
        hostname = "127.0.0.1";
        port = 8096;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = 8096;
          path = "/health";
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

  # No direct opening to the Internet: tower is behind NAT, only the
  # Pangolin tunnel (newt) exposes Jellyfin, and the Jellyfin auth filters access.
}
