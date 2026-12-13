{ config, lib, pkgs, ... }:
# Single MCP host (Rust): owns every stdio MCP server once and exposes their
# tools behind one Streamable HTTP endpoint. Hermes then holds one MCP
# connection instead of spawning one process per server per session, and the
# children are an hourglass: spawned on the first call that needs them, killed
# after `idle_timeout_s` without a call (measured at rest on tower: one 24 MB
# process, no child).
#
# This module is the Rust twin of modules/nixos/mcp-host. It is SWITCHED, not
# duplicated: the option set of `services.mcp-host` stays the single source of
# truth for what is hosted (stdioServers, servers, hot knobs, env, cache paths)
# even when that Python daemon is disabled. Flipping `services.mcp-host.enable`
# + `services.mcp-host-rs.enable/takeover` is the whole migration, in both
# directions.
#
# What the Rust host cannot do natively is mount a `.py` server in-process: it
# only knows `command`/`args`/`env`. The 8 hand-written servers and the 5 hot
# modules therefore run as stdio children through mcp/stdio_runner.py, which
# imports the file and serves it on stdin/stdout (same import shim as
# mcp/main.py). A hot module edit is picked up at the next respawn (the reap
# makes it free after `idle_timeout_s`) instead of on the next request.
#
# The binary is compiled on the laptop (never on tower, see build.sh in
# /var/lib/hermes/workspace/mcp-rust) and vendored here as a prebuilt file.
let
  cfg = config.services.mcp-host-rs;
  shared = config.services.mcp-host;

  # Same rule as the Python host: only the servers this file can see in Nix can
  # be hosted. The list is explicit (never derived from mcpServers), see the
  # eval-loop warning in modules/nixos/mcp-host.
  hostedStdio = lib.filterAttrs
    (n: v: (v.command or null) != null)
    (lib.getAttrs shared.stdioServers config.services.hermes-agent.mcpServers);

  # The 5 hot modules of `modulesDir` are served one file per child.
  hotModules = lib.genAttrs cfg.hotModules (n: "${shared.modulesDir}/${n}.py");
  pythonServers = shared.servers // hotModules;

  pythonEnv = pkgs.python3.withPackages (ps: [ ps.fastmcp ] ++ shared.extraPythonPackages);
  # Bridge for the .py servers (three levels up: modules/nixos/mcp-host-rs ->
  # repo root). A wrong path here is silent for the first 17 servers and makes
  # every Python child exit at spawn, so it is spelled out.
  runner = ../../../mcp/stdio_runner.py;

  # JSON string syntax is also a valid TOML basic string.
  q = s: builtins.toJSON (toString s);

  renderServer = name: s: ''
    [[server]]
    name = ${q name}
    command = ${q s.command}
  ''
  + lib.optionalString ((s.args or [ ]) != [ ]) ''
    args = [ ${lib.concatMapStringsSep ", " q (s.args or [ ])} ]
  ''
  + lib.optionalString ((s.env or { }) != { }) ''
    env = { ${
      lib.concatStringsSep ", "
      (lib.mapAttrsToList (k: v: "${q k} = ${q v}") (s.env or { }))
    } }
  ''
  + "\n";

  renderPython = name: path: renderServer name {
    command = "${pythonEnv}/bin/python3";
    args = [ (toString runner) name (toString path) ];
  };

  manifest = pkgs.writeText "mcp-host-rs-servers.toml" ((''
    [host]
    bind = "127.0.0.1:${toString cfg.port}"
    path = "/mcp"
    idle_timeout_s = ${toString shared.idleTimeoutSeconds}
    call_timeout_s = ${toString cfg.callTimeout}
    start_timeout_s = 120
  '') + lib.concatStrings (lib.mapAttrsToList renderServer hostedStdio)
    + lib.concatStrings (lib.mapAttrsToList renderPython pythonServers)
    + lib.concatStrings (lib.mapAttrsToList renderServer cfg.extraServers));

  # Names turned off in config.yaml by activation: every server this host owns,
  # plus the ghost entries the shared module tracks.
  disabledInConfig = lib.unique (
    builtins.attrNames hostedStdio
    ++ builtins.attrNames pythonServers
    ++ builtins.attrNames cfg.extraServers
    ++ shared.staleStdioServers
  );

  package = pkgs.runCommand "mcp-host-rs" { } ''
    install -Dm0755 ${./mcp-host} $out/bin/mcp-host
  '';
in
{
  options.services.mcp-host-rs = {
    enable = lib.mkEnableOption "single MCP host (Rust) for Hermes";

    takeover = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Flip Hermes onto this host: one `hermes-tools` URL entry (same name as
        the Python host, so the `mcp__hermes-tools__` namespace survives) and
        `enabled = false` on every hosted server in config.yaml.
      '';
    };

    entryName = lib.mkOption {
      type = lib.types.str;
      default = "hermes-tools";
      description = ''
        Name of the single MCP entry Hermes reads. Tool names become
        `mcp__<entryName>__<tool>`; the Python host used `hermes-tools` and the
        skills cite that prefix.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 18333;
      description = ''
        Loopback port. Never expose it: only Hermes talks to it.

        Not 18090: that port is the local end of the hugues-llm-tunnel
        (provider `hugues`). The host holding it made the tunnel fail to
        bind for two hours (observed 07/12/2026).
      '';
    };

    callTimeout = lib.mkOption {
      type = lib.types.int;
      default = 300;
      description = "Per tool call budget, in seconds.";
    };

    hotModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "adguard" "ucpa" ];
      description = ''
        Names of `@tool` modules of `services.mcp-host.modulesDir` served as
        stdio children (one child per module).
      '';
    };

    extraServers = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          command = lib.mkOption { type = lib.types.str; };
          args = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          env = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = { };
          };
        };
      });
      default = { };
      example = lib.literalExpression ''
        {
          nextcloud = {
            command = "podman";
            args = [ "run" "-i" "--rm" "ghcr.io/cbcoutinho/nextcloud-mcp-server:latest" ];
          };
        }
      '';
      description = ''
        Additional servers hosted on demand and not declared in Nix elsewhere
        (ex. a container started over stdio). They are also turned off in
        config.yaml.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.mcp-host-rs = {
      description = "Single MCP host (stdio servers owned once, one HTTP endpoint)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      environment = shared.env // {
        MCP_HOST_MANIFEST = "${manifest}";
        HOME = "/var/lib/hermes";
        # Spawned children inherit this PATH: gitea-mcp and npx need it, and so
        # does podman for the container-backed child.
        # mkForce: systemd 260 (nixpkgs 26.05) already defines
        # `environment.PATH` at NORMAL priority in systemd.nix, so a plain
        # definition here aborts the whole eval with "conflicting definition
        # values" and tower cannot be switched at all. This value is a superset
        # for our use (system packages + the hermes profile + ~/.local/bin).
        PATH = lib.mkForce "/run/current-system/sw/bin:/etc/profiles/per-user/hermes/bin:/var/lib/hermes/.local/bin";
      };

      serviceConfig = {
        ExecStart = "${package}/bin/mcp-host ${manifest}";
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 2;
        # Background weight: it must never compete with the interactive agent
        # at equal priority, and it should not sit in the 2-thread hermes cpuset.
        Slice = "background.slice";
        TimeoutStopSec = 30;
        KillMode = "control-group";
        # A child may be `podman run` (ex. nextcloud-mcp): rootless podman needs
        # its own cgroup subtree and a writable /sys/fs/cgroup, hence the
        # delegation and the two relaxations below.
        Delegate = true;
        ProtectControlGroups = false;
        PrivateTmp = false;
      };
    };

    # Hermes side. `settings` is copied verbatim into config.yaml and deep
    # merged, which is the only way to carry `transport` (the typed mcpServers
    # submodule has no such key).
    services.hermes-agent.mcpServers = lib.mkIf cfg.takeover {
      ${cfg.entryName} = {
        url = "http://127.0.0.1:${toString cfg.port}/mcp";
        timeout = 300;
      };
    };

    # Streamable HTTP, not SSE: services/hermes carries the key through
    # `settings` (the typed mcpServers submodule has no `transport`).
    services.hermes.mcpHostTransport = lib.mkIf cfg.takeover "http";

    # Turning off the servers this host owns. `settings.mcp_servers.<n>.enabled
    # = false` does not hold (mcpServersToConfig rewrites mcp_servers at normal
    # priority and wins), so activation rewrites config.yaml after the merge.
    system.activationScripts."hermes-mcp-host-rs-takeover" =
      lib.mkIf cfg.takeover
        (lib.stringAfter [ "hermes-agent-setup" ] ''
          ${pkgs.python3.withPackages (ps: [ ps.pyyaml ])}/bin/python ${../mcp-host/disable-stdio.py} \
            "${config.services.hermes-agent.stateDir}/.hermes/config.yaml" \
            ${lib.escapeShellArg (builtins.toJSON disabledInConfig)} \
            ${lib.escapeShellArg (builtins.toJSON shared.purgedServers)}
        '');
  };
}
