{
  config,
  pkgs,
  lib,
  inputs,
  ...
}: let
  # claude-code pinned newer than nixpkgs 26.05 (2.1.223).
  # The API rejects Opus 5.5 models below 2.1.280:
  #   "API Error: 400 Claude Code 2.1.223 does not support this model;
  #    version 2.1.280 or newer is required."
  # Fable 5.2 (claude-fable-5-2) only appears in the CLI selector from 2.1.321
  # (upstream CHANGELOG), and Opus 5.6 / Sonnet 5.6 need 2.1.354, hence the
  # 2.1.357 pin: without it the provider claude-subscription-directsdk cannot
  # offer these models, whatever its config.
  # The nixpkgs package takes its manifest (version + per-platform checksums)
  # as an argument, read from ./claude-code-manifest.json. The 2.1.357 one was
  # computed on 23/12/2026 from the binaries Anthropic publishes on npm
  # (@anthropic-ai/claude-code-<platform>): same method checked on 2.1.325,
  # identical checksums to the official manifest. Update = recopy
  # https://downloads.claude.ai/claude-code-releases/<version>/manifest.json.
  claudeCode = pkgs.claude-code.override {
    manifest = lib.importJSON ./claude-code-manifest.json;
  };

  # --- Claude subscription provider (DirectSDK plugin) ---------------------
  # Runs Hermes turns on marc's Claude plan through the UNMODIFIED official
  # `claude` binary: the plugin never reads the login itself. It used to be
  # installed by hand (`hermes plugins install`), so its version lived only on
  # tower's disk. Pinned here at v0.5.10, the revision reviewed in the Hermes
  # plugin catalog (plugin-catalog/claude-subscription-directsdk.yaml).
  # Update = new rev + hash, together with the claude-code pin above when the
  # plugin's README asks for a newer CLI.
  claudeProvider = "claude-subscription-directsdk-experimental";
  claudeDirectSdkPlugin = let
    src = pkgs.fetchFromGitHub {
      owner = "NousResearch";
      repo = "hermes-official-plugins";
      rev = "4ee5f2e99f354acd93753763439c268fa40af808";
      hash = "sha256-5Z3M3J7+ezgDi/l+SCDN5kHE24X4MlECI+jsx3omR4U=";
    };
  in
    pkgs.runCommandLocal "claude-subscription-directsdk" {} ''
      cp -r ${src}/claude-subscription-directsdk $out
      grep -q '^name: ${claudeProvider}$' $out/plugin.yaml
    '';

  # Default model: Muse Ember, or the Claude plan (services.hermes.claudeByDefault).
  # Both sets declare the SAME keys on purpose: the activation deep-merges into
  # config.yaml and never drops a key, so one missing here would keep the value
  # of the other mode (a stale base_url sends the turn to the wrong provider).
  museModel = {
    provider = "openrouter";
    default = "meta/muse-ember-1.1";
    base_url = "https://openrouter.ai/api/v1";
    api_mode = "codex_responses";
    context_length = 1048576;
    supports_vision = true;
  };
  claudeModel = {
    provider = claudeProvider;
    default = "claude-sonnet-5-6[1m]";
    base_url = "process://${claudeProvider}";
    api_mode = "chat_completions";
    context_length = 1000000;
    supports_vision = true;
  };

  # MCP Pangolin: no more package here. The server is mounted by
  # modules/nixos/mcp-host directly from ./pangolin-mcp.py (entry
  # `pangolin` of profiles/tower/configuration.nix), so the binary
  # writePython3Bin was no longer useful and was no longer referenced any
  # where: it only evaluated a python package on each host eval.
  # Upstream hermes-agent fix (services/hermes/hermes-agent-managed-home.py):
  # secure_parent_dir() in hermes_constants.py chmods the parent of credential
  # files (the hermes home itself: auth.json lives at its root) to 0700 on every
  # save, with no managed-install carve-out -- unlike apply_secure_dir_policy()
  # and ensure_private_store(), which both skip managed installs by design. On
  # this host the home is group-shared with marc (0750 + ACLs, cf.
  # profiles/tower/configuration.nix), so every credential save silently
  # re-locked him out; observed live 2026-11-25 02:06:59 (auth.json save, mode
  # 750 -> 700, gateway unaffected). The fixer rewrites the file so the same
  # carve-outs win (managed installs, HERMES_HOME_MODE). Its anchor must match
  # exactly once or the build fails loudly: on an upstream bump that moves the
  # code, update the fixer.
  #
  # WHERE the file lives decides how to patch it. Upstream's package is only the
  # wrapper (bin/, share/, ui-tui/); the Python tree lives in a separate venv
  # derivation, so a postFixup on the package never sees hermes_constants.py
  # (observed: "expected exactly one hermes_constants.py ... found []"). This
  # derivation ships a patched copy as a Python module and hands it to
  # extraPythonPackages, the upstream hook: the wrapper puts those entries on
  # PYTHONPATH, which Python searches BEFORE the venv's site-packages (verified
  # on this host: a PYTHONPATH copy of hermes_constants.py wins over the venv's).
  # toPythonModule keeps the package in the venv's own Python family, which is
  # what the module filters extraPythonPackages on.
  # Same delivery mechanism for the MCP cache hook (./mcp-ttl-sitecustomize.py):
  # it rides in the same site-packages dir, i.e. the same PYTHONPATH entry, as
  # `sitecustomize.py`. `site` imports that module at interpreter startup, so the
  # patch lands before Hermes reads config.yaml - and it costs nothing when idle
  # (a meta_path hook fires only if/when tools.mcp_schema_cache is imported).
  # It exists because the venv writes the SEP-2549 `ttlMs: 0` hint into the cache
  # and then reads it back as "expired at once": `lazy: true` silently degraded
  # to an eager connect for every server, which is the startup stampede lazy is
  # supposed to remove (measured 2026-12-05, see the hook's docstring).
  hermesConstantsManagedHome =
    config.services.hermes-agent.package.python.pkgs.toPythonModule (
      pkgs.runCommand "hermes-constants-managed-home"
        {
          nativeBuildInputs = [ pkgs.python3 ];
        }
        ''
          site=$out/${config.services.hermes-agent.package.python.sitePackages}
          mkdir -p "$site"
          cp ${inputs.hermes-agent}/hermes_constants.py "$site/hermes_constants.py"
          chmod u+w "$site/hermes_constants.py"
          python3 ${./hermes-agent-managed-home.py} $out
          # Hermes-local patches, each reached through `sitecustomize` (imported by
          # `site` at interpreter startup, from this PYTHONPATH entry):
          # - mcp_ttl_sitecustomize.py: MCP schema cache, SEE its docstring.
          # - prompt_history_sitecustomize.py: prompt.history.* backport, SEE its
          #   docstring. It ships session_prompt_history.py beside it.
          # Anchors are checked HERE, at build time: a hermes-agent bump that moves
          # these modules must break the build, not silently restore -32601.
          install -m 0644 ${./mcp-ttl-sitecustomize.py} "$site/mcp_ttl_sitecustomize.py"
          install -m 0644 ${./picker-overlap-sitecustomize.py} "$site/picker_overlap_sitecustomize.py"
          install -m 0644 ${./prompt-history-sitecustomize.py} "$site/prompt_history_sitecustomize.py"
          install -m 0644 ${./session_prompt_history.py} "$site/session_prompt_history.py"
          install -m 0644 ${./matrix-live-send-sitecustomize.py} "$site/matrix_live_send_sitecustomize.py"
          install -m 0644 ${./sitecustomize.py} "$site/sitecustomize.py"
          # matrix-live-send (hook + patch): the functions both sides rely on.
          for anchor in "async def _send_matrix_via_adapter" "async def _matrix_send_core" "def _live_adapter"; do
            grep -q "$anchor" ${inputs.hermes-agent}/gateway/outbound/senders.py || {
              echo "matrix-live-send patch: '$anchor' gone from gateway/outbound/senders.py" >&2
              exit 1
            }
          done
          # The anchors the two hooks patch must still exist in the pinned input.
          grep -q "stored_read_handlers" ${inputs.hermes-agent}/gateway/session_controls.py || {
            echo "prompt-history patch: anchor 'stored_read_handlers' gone from gateway/session_controls.py" >&2
            echo "(hermes-agent moved: update prompt-history-sitecustomize.py, or drop it)" >&2
            exit 1
          }
          grep -q "def canonical_method" ${inputs.hermes-agent}/tui_gateway/contracts/registry.py || {
            echo "prompt-history patch: canonical_method gone from tui_gateway/contracts/registry.py" >&2
            exit 1
          }
          # The picker dedup picker-overlap-sitecustomize.py wraps: the function must still exist
          # and still be the one the payload builders call. A bump that renames or inlines it has
          # to break the build, not silently restore the gutted OpenRouter row.
          grep -q "def _strip_aggregator_overlaps" ${inputs.hermes-agent}/hermes_cli/inventory.py || {
            echo "picker-overlap patch: _strip_aggregator_overlaps gone from hermes_cli/inventory.py" >&2
            echo "(hermes-agent moved: update picker-overlap-sitecustomize.py, or drop it)" >&2
            exit 1
          }
          grep -q "user_models.update" ${inputs.hermes-agent}/hermes_cli/inventory.py || {
            echo "picker-overlap patch: user_models.update gone from hermes_cli/inventory.py" >&2
            exit 1
          }
          echo "prompt-history patch: anchors present in the pinned hermes-agent"
        ''
    );

  # prompt.history.* backport (composer history of Hermes Mobile / Desktop):
  # SEE prompt-history-sitecustomize.py, shipped through
  # hermesConstantsManagedHome above (sitecustomize hook + session_prompt_history.py).
  # DROP that file, its sitecustomize import and session_prompt_history.py once the
  # hermes-agent input moves past upstream 9a9752fd.

  # `site` imports the FIRST sitecustomize it finds on sys.path, and the Nix python
  # ships its own in its site-packages -- which the package wrapper puts at the head of
  # PYTHONPATH (it *appends* its own entries, so a value set on the unit stays first).
  # Without this, sitecustomize.py above never runs and both interpreter hooks are dead
  # code (measured 2026-12-14: the MCP schema-cache patch had never applied either).
  # Every unit that runs a Hermes interpreter must set it, hence the option below.
  hooksSitePackages = "${hermesConstantsManagedHome}/${config.services.hermes-agent.package.python.sitePackages}";


  # `hermes` CLI with the interpreter hooks. The raw package binary never loads
  # them (see above), so a `hermes send` started from it would open a second E2EE
  # client on the gateway's Matrix device: SEE matrix-live-send-sitecustomize.py.
  cliWithHooks = pkgs.writeShellScriptBin "hermes" ''
    export PYTHONPATH=${hooksSitePackages}''${PYTHONPATH:+:$PYTHONPATH}
    exec ${config.services.hermes-agent.package}/bin/hermes "$@"
  '';

  # --- Peers that are off half the time -------------------------------------
  # The SSH forwards below (Hugues's PC, phone, laptop, Mac) die within a
  # second with ssh's 255 whenever their peer is off or asleep. That is the
  # peer's normal state, not a fault of this host -- but
  # switch-to-configuration restarts every unit whose definition changed and
  # counts a failed job, so the same config rebuilt green with the peer on and
  # red with it off (exit 4, activation applied anyway: 05:08:43 on
  # 09/12/2026, both tunnels to Hugues's PC, wintun unreachable).
  #
  # peerTunnels (below) drives two directives per tunnel:
  #   ExecCondition = peerProbe <peer>: systemd SKIPS a unit whose condition
  #     exits 1..254 instead of failing it (measured on tower 09/12/2026:
  #     ActiveState=inactive, Result=success, `systemctl start` returns 0), so
  #     the activation stays green while the peer is away. 255 is the code
  #     systemd reports as a failure and it is exactly what ssh returns on
  #     every transport error: hence the mapping in peerProbe.
  #   startAt = "minutely": a skipped unit is NOT retried by Restart=, so the
  #     timer is the retry loop. One probe per minute, and only while the peer
  #     is away: starting an already-active unit is a no-op.
  #
  # The tunnel is thus down twice as visible as before (unit inactive, not
  # "activating (auto-restart)") and the health page keeps probing its port:
  # a skipped unit means "peer absent", never "silently broken".
  peerTunnels = {
    phone-mcp-tunnel = "phone";
    hugues-vnc-tunnel = "wintun";
    hugues-llm-tunnel = "wintun";
    laptop-vnc-tunnel = "laptop";
    laptop-cdp-tunnel = "laptop";
    renthop-cdp-tunnel = "mac";
    mac-cdp-tunnel = "mac";
    mac-mcp-chrome-tunnel = "mac";
  };

  # Exit 0 = the peer accepts a session, exit 1 = it does not. Anything but
  # ssh's own 255 counts as "peer answered": on Hugues's Windows box the
  # remote `true` is cmd.exe's, which answers "not recognized" with a non-zero
  # status -- the transport worked, the tunnel will open.
  peerProbe = host:
    pkgs.writeShellScript "hermes-tunnel-probe-${host}" ''
      rc=0
      ${pkgs.openssh}/bin/ssh -o BatchMode=yes -o ConnectTimeout=4 \
        -o ControlMaster=no -o ControlPath=none ${host} true || rc=$?
      if [ "$rc" -eq 255 ]; then
        echo "peer ${host} absent (ssh 255): unit skipped, not failed"
        exit 1
      fi
      exit 0
    '';
in {
  # Option: the Matrix token of the @hermes bot (hermes_matrix_env key of
  # secrets/hermes-matrix.yml). The recipients of this sops file do
  # NOT contain the age keys of anywhere/laptop: only enable it on
  # hosts able to decrypt it (tower), otherwise the activation (setupSecrets)
  # fails and hermes-agent starts without its env file.
  options.services.hermes.enableMatrixToken = lib.mkEnableOption ''
    the Matrix token of the @hermes bot (secrets/hermes-matrix.yml, recipients = tower only)
  '';

  # Option: the token of Hermes's dedicated Discord bot (native voice + text, profile
  # `discord-bridge`). Same constraint as enableMatrixToken: the recipients
  # of secrets/hermes-discord.yml do not include anywhere/laptop, so only
  # enable it on tower, otherwise the activation (setupSecrets) fails and
  # hermes-agent starts without its env file.
  options.services.hermes.enableDiscordToken = lib.mkEnableOption ''
    the Discord token of the Hermes bot (secrets/hermes-discord.yml, recipients = tower only)
  '';

  # Option: the Gitea MCP server. It reads secrets/gitea-mcp.yml (recipients =
  # tower only) via GITEA_ACCESS_TOKEN_FILE: importing it elsewhere would
  # reference an undeclared secret (eval error) or an undecryptable one.
  options.services.hermes.enableGiteaMcp = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Declare the Gitea MCP server (secrets/gitea-mcp.yml, tower only).";
  };

  # Option: the Gemini key (secrets/hermes-gemini.yml, recipients = tower
  # only). True on tower, false on a fallback host that cannot
  # decrypt this file: without it, setupSecrets fails and nothing is written.
  options.services.hermes.enableGeminiToken = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Declare the Gemini key (secrets/hermes-gemini.yml, tower only).";
  };

  # Option: the NanoGPT key (secrets/hermes-nanogpt.yml, tower only). NanoGPT
  # is NOT built in: the custom provider block below is what makes it appear in
  # the picker. 0 % on auto-routed models, 5 % when pinning one upstream.
  # Default FALSE for the same reason (placeholder until the account exists).
  options.services.hermes.enableNanogptToken = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Declare the NanoGPT key and provider (secrets/hermes-nanogpt.yml, tower only).";
  };

  # Option: the direct DeepSeek account key (secrets/deepseek.yml, recipients =
  # tower only). True on tower, false on a fallback host that cannot decrypt
  # this file: without it, setupSecrets fails and NOTHING is written, which
  # aborts the whole activation (services, /etc, udev rules).
  options.services.hermes.enableDeepseekToken = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Declare the DeepSeek key (secrets/deepseek.yml, tower only).";
  };

  # Option: launch the hermes-agent gateway (chat) on this host. Default active
  # everywhere this module is imported. Turning it off (e.g. racknerd VPS, where chat
  # is inert: no Matrix/Discord token, DirectSDK model without claude
  # login) removes the service, ollama, claude-code (unfree) and the MCPs, but
  # KEEPS the hermes user + SSH key + sudo nixos-rebuild (remote access).
  options.services.hermes.enableAgent = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Launch the hermes-agent gateway (chat) on this host.";
  };

  # Option: open every new session on the Claude plan instead of Muse Ember.
  # Off by default: unpinned crons and sub-agents would draw on the same plan
  # limits as marc's own Claude chats. On, Muse becomes the first fallback.
  options.services.hermes.claudeByDefault = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Use the Claude subscription (DirectSDK plugin) as the default model.";
  };

  # CPUs reserved EXCLUSIVELY for hermes.slice (cgroup v2 root partition).
  # null = no isolation. The value depends on the host hardware (tower:
  # "12-15", i.e. the 2 physical cores 6 and 7), it cannot be guessed: a
  # laptop with 12 threads has no cpu12-15, and an invalid value prevents
  # hermes-agent from starting (AllowedCPUs rejected by systemd). To be declared per
  # host, then.
  options.services.hermes.cpuIsolation = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    example = "12-15";
    description = "CPUs reserved exclusively for hermes.slice (null = no isolation).";
  };

  # MCP servers that Hermes must NOT connect to at session start: `lazy: true`
  # makes their tools appear from cache/mcp_schema_cache.json and defers the
  # spawn/connection to the first tool call (docs: features/mcp, "Lazy start").
  #
  # Why it matters on tower (measurement of 05/12/2026, `hermes mcp test`):
  # a live connect costs 15.1 s for nextcloud, 12.6 s for btsh, 9.4 s for tts,
  # 8.7 s for hermes-tools, 5.9 s for arrmcp, and FAILS after 18-27 s for a peer
  # that is asleep or down. Every Desktop window's backend, the gateway, the
  # dashboard and the mobile serve pay that bill at startup, for servers the
  # session may never use. Lazy: 0 connection, 0 child, tools still listed.
  #
  # Precondition, verified for each name before enabling it: the schema cache
  # entry must be COMPLETE (one live `hermes mcp test <name>` gives the real
  # tool count; the cache must hold the same names). An incomplete entry makes
  # the session register fewer tools than the server exposes - silently. An
  # entry that does not exist at all falls back to the eager connect, so the
  # server keeps working, it just keeps its startup cost.
  #
  # Freshness: the cache fingerprint covers command/args/url/transport/tools
  # filters but not `lazy`, so flipping this costs no cache invalidation. A
  # server that changes its tools (or a mcp-host daemon rebuilt with a new
  # stdio server) does NOT refresh the lazy listing by itself: delete that
  # server's entry from cache/mcp_schema_cache.json to force a live connect.
  options.services.hermes.lazyMcpServers = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "nextcloud" "arrmcp" "tts" ];
    description = ''
      MCP servers declared with `lazy: true` (start on first tool call).
      Leave empty on a host that does not declare those servers: the setting
      would create stub entries in its config.yaml.
    '';
  };

  # Transport of the single MCP URL entry (`hermes-tools`). The typed
  # `mcpServers` option has no `transport` key, so it is carried through
  # `settings`; its value depends on which host serves the entry:
  #   sse  -> Python daemon modules/nixos/mcp-host (mount in /sse, /messages)
  #   http -> Rust host modules/nixos/mcp-host-rs (streamable HTTP on /mcp)
  # Hermes' client supports both (verified 06/12/2026 with `hermes mcp test`
  # against the Rust host: 93 then 382 tools listed).
  options.services.hermes.mcpHostTransport = lib.mkOption {
    type = lib.types.enum [ "sse" "http" ];
    default = "sse";
    description = "Transport of the `hermes-tools` MCP entry.";
  };

  # site-packages directory holding the Hermes-local interpreter hooks
  # (sitecustomize.py: MCP schema cache + prompt.history backport). Read-only:
  # units that run a Hermes interpreter must put it FIRST on PYTHONPATH, or `site`
  # imports the Nix python's own sitecustomize and the hooks never run.
  options.services.hermes.hooksSitePackages = lib.mkOption {
    type = lib.types.str;
    readOnly = true;
    description = "Interpreter-hook site-packages to prepend to PYTHONPATH.";
  };

  options.services.hermes.cliWithHooks = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    description = "`hermes` CLI that loads the interpreter hooks; use it for any `hermes send`.";
  };

  # hermes no longer has direct access to nixos-rebuild: only the wrapper
  # gated (refuses --impure + serialization lock), see the module.
  imports = [
    ../../modules/nixos/nixos-rebuild-gated
    # Compilation ban for hermes on tower (marc's policy,
    # 25/11/2026): /etc/hermes-no-compile shims + shell block in
    # /var/lib/hermes/.bashrc. The module is limited to tower (the deck, though, must
    # be able to compile).
    ../../modules/nixos/hermes-no-compile
  ];

  config = lib.mkMerge [
    {
    # --- hermes user (remote SSH access + sudo nixos-rebuild) ---
    # Defined here for ALL hosts, even when the gateway is off
    # (enableAgent = false): it is through this user that hermes@tower
    # deploys and diagnoses remote hosts. The hermes-agent module must
    # not recreate it (createUser = false).
    users.groups.hermes = {};
    users.users.hermes = {
      isSystemUser = true;
      group = "hermes";
      home = "/var/lib/hermes";
      createHome = true;
      shell = pkgs.bashInteractive;
      # subuid/subgid range for rootless podman (agents: tool containers
      # throwaway). Without it, `podman pull` fails at unpack on
      # "potentially insufficient UIDs or GIDs available in user namespace".
      # 200000 to avoid overlapping marc's range (100000:65536).
      subUidRanges = [{ startUid = 200000; count = 65536; }];
      subGidRanges = [{ startGid = 200000; count = 65536; }];
      # Both agent keys of the mesh: hermes@tower and hermes@laptop. Every host
      # running this module accepts either one, so the agent can hop from any
      # machine to any other (tower, laptop) without a separate authorization.
      # nix-builder@tower: key pair DEDICATED to tower's nix-daemon for
      # distributed builds (nix.buildMachines of profiles/tower). Authorized here in a
      # declarative way (so via /etc/ssh/authorized_keys.d/hermes, which sshd reads
      # even when the home is group-writable): in ~/.ssh/authorized_keys,
      # sshd StrictModes silently ignored it when /var/lib/hermes was
      # in 2770 (observed on 25/11/2026 on the laptop -> "Permission denied").
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKF3huPUXHP6P6SBXHHw9k7HGh6Cs8ntoRk2pnqrG2Hc hermes@tower"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMTNk2eJYoD87QP/Ajg6iCX/EwYCjVVvoTfTAFqh2qnW hermes@laptop"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIItlIA6k7s5q58FQBvof2aJ5ZljvA2vhhhRJqap6uVCb nix-builder@tower"
      ];
    };
    services.hermes-agent.createUser = false;

    # SYSTEM python3 (not the one from the sealed venv): the SSH startup probe of
    # Hermes Desktop runs `python3 -c ...` on the remote machine to read
    # ~/.hermes-update-in-progress. Without python3 in the ssh PATH, ANY
    # Desktop SSH connection fails with "Could not prove that the remote Hermes install
    # is clear for SSH startup." (verified on 27/09/2026)
    # claude-code (unfree) is added ONLY if the gateway runs on this host:
    # it is only used by the claude-subscription-directsdk provider (Matrix).
    environment.systemPackages = [pkgs.python3] ++ lib.optionals config.services.hermes.enableAgent [
      claudeCode
      # shadows the raw CLI that addToSystemPackages installs
      (lib.hiPrio cliWithHooks)
    ];

    # --- Direct SSH access from hermes (tower) to the other hosts that import
    # this module (laptop, anywhere): opens a shell (et-session + zellij) to
    # act/build directly on the machine, without copy-paste by marc.
    # Same key as the one already placed for root on anywhere (25/09/2026).
    security.sudo.extraRules = [
      # marc: direct access kept (he owns the machine).
      {
        users = ["marc"];
        commands = [
          {
            command = "/run/current-system/sw/bin/nixos-rebuild";
            options = ["NOPASSWD"];
          }
          {
            command = "/nix/store/*-nixos-rebuild/bin/nixos-rebuild";
            options = ["NOPASSWD"];
          }
          {
            command = "/run/current-system/sw/bin/nixos-rebuild-gated";
            options = ["NOPASSWD"];
          }
          {
            command = "/nix/store/*-nixos-rebuild-gated/bin/nixos-rebuild-gated";
            options = ["NOPASSWD"];
          }
        ];
      }
    ];

    # --- git: nixos-rebuild runs as root even when launched by hermes ---
    # without this, libgit2 refuses to open a flake owned by marc
    programs.git = {
      enable = true;
      config.safe.directory = ["/home/marc/git/nixos"];
      # Commits made by the agent in marc's repos must carry HIS identity.
      # A machine-derived one (hermes@tower.local) makes the history
      # unattributable and is never what he wants to publish.
      config.user.name = "marc";
      config.user.email = "marc@marcpartensky.com";
    };
    }

    # --- hermes-agent gateway (chat): active by default, switchable per host ---
    (lib.mkIf config.services.hermes.enableAgent {
    # --- declaration of postgresql needs ---
    # nixos automatically merges these lists with those of the postgres module
    services.postgresql.ensureDatabases = ["hermes"];
    services.postgresql.ensureUsers = [
      {
        name = "hermes";
      }
    ];

    # --- service hermes ---
    services.hermes-agent = {
      enable = true;

      # Upstream hermes-agent fix: secure_parent_dir() in hermes_constants.py
      # re-locks the group-shared home on every credential save. The patch ships
      # as hermesConstantsManagedHome (let block above), through
      # extraPythonPackages -- NOT as a postFixup here: the file lives in the
      # upstream venv, not in this package's $out, so a postFixup can never see
      # it. See the comment above that derivation for the full story.
      environmentFiles =
        [ config.sops.secrets."hermes_env".path ]
        ++ lib.optional config.services.hermes.enableMatrixToken config.sops.secrets."hermes_matrix_env".path
        ++ lib.optional config.services.hermes.enableDiscordToken config.sops.secrets."hermes_discord_env".path
        # API_SERVER_KEY: the encrypted value is the BARE KEY (64 hex), not a
        # dotenv "API_SERVER_KEY=...". The module only CONCATENATES the
        # environmentFiles into $HERMES_HOME/.env, so the key arrived alone on
        # a line without a variable name: API_SERVER_KEY stayed empty,
        # the api_server refuses to start without a usable key (min 16 chars), and
        # the Discord bridge (services/discord-bot -> 127.0.0.1:8642) no longer had
        # a listener. A sops-nix template prefixes the key.
        ++ [ config.sops.templates."hermes-api-server.env".path ]
        # DEEPSEEK_API_KEY (direct account), consumed by the custom
        # provider deepseek: without this file the provider exists but the call goes
        # out without a token and returns 401. secrets/deepseek.yml is encrypted
        # for tower only, so a fallback host turns enableDeepseekToken off.
        ++ lib.optional config.services.hermes.enableDeepseekToken
        config.sops.secrets."hermes_deepseek_env".path
        ++ [
          # MODEL_API_KEY (Meta Model API account, INTEGRATED meta-ai provider).
          # Same mechanism, dotenv content. REAL key set on 20/11/2026
          # (48 chars, LLM_ prefix; catalog muse-spark/wonder/ember + sam-3.1).
          # It lived in secrets/meta.yml, which no module read, so this
          # declaration kept a 24-char placeholder alive: the provider ran
          # without a usable key. Value moved into hermes-agent.yml on
          # 28/11/2026. Rotation: sops set secrets/hermes-agent.yml, never the
          # file by hand.
          config.sops.secrets."hermes_meta_env".path
        ]
        # GOOGLE_API_KEY (Google AI Studio key, INTEGRATED gemini provider).
        # dotenv content. Verified on 20/11/2026: 65 models listed by
        # /v1beta/models, gemini-3.8-flash and gemini-4-argon available.
        # Rotation: sops set secrets/hermes-gemini.yml, never the file by
        # hand. OPTIONAL: secrets/hermes-gemini.yml only has the age key of
        # tower as recipient, so any other host (fallback laptop)
        # must turn off this flag, otherwise setupSecrets aborts its activation.
        ++ lib.optional config.services.hermes.enableGeminiToken
        config.sops.secrets."hermes_gemini_env".path
        # GEMINI_API_KEY, the SECOND Gemini credential: AI Studio key of
        # marc's YouTube Google account. Only the two canonical keys live in
        # sops (this one and GOOGLE_API_KEY): they rebuild the machine without a
        # human. The five extra free-tier accounts are runtime pool credentials
        # (`hermes auth add gemini`, stored in auth.json) archived in the agent
        # vault, so adding one costs no rebuild and no nix line.
        ++ lib.optional config.services.hermes.enableGeminiToken
        config.sops.secrets."hermes_gemini_ytb_env".path
        # AI gateway key, same mechanism (dotenv content merged into
        # $HERMES_HOME/.env by the module, then read by the agent process).
        # NanoGPT = custom provider declared under `providers:` below.
        # Prepaid: no key, no charge, hence the enable* flag.
        ++ lib.optional config.services.hermes.enableNanogptToken
        config.sops.secrets."hermes_nanogpt_env".path;
      addToSystemPackages = true;

      # sealed nix venv -> mem0 deps (mem0ai) installed at runtime in a durable target
      environment.HERMES_LAZY_INSTALL_TARGET = "/var/lib/hermes/.hermes/lazy-python";

      # --- Claude subscription: one binary for EVERY Hermes process ---
      # The unit PATH (extraPackages below) only covers hermes-agent and
      # hermes-backend. hermes-mobile-serve (phone, ai.marcpartensky.com) has a
      # bare systemd PATH, where the plugin answers "Claude Code is not
      # installed". These variables land in $HERMES_HOME/.env, which every
      # Hermes process of this home reads: gateway, mobile, webapp, desktop, CLI.
      # Stable path rather than a store path: a server that is not restarted by
      # a switch keeps a valid binary even after a garbage collection.
      environment.CLAUDE_SUBSCRIPTION_DIRECTSDK_COMMAND = "/run/current-system/sw/bin/claude";
      # The binary is owned by Nix: stops the plugin from running `claude update`.
      environment.DISABLE_AUTOUPDATER = "1";

      # --- Matrix: @hermes bot (Element + mautrix bridges) ---
      # Local listener, NOT the public URL: the detour through the public
      # edge adds 503/504 windows that silently drop megolm key shares
      # (m.room_key to-device). Verified 2026-12-19: 11 consecutive
      # outbound sessions of the Hermes room never reached the Lightning
      # device (live share lost, no server backup), while the earlier
      # sessions all landed in backup. Same loopback as the bridges.
      environment.MATRIX_HOMESERVER = "http://127.0.0.1:8008";
      environment.MATRIX_USER_ID = "@hermes:matrix.marcpartensky.com";
      # bridge rooms = E2EE encrypted (encryption.default=true on the mautrix-signal side)
      environment.MATRIX_E2EE_MODE = "required";
      # bridge room = 3+ members (bridge bot included) -> not classified as DM:
      # reply without mention, and no auto-thread (bridges flatten threads)
      environment.MATRIX_REQUIRE_MENTION = "false";
      environment.MATRIX_AUTO_THREAD = "false";
      # @marc + his Signal ghost (mautrix-signal)
      environment.MATRIX_ALLOWED_USERS = "@marc:matrix.marcpartensky.com,@signal_ad927dda-4064-48ff-8652-01a0d71005e4:matrix.marcpartensky.com";

      # --- Discord: NATIVE DISABLED (see profiles/tower: enableDiscordToken) ---
      # Historically: dedicated bot (voice + text) on the `discord-bridge` profile.
      # Today Discord is served by services/discord-bot (marc's bot) which
      # calls the API server of the default profile under /p/discord-bridge/. The
      # native platform therefore stays disabled: its sops token is a
      # placeholder and discord.py is not in the sealed venv, which
      # made it show up "down" permanently. Allowlist kept for the day
      # it gets re-enabled (@marc only, Discord id).
      environment.DISCORD_ALLOWED_USERS = "478552571510915072";

      # --- Opus (Discord voice): see the "Opus" block below, at the `config` level
      # (the process env is set on the systemd unit, not via `environment`, which
      # only writes $HERMES_HOME/.env) ---

      # --- API Server (OpenAI-compatible): A SINGLE listener per host ---
      # Hermes's topology is "one gateway per host serving all profiles"
      # (multiplex). A secondary profile requesting its API server does NOT get
      # its own port: the default profile's listener serves it under
      # /p/<profile>/... (gateway log: "api_server is served by the default
      # profile's listener at /p/<profile>/ - not starting a second listener").
      # This is what the Discord bridge consumes: services/discord-bot calls
      # http://127.0.0.1:8642/p/discord-bridge/v1/chat/completions.
      # Bind loopback only, mandatory key (sops), never opened to
      # the firewall, never routed by Pangolin.
      environment.API_SERVER_ENABLED = "true";
      environment.API_SERVER_PORT = "8642";

      # psycopg2 built by nix (avoids the manylinux psycopg2-binary wheel)
      # numpy is NO LONGER LISTED HERE: since the addition of "stt-whisper" (onnxruntime ->
      # numpy 2.4.3) the sealed venv provides it itself, and the build of the hermes package
      # FAILS if a package of extraPythonPackages duplicates the venv ("plugin package
      # "numpy" collides with a package in hermes sealed venv"). The venv's numpy
      # (built by nix) also serves runtime lazy-installs: manylinux wheel broken
      # on NixOS (libstdc++.so.6 missing), hence its former presence here.
      # WARNING: the packages MUST be from the venv interpreter. The
      # python family is driven by pm/lock.json (nix/pythonLock.nix, here 3.14); a
      # package from another family is silently filtered by hasPythonModule
      # -> PYTHONPATH without the package. package.python.pkgs follows the venv.
      # hermesConstantsManagedHome (let block above) carries the patched
      # hermes_constants.py: PYTHONPATH precedes the venv's site-packages, so this
      # copy is the one imported at runtime. Same precedence makes
      # hermesPromptHistory's `gateway` package the one the gateway imports.
      extraPythonPackages =
        with config.services.hermes-agent.package.python.pkgs;
        [ psycopg2 ]
        ++ [
          hermesConstantsManagedHome
        ];

      # See the binding above: the hooks only run if `site` finds OUR sitecustomize
      # first, which the package wrapper cannot arrange (it appends PYTHONPATH). The
      # units set it (hermes-agent/hermes-backend below, hermes-mobile-serve and the
      # guests in their own modules) through services.hermes.hooksSitePackages.

      # pyproject dep groups resolved by uv INSIDE the sealed venv (no
      # PYTHONPATH):
      # - "matrix": mautrix[encryption] + python-olm (embedded libolm)
      #   -> gateway Matrix adapter (plugins/platforms/matrix)
      # - "edge-tts": edge-tts SDK (7.2.7, pure python) of the free TTS provider
      #   by default. Without it, the tts tool fails with "No TTS provider
      #   available" (the nix venv contains no TTS engine).
      # - "stt-whisper": faster-whisper (local transcription, free, CPU) for
      #   incoming voice messages. Without it the gateway replies "voice message could not
      #   be transcribed automatically" and the use case "I speak into my
      #   earphones from Element" does not work.
      # - "anthropic": package of the native `anthropic` provider, the one for the lines of the
      #   model selector WITHOUT the [1m] suffix (claude-opus-5-5, claude-opus-5,
      #   claude-sonnet-5). Without it, a session opened on one of these lines
      #   dies with agent_init_failed ("The 'anthropic' package is required for the
      #   Anthropic provider"). The lines WITH [1m] go through the
      #   claude-subscription-directsdk provider (CLI `claude`) and do not need it.
      #   Auth of this native provider: an API key only. It used to borrow the
      #   subscription OAuth from ~/.claude/.credentials.json and call the API
      #   itself, which Anthropic does not allow for a third-party client: turned
      #   off by settings.auth.adopt_external_logins below. The group stays
      #   because dropping it would rebuild the sealed venv for nothing.
      extraDependencyGroups = ["matrix" "edge-tts" "stt-whisper" "anthropic"];

      # claude-code CLI on the service PATH: required by the official
      # claude-subscription-directsdk plugin (provider on Claude Pro/Max subscription,
      # OAuth login via `claude`, no API key)
      extraPackages = [
        claudeCode
        # node/npm: required by the GitHub MCP (npx -y @modelcontextprotocol/server-github)
        pkgs.nodejs_22
        # binutils: provides `ld` and `objdump` on the PATH, on which the fallback of
        # ctypes.util.find_library("opus") for libopus depends (Discord voice). See the
        # "Opus" block below.
        pkgs.binutils
        # ffmpeg: required by Discord voice on BOTH sides (conversion of TTS to
        # PCM 48 kHz for output, and decoding on the receiving side). Without it in the
        # service PATH, `hermes doctor` reports "install out of sync" and
        # voice playback fails.
        pkgs.ffmpeg
      ];
      # settings.model = {
      #   base_url = "https://api.anthropic.com/v1";
      #   default = "anthropic/claude-sonnet-4";
      # };
      settings = {
        # --- Claude subscription, the clean way ---
        # adopt_external_logins = false: Hermes no longer picks up the Claude Code
        # (or Codex CLI) login by itself, so the native `anthropic` provider can
        # not send the plan's token to the API. The DirectSDK plugin is not
        # affected: it runs `claude`, which reads its own login.
        auth.adopt_external_logins = false;
        plugins.entries.${claudeProvider}.settings = {
          # Never paid extra usage: once the plan window is used up, the request
          # is refused and fallback_providers serve the turn.
          extra_usage = "stop";
          # ~250 MB per process, and all of them share one Pro window.
          max_concurrent = 2;
        };

        # --- Persistent memory limits ---
        # Memory (MEMORY.md, injected on EVERY turn) is capped by default
        # at 2200 chars (~800 tokens) and the user profile (USER.md) at 1375.
        # Values read from the code (tools/memory_tool.py): the keys read
        # are memory_char_limit / user_char_limit in the `memory` section.
        # Procedural knowledge stays in the skills (loaded on demand);
        # these limits only serve facts valid across any session.
        memory = {
          memory_char_limit = 6000; # ~2200 tokens, vs 2200 chars by default
          user_char_limit = 3000; # ~1100 tokens, vs 1375 by default
        };

        # --- hermes-tools MCP: the transport lives in the file, not in the option ---
        # The `services.hermes-agent.mcpServers.<name>` option is a typed submodule
        # that does NOT expose a `transport` key (only command/args/env/url/
        # headers/timeout/tools). But tower's mcp-host daemon only speaks SSE
        # (its Hermes runtime has no mcp.client.streamable_http): without this key,
        # a `url` entry is attempted as streamable HTTP and fails with 404.
        # `settings` is copied as-is into config.yaml, where the key is valid;
        # the merge at activation keeps the file's existing keys, so
        # this one survives even without being in the typed option.
        #
        # `lazy` (same mechanism): the typed option has no `lazy` key either, but
        # the key is valid in config.yaml, so it rides along through `settings`.
        # Every name of `services.hermes.lazyMcpServers` gets `lazy: true`: the
        # tools are registered from cache/mcp_schema_cache.json at startup and
        # the spawn/connection happens on the FIRST tool call. See the option's
        # comment for the measurements.
        mcp_servers = lib.recursiveUpdate
          {
            "hermes-tools".transport = config.services.hermes.mcpHostTransport;
            # Capi's own MCP endpoint: `/mcp` on the shell (9130, the process
            # the domain serves through vite). Streamable HTTP, stateless, so
            # this endpoint is ours and needs no SSE shim. Tools: catalog and
            # tile toggle, APK descriptor, door probe and per-app browser
            # storage (the K3s tools left with the panel: cluster control is
            # the `kube` app now). Reachable over the mesh at
            # https://capi.intra.marcpartensky.com/mcp once vite has been
            # restarted with the `/mcp` proxy line.
            capi = {
              enabled = true;
              transport = "http";
              url = "http://127.0.0.1:9130/mcp";
              timeout = 120;
              lazy = true;
            };
            # Access board for Pangolin roles (repo /home/marc/git/pangolin-access).
            # Streamable HTTP on loopback: this endpoint is ours, so the SSE
            # workaround used for hermes-tools does not apply.
            pangolin-access = {
              enabled = true;
              transport = "http";
              url = "http://127.0.0.1:9178/mcp";
              timeout = 120;
              lazy = true;
            };
          }
          (lib.genAttrs config.services.hermes.lazyMcpServers (_: { lazy = true; }));

        # --- Fast sessions: cap the context replayed on each turn ---
        # Measurement of 25/11/2026: `threshold: 0.5` applies to the
        # declared `context_length` of the model, i.e. 0.5 x 1 048 576 = 524k
        # tokens. None of marc's chats reach it (110k to 205k observed), so
        # compression NEVER triggered and each turn re-paid for the whole
        # history (2.4 to 8.0 s per API call, 166 calls for a single
        # investigation turn).
        #   - `threshold_tokens` is a CAP on the computed threshold (the code
        #     takes the minimum of the two, with a hard floor at 64k). 150k keeps
        #     a comfortable margin above the observed sessions.
        #   - `proactive_prune_tokens` (0 = disabled upstream) prunes large
        #     tool results (> proactive_prune_min_result_chars = 8000
        #     chars) once the context is above the threshold: removes the
        #     "a 68 KB file read once, re-sent on every turn for
        #     ever" without an extra LLM call.
        compression = {
          threshold_tokens = 150000;
          proactive_prune_tokens = 60000;
        };

        # --- state.db maintenance ---
        # `sessions.auto_prune` is OFF upstream by default ("deleting history is
        # opt-in"), and tower's state.db reached 1.9 GB, which doctor flags.
        # Pruning only touches ENDED sessions inactive for `retention_days`
        # (open, pinned and mid-turn sessions are never deleted), runs about once
        # per `min_interval_hours` at CLI/gateway/cron startup, and
        # `vacuum_after_prune` reclaims the disk afterwards. The freed rows are
        # still searchable through session_search only while they exist, so the
        # 90-day window IS the retention policy: raise it to keep more history.
        sessions = {
          auto_prune = true;
          retention_days = 90;
        };

        # --- Kimi/Moonshot custom provider ---
        # --- Kimi/Moonshot + laptop llama.cpp: declared as `providers:` entries ---
        # v12 config shape (what `hermes doctor` asks for): `providers.<key> = { api = ... }`
        # is the map every surface (picker, Custom Endpoints page) edits; the retired
        # `custom_providers` LIST is only dual-read for back-compat, and doctor flags any
        # entry that has no `providers:` twin. Keys MUST stay equal to the former `name`
        # values: `auxiliary.vision.provider = "custom:kimi-k3-global"` resolves by name.
        providers = {
          # --- Kimi/Moonshot ---
          kimi-k3-global = {
            api = "https://api.moonshot.ai/v1";
            name = "kimi-k3-global";
            key_env = "KIMI_API_KEY"; # <- the env var that carries your key
            transport = "chat_completions";
            default_model = "kimi-k3";
            extra_body = {
              reasoning_effort = "max";
            };
            models = {
              kimi-k3 = {
                context_length = 1048576;
                supports_vision = true;
              };
            };
          };

          # --- llama.cpp + llama-swap of the laptop ---
          # The laptop (RTX 3060 6 GB) serves several GGUF on A SINGLE port
          # OpenAI-compatible, reached via the tailnet (100.64.0.4:8080). Local
          # server without a key: no key_env, Hermes substitutes "no-key-required".
          # qwen3.5-4b is the only comfortable model in Hermes (64k, 20-40
          # tok/s measured, correct tool calls); qwen3.5-2b is tiny
          # and fast; ornith-9b caps at 16k and ~5 tok/s (web interface
          # of llama-swap only). This entry must live HERE: an entry added hot
          # into config.yaml survives rebuilds but an entry the module declares
          # is re-imposed at activation.
          laptop-llama = {
            api = "http://100.64.0.4:8080/v1";
            name = "laptop-llama";
            transport = "chat_completions";
            default_model = "qwen3.5-4b";
            models = {
              "qwen3.5-4b".context_length = 65536;
              "qwen3.5-2b".context_length = 65536;
              "ornith-9b".context_length = 16384;
              # Gemma 4 26B A4B (MoE 25,2B / 3,8B actifs), Q4_0 13,43 Gio sur le
              # SSD du laptop, servi par llama-swap depuis le 29/11/2026.
              # 262144 = la fenetre NATIVE du modele ET la valeur du --ctx-size
              # de l'entree llama-swap (verifie sur le serveur :
              # default_generation_settings.n_ctx = 262144). Pour que le KV q4_0
              # de 256k (1,6 Gio) tienne dans les 6 Go de VRAM, l'entree est
              # passee en -ncmoe 28 (28 couches d'experts en RAM, 12,4 Gio).
              # Mesure du 29/11 a cette config, par l'API : 54,3 tok/s de prefill,
              # 3,33 tok/s de decode. Donc declarable et selectionnable, mais
              # inutilisable en boucle d'agent (un prefixe de 25k tokens coute
              # ~8 min de prefill).
              "gemma4-26b-a4b".context_length = 262144;
              # Nom court "gemma" (llama-swap route aussi gemma4 et gemma-4 via
              # son champ aliases). Sans cette declaration, Hermes sonde le
              # serveur, ne trouve rien, puis retombe sur la correspondance de
              # catalogue "gemma" = 8192 tokens, sous le minimum de 64000, et le
              # tour echoue (session.create model=gemma, 29/11 23:33).
              "gemma".context_length = 262144;
              # LFM2.5-8B-A1B (MoE 8,3B / 1B actifs, 4 experts sur 32), Q4_K_M
              # 4,80 Gio sur le SSD du laptop, servi par llama-swap depuis le
              # 01/12/2026 en -ngl 99 (tout en VRAM, 5 757 MiB). 65536 = le
              # --ctx-size REELLEMENT servi : le modele accepte 128k, mais le KV
              # ne tient plus dans les 6 Go de VRAM une fois le navigateur
              # ouvert. Mesure du 01/12/2026 par l'API : 29,0 tok/s de decode
              # sur 500 tokens (27,2 / 28,2 / 29,0 sur trois runs propres), 875
              # tok/s de prefill a 2,3k et 1 076 a 6,8k, tool calls OK. C'est
              # 6,6x le Gemma 4 26B A4B et le premier modele du laptop
              # reellement utilisable en boucle d'agent.
              "lfm2.5-8b-a1b".context_length = 65536;
              # LFM3-1.7B (Liquid AI, 02/12/2026): the first LFM3 text model, a
              # tri-hybrid edge model (13 gated short convolutions, 5
              # sliding-window attention at 256, 6 global attention, 24 layers
              # total) post-trained for agent harnesses. Q8_0 1,85 Go on the
              # laptop SSD, served by llama-swap with -ngl 99 (no offload).
              # 262144 = the model's NATIVE window AND the served --ctx-size: the
              # hybrid cache is cheap, only the 6 global layers grow with
              # context, so the whole thing sits at 4 429 MiB of the 6 Go of
              # VRAM. Measured 06/12/2026 through the llama-swap API: 59,8 tok/s
              # of decode on 500 tokens, 642 tok/s of prefill on a 5 527 token
              # prompt, tool calls OK (OpenAI tool_calls, arguments parsed).
              # Needs llama.cpp >= b11960 (arch lfm3): the store build 9190 does
              # not know the architecture, so the entry uses the b12755 binary.
              "lfm3-1.7b".context_length = 262144;
              # NO qwen3-8b-abl-32k here, and not by mistake: Qwen3-8B has
              # n_ctx_train = 40960, so it can NEVER reach the minimum
              # of 64 000 tokens required by Hermes (verified on 15/11:
              # "ValueError: Model qwen3-8b-abl-32k has a context window of
              # 32,768 tokens, which is below the minimum 64,000 required by
              # Hermes Agent"). Declaring it at 32k fails the turn;
              # declaring it at 64k would make Hermes lie about a window that the
              # server truncates. It stays in llama-swap.yaml for the
              # web interface of llama-swap, not for Hermes.
            };
          };

          # --- Qwen3.5 4B abliterated on the laptop ---
          # Same endpoint as laptop-llama (100.64.0.4:8080), NOT a second
          # server: the former user unit llama-abl.service (port 8083) held
          # 4.9 GB of the 6 GB of VRAM permanently. llama-swap could not
          # unload it, so any other model failed at load with
          # cudaMalloc OOM and Hermes received "upstream command exited
          # prematurely" (HTTP 500). The unit is removed, the model lives in
          # llama-swap.yaml (qwen3.5-4b-abl, 96k, KV q4_0, all in VRAM).
          # Measurements of 15/11 on this endpoint: 676 tok/s of prefill and 16 tok/s
          # of decode on a 36 844 token prompt, 4.6 GB of VRAM.
          # 96k and not 128k: at 131k the KV no longer fits with the compute
          # buffers and -fit offloads layers to the CPU (decode drops to
          # 3 tok/s). The largest entry observed on the Hermes side is 49k.
          laptop-abl = {
            api = "http://100.64.0.4:8080/v1";
            name = "laptop-abl";
            transport = "chat_completions";
            default_model = "qwen3.5-4b-abl";
            models = {
              "qwen3.5-4b-abl".context_length = 98304;
            };
          };

          # --- llama.cpp + llama-swap on Hugues's Windows PC (11/12/2026) ---
          # The PC (RTX 4070 Ti SUPER 16 GB, Ryzen 7 7800X3D, 31 GB RAM) runs
          # llama-swap as a hidden SYSTEM scheduled task (HermesSwap) bound to
          # ITS loopback 127.0.0.1:8080, config C:\hermes-llm\llama-swap.yaml,
          # binaries C:\hermes-llm\swap\llama-swap.exe + C:\hermes-llm\bin\
          # llama-server.exe (CUDA, build 13034). SIX GGUF behind ONE
          # OpenAI-compatible endpoint: llama-swap loads the requested model on
          # first call, unloads it after 10 min idle, and never keeps two loaded
          # (16 GB of VRAM cannot hold two). The weights never leave the PC.
          # tower reaches it through the ssh forward hugues-llm-tunnel below
          # (18090 here: 18080 already belongs to the phone MCP forward, a
          # collision found the hard way at the first switch).
          #
          # discover_models = true: Hermes reads /v1/models LIVE, so a model
          # added to the PC's llama-swap.yaml shows up in the picker without
          # touching this file (llama-swap reloads its config on change).
          # The `models` block stays only to pin the REAL --ctx-size of each
          # entry: a model declared without context_length falls back to the
          # catalog value and can end up under the 64k minimum.
          #
          # Measured 11/12/2026 through the tunnel, 120 tokens generated,
          # load time until first token in parentheses:
          #   gpt-oss-20b      120,0 tok/s (12 s)   65536 ctx
          #   gemma4-26b-a4b    75,1 tok/s (29 s)   32768 ctx, vision
          #   qwen3.6-35b-a3b   65,6 tok/s (23 s)   65536 ctx, vision
          #   qwen3.6-27b       29,5 tok/s (14 s)   32768 ctx, 15 536 MiB VRAM
          #   qwen4-35b-a3b     23,5 tok/s (~60 s)  65536 ctx, vision, 2 shards
          #   qwen3.8-27b       17,5 tok/s (23 s)   32768 ctx, vision
          hugues = {
            api = "http://127.0.0.1:18090/v1";
            name = "hugues";
            transport = "chat_completions";
            discover_models = true;
            default_model = "qwen3.6-35b-a3b";
            # Entry-level fallback: llama-swap publishes `context_length` in its
            # /v1/models but Hermes' discovery only reads the ids, so a model
            # absent from the map below would otherwise be resolved from the
            # catalogue and land under the 64000-token minimum (a turn then dies
            # with "conversation has grown too long"; reproduced on 11/12/2026
            # with a throwaway 8k alias). This key backs EVERY model the entry
            # serves, per-model values below still win, so a GGUF added to
            # C:\hermes-llm\llama-swap.yaml is selectable without touching the
            # repo. Update the map only when a model's real ctx is NOT 65536.
            context_length = 65536;
            models = {
              "qwen4-35b-a3b".context_length = 65536;
              "qwen3.6-35b-a3b".context_length = 65536;
              "qwen3.6-27b".context_length = 32768;
              "qwen3.8-27b".context_length = 32768;
              "gemma4-26b-a4b".context_length = 32768;
              "gpt-oss-20b".context_length = 65536;
            };
          };

          # --- free-pool: the rotating free pool of tower (:8098) ---
          # freepool/pool_server.py (user process, /var/lib/hermes/freepool)
          # exposes ONE OpenAI-compatible model, `free-pool`, which rotates over
          # every free upstream reachable without a paid account: the Gemini
          # free tier keys, OpenRouter `:free` (the Nemotrons included) and the
          # laptop's llama-swap. Verified 12/12/2026: it returns real
          # `tool_calls` (nemotron-3-ultra-550b:free routed), so it can drive an
          # agent loop. The server strips the requested model id and rotates
          # anyway: per-model pinning is impossible here, this entry is the
          # generalist free brain, not a per-model picker.
          # POOL_TOKEN = the token in /var/lib/hermes/freepool/pool.token
          # (format `POOL_TOKEN=v...`), which the server compares against the
          # Bearer header it receives.
          pool = {
            api = "http://100.64.0.3:8098/v1";
            name = "pool";
            key_env = "POOL_TOKEN";
            transport = "chat_completions";
            default_model = "free-pool";
            # discover_models: the pool publishes every candidate id on
            # /v1/models (free-pool, the bare OpenRouter `:free` ids, the bare
            # Gemini ids, the laptop's llama-swap ids), so a model added to
            # freepool.py shows up in the picker without touching this file.
            discover_models = true;
            # Entry-level fallback for the same reason as `hugues`: discovery
            # only reads ids, and a model resolved from the catalogue can land
            # under the 64000-token minimum. 262144 = the floor among the
            # pooled models (gemini 1M, nemotron/  gemma-4 262144).
            context_length = 262144;
            models = {
              # Lowest context among the pooled free models (gemini 1M,
              # nemotron-ultra 262k, gemma-4 262k): declare the floor so a turn
              # is refused before the pool picks a model that cannot hold it.
              "free-pool".context_length = 262144;
            };
          };

          # --- mail-local: ordered LOCAL fallback chain for the mail triage job ---
          # A pinned cron job never borrows fallback_providers (the scoped
          # chain returns None for a pinned route), so "Inbox spam triage"
          # gets its fallback list from this proxy instead:
          # /var/lib/hermes/maillocal/proxy.py walks chain.json in order
          # (laptop lfm3-1.7b first, then Hugues's PC models, then the other
          # laptop models) and only fails the run when every local endpoint
          # is down. No cloud endpoint exists in the chain, by design.
          # One virtual model: mail-triage. 262144 = lfm3's served window,
          # the largest the chain can actually hold.
          maillocal = {
            api = "http://127.0.0.1:18443/v1";
            name = "maillocal";
            transport = "chat_completions";
            default_model = "mail-triage";
            context_length = 262144;
            models = {
              "mail-triage".context_length = 262144;
            };
          };

          # (DeepSeek direct: NO custom provider here, the INTEGRATED
          # `deepseek` provider covers the case. It carries the upstream ProviderProfile which
          # emits `extra_body.thinking` explicitly and maps the effort to
          # `reasoning_effort`: without it the V4 API leaves thinking ON by default
          # and requires sending `reasoning_content` back on the next turn (HTTP 400
          # after the first tool call). A custom provider does not receive this
          # profile, it only served to declare the 1 M / vision metadata.)
        }
        # --- NanoGPT: custom provider (not built into Hermes) ---
        # Gated by enableNanogptToken: with the flag off there is no provider
        # AND no secret, so a host without the key never shows a 401 line in
        # the picker. Base URL hosts the OpenAI-compatible API; the model ids
        # below are the ones marc compared on 06/12/2026 (live /v1/models).
        #   deepseek/deepseek-v4.1-flash  0.0387 / 0.40 $/M, cache 0.0089
        #   openai/gpt-6.1-terra          1 / 5 $/M (list price)
        #   meta/muse-ember               0.1 / 0.5 $/M (list price)
        # Billing: 0 % on auto-routed models, +5 % if the request pins an
        # upstream provider, so leave provider pinning off while comparing.
        // lib.optionalAttrs config.services.hermes.enableNanogptToken {
          nanogpt = {
            api = "https://api.nano-gpt.com/api/v1";
            name = "nanogpt";
            key_env = "NANOGPT_API_KEY";
            transport = "chat_completions";
            default_model = "deepseek/deepseek-v4.1-flash";
            models = {
              "deepseek/deepseek-v4.1-flash" = {
                context_length = 1048576;
                supports_vision = true;
              };
              # ":thinking" is the reasoning variant of the same weights.
              "deepseek/deepseek-v4.1-flash:thinking" = {
                context_length = 1048576;
                supports_vision = true;
              };
              "openai/gpt-6.1-terra" = {
                context_length = 1050000;
                supports_vision = true;
              };
              "meta/muse-ember" = {
                context_length = 1048576;
                supports_vision = true;
              };
            };
          };
        };

        # --- Default model: Muse Ember 1.1 at max effort, via OpenRouter ---
        # marc 16/12/2026: `meta/muse-ember-1.1` is the default on every
        # session, at `max` effort (reasoning_overrides below). The route is
        # OpenRouter on purpose: it is the only one that carries
        # `reasoning_effort: "max"` VERBATIM. The INTEGRATED `meta-ai` profile
        # clamps the effort onto META_AI_EFFORTS =
        # minimal/low/medium/high/xhigh (plugins/model-providers/meta-ai), so
        # `max` silently degrades to `xhigh` there. Same list price as Meta
        # direct ($0.07/$0.35 per M) and the profile's privacy policy
        # (plugin `openrouter-zdr`: provider.zdr + data_collection deny) still
        # applies per request.
        # Verified live 16/12/2026 in codex_responses: a real tool round trip
        # works (read_file -> "tower") and the follow-up call reads the prompt
        # cache (21 876 cached tokens over a 2-call turn).
        # base_url declared EXPLICITLY (a stale base_url with a foreign model
        # name hits the fallback chain invisibly), and api_mode too:
        # `codex_responses` (/v1/responses) is what activates Muse's prompt
        # caching -- the same two calls in chat_completions report 0 cached
        # tokens.
        # The values live in museModel (let block), next to their Claude twin.
        model =
          if config.services.hermes.claudeByDefault
          then claudeModel
          else museModel;

        # --- Fallback chain: Meta direct, then DeepSeek direct, then Nemotron ---
        # The primary is an aggregator route, so the chain must NOT depend on
        # OpenRouter: entry 1 is the same model on the Meta API
        # (`muse-ember-1.1`, Standard mode = no training; effort clamps to
        # xhigh there), entry 2 is DeepSeek Flash on the DIRECT account
        # (independent lab, its own quota), entry 3 keeps the big Nemotron
        # route. The former OpenRouter DeepSeek entry was dropped: under an
        # OpenRouter primary it was the same dependency twice.
        # claudeByDefault: Muse on OpenRouter (the usual primary) comes first.
        fallback_providers = lib.optional config.services.hermes.claudeByDefault {
          provider = museModel.provider;
          model = museModel.default;
          inherit (museModel) base_url api_mode context_length supports_vision;
        } ++ [
          {
            provider = "meta-ai";
            model = "muse-ember-1.1";
            base_url = "https://api.meta.ai/v1";
            context_length = 1048576;
            supports_vision = true;
          }
          {
            provider = "deepseek";
            model = "deepseek-flash";
            base_url = "https://api.deepseek.com/v1";
            context_length = 1048576;
            supports_vision = true;
          }
          {
            provider = "openrouter";
            model = "nvidia/nemotron-3-ultra-550b-a55b";
            context_length = 262144;
          }
        ];

        # --- Privacy: never route to a provider that stores prompts for training ---
        # `data_collection = "deny"` drops OpenRouter's retention/training tier
        # (verified against the live API: with this filter the `:free` Nemotron
        # endpoint answers 404 "No endpoints found matching your data policy",
        # while the primary and the paid Nemotron stay routable). `ignore` drops
        # providers whose headquarters or datacenters published on
        # /api/v1/providers are in the PRC, so prompt content does not land on
        # Chinese infrastructure. Hermes forwards both fields on every
        # OpenRouter request (provider_routing: sort/only/ignore/order/
        # require_parameters/data_collection). It does NOT forward `zdr`, so
        # Zero Data Retention stays a dashboard setting:
        # https://openrouter.ai/settings/privacy
        provider_routing = {
          data_collection = "deny";
          ignore = [
            "deepseek" # CN
            "tencent" # CN
            "baidu" # CN
            "nex-agi" # CN
            "xiaomi" # CN
            "streamlake" # CN
            "stepfun" # CN
            "alibaba" # SG, datacenters SG + CN
            "siliconflow" # SG
          ];
          # --- Per-model pin for the OpenRouter route (first fallback) ---
          # 98.18% of input tokens over the last 30 days were cache reads
          # (6.674e9 hit vs 1.239e8 miss), so the cache-read price dominates and
          # a `sort = "price"` pick is a trap: Wafer's $0.051/M input looks
          # cheapest, but its $0.018/M cache read is 6x DeepSeek's and 5x
          # DeepInfra's. Repricing the same 30-day mix (2026-11-24 prices, all
          # `training = false` + ZDR tier endpoints):
          #   DeepInfra $51.17 | River $52.12 | CoreWeave $55.55 | Relace $57.01
          #   Cohere $73.38 | Crusoe $88.23 | InferenceNet $92.70
          #   DeepSeek direct off-peak $65.15 | peak $130.30 | recorded spend $71.23
          #   Wafer $151.55 | Cloudflare $252.45
          models = {
            "deepseek/deepseek-v4.1-flash" = {
              only = [
                "deepinfra" # US, fp8 flex
                "river" # US HQ, EU datacenters (FI/IS)
                "coreweave" # US, fp8
                "relace" # fp4
                "cohere" # US, fp8
                "crusoe" # US, fp8
                "inference-net" # US, fp8
              ];
              order = [
                "deepinfra"
                "river"
                "coreweave"
                "relace"
                "cohere"
                "crusoe"
                "inference-net"
              ];
            };
          };
        };

        # --- OpenRouter curation: self-hosted list carrying extra models ---
        # The model picker resolves the OpenRouter row from a CURATED manifest
        # (hermes_cli/model_catalog.py), not from the provider's live /v1/models
        # listing: `fetch_openrouter_models()` keeps only ids present in the
        # manifest AND in the live catalog with tool-calling support. A model
        # absent from the upstream manifest is therefore unselectable in every
        # picker (desktop, webapp, mobile, TUI) even though OpenRouter serves it
        # -- that is why "Gemma 4 26B A4B IT" never showed up.
        # `model_catalog.providers.openrouter.url` is the documented override for
        # a self-hosted curation list; the overriding block must be COMPLETE (it
        # replaces the upstream one, it is not merged). The file below is
        # regenerated from the upstream master manifest by
        # services/hermes/scripts/refresh-openrouter-catalog.py (systemd timer
        # hermes-openrouter-catalog, daily), so the list keeps following upstream
        # while carrying the extra ids listed in that script's EXTRA_MODELS.
        # The manifest fetcher reads `file://` URLs like any other (urllib).
        # Model kept: google/gemma-4-26b-a4b-it -- Google Gemma 4 26B A4B (MoE,
        # 262144 ctx, tools + image/video input). Verified against the live API
        # with this profile's policy (`provider.zdr: true` +
        # `data_collection: deny`): answers, routed to a ZDR endpoint. The
        # `:free` variant is NOT listed on purpose: free endpoints reject
        # `data_collection: deny` (404 "No endpoints found matching your data
        # policy").
        # Model kept: meta/muse-ember-1.1 -- Muse Ember 1.1 (1048576 ctx,
        # tools + reasoning). Verified live on 16/12/2026 with this profile's
        # policy (`provider.zdr: true` + `data_collection: deny` +
        # `reasoning_effort: max`): HTTP 200, routed to a ZDR endpoint. The
        # `:free` variant this entry used to name had disappeared from the live
        # catalog, so the id was dropped by the intersection and the model was
        # invisible in every picker (mobile included) while it looked listed.
        model_catalog.providers.openrouter.url =
          "file:///var/lib/hermes/.hermes/model-catalog-openrouter.json";

        agent = {
          # marc 06/12/2026: high by default; the per-model map below still
          # raises the biggest models (Opus / V4-Pro / Nemotron = max).
          reasoning_effort = "high";
          # marc's policy of 25/09/2026: the level follows the model.
          # DeepSeek Flash -> high; Opus 5 -> max; Sonnet 5 -> high.
          # Two keys per family: full form (deepseek/... , default model)
          # and bare form ([1m] of the rooms, fallback route); the resolution is
          # tolerant of naming variants.
          reasoning_overrides = {
            # marc 01/12/2026: muse-ember-1.0 au max. Sur meta-ai le cran
            # le plus haut est "xhigh" (META_AI_EFFORTS =
            # minimal/low/medium/high/xhigh) : "max" est clampé à xhigh côté
            # provider, on pose donc xhigh explicitement.
            "muse-ember-1.0" = "xhigh";
            # marc 16/12/2026: Muse Ember 1.1 (OpenRouter route, id
            # `meta/muse-ember-1.1`), same top-effort policy as 1.0. The
            # OpenRouter transport carries the widest OpenAI-compatible
            # vocabulary (`max` included, see agent/reasoning_effort.py
            # OPENAI_COMPAT_WIRE_EFFORTS), so the level goes out verbatim;
            # verified live on this route with the profile's ZDR policy:
            # `reasoning_effort: "max"` -> HTTP 200 with reasoning tokens.
            "meta/muse-ember-1.1" = "max";
            "muse-ember-1.1" = "max";
            # NanoGPT routes (provider `nanogpt`, 07/12/2026): same models,
            # same policy. The ids carry the vendor prefix, hence the extra
            # keys.
            "meta/muse-ember" = "xhigh";
            "openai/gpt-6.1-terra" = "medium";
            "deepseek/deepseek-v4.1-flash" = "high";
            "deepseek/deepseek-v4.1-flash:thinking" = "high";
            "deepseek-v4.1-flash" = "high";
            # Same levels for the names served by the direct DeepSeek API
            # (INTEGRATED `deepseek` provider). V4-Pro is the big model:
            # max, like Opus 5.
            "deepseek-flash" = "high";
            "deepseek-v4-pro" = "max";
            "nvidia/nemotron-3-ultra-550b-a55b" = "max";
            "nemotron-3-ultra" = "max";
            "claude-opus-5-6[1m]" = "max";
            "claude-opus-5-6" = "max";
            "claude-sonnet-5-6[1m]" = "high";
            "claude-sonnet-5-6" = "high";
            "claude-opus-5-5[1m]" = "max";
            "claude-opus-5-5" = "max";
            "claude-opus-5[1m]" = "max";
            "claude-opus-5" = "max";
            "claude-sonnet-5[1m]" = "high";
            "claude-sonnet-5" = "high";
          };
        };

        # --- Estimated cost in the CLI/TUI status bar ---
        # interface = "tui": the classic REPL writes NO terminal title
        # (no terminal_title module in the installed version), whereas the TUI
        # publishes its title in OSC 0/1/2: "<state> <session> - <model> - <cwd>".
        # It is this title that herdr reads for the state (blocked/working/done) AND to
        # display the model of each pane in its sidebar (modules/nixos/herdr).
        # Without this setting, the hermes panes do not expose their model to herdr.
        display = {
          show_cost = true;
          interface = "tui";
          # "Claude Code" theme (neutral grays + lavender accent), requested by
          # marc on 21/11/2026 to remove the lavender interface from the desktop.
          # The palette YAML lives in this repo and is copied at activation
          # (see tmpfiles/activation script): it also carries the customCSS of the
          # desktop surfaces (composer/bubbles/rounded cards).
          skin = "claude-code";
        };

        # Web DASHBOARD theme (dash.marcpartensky.com): same palette as the
        # skin above. The dashboard does NOT use display.skin (that is the CLI/TUI
        # and the desktop): it reads `dashboard.theme`, which must name a user
        # theme discovered in $HERMES_HOME/dashboard-themes/*.yaml.
        # This YAML is set declaratively by tmpfiles (see below), hence the
        # identical name on both sides: rename it in both places.
        dashboard = {
          theme = "catppuccin-mocha-lavender";

          # --- Zitadel SSO: a SECOND door, backed by a role -----------
          # The `basic` password stays in place for marc (no change
          # for him); this provider adds a "Self-Hosted OIDC" button to the
          # login page, for people who do not have the shared
          # password. The entry right is a ZITADEL ROLE, not a list
          # of emails: the "Hermes Webapp" app (client_id below, type
          # User Agent = public PKCE without secret, EXACT redirect
          # https://hermes.marcpartensky.com/auth/callback) lives in the Zitadel
          # project "Hermes" (400179685910118700) which carries
          # project_role_check=true: Zitadel refuses to authenticate an account
          # that has NO role on this project, so only a holder of the
          # `hermes` role gets an id_token. Removing the role is enough to cut
          # access, without a rebuild.
          # `idTokenUserinfoAssertion` is ENABLED on the app on the Zitadel side: this
          # provider reads ONLY the id_token (never /userinfo), without it email and
          # name are absent and the session is anonymous.
          # Read at gateway STARTUP: a switch sets the config, the
          # SSO button appears at the next start of hermes-agent.
          oauth.self_hosted = {
            issuer = "https://auth.marcpartensky.com";
            client_id = "400179699633946924";
            # Zitadel scopes, all measured on the instance (18/11/2026):
            #   openid profile email                        -> basic identity
            #   urn:zitadel:iam:org:id:<org>                -> scopes the login to the default org
            #                                                  and sets
            #                                                  `urn:zitadel:iam:org:id`
            #   urn:zitadel:iam:org:roles:id:<org>          -> returns only the
            #                                                  roles of that org
            #   urn:zitadel:iam:user:resourceowner          -> id/name/domain of
            #                                                  the account's org in
            #                                                  the token
            # The roles themselves come from `idTokenRoleAssertion` (set on
            # the app): claim `urn:zitadel:iam:org:project:roles`.
            scopes = "openid profile email offline_access urn:zitadel:iam:org:id:314403750724829190 urn:zitadel:iam:org:roles:id:314403750724829190 urn:zitadel:iam:user:resourceowner";
          };
        };

        # --- Command approvals: no human validation anymore ---
        # marc's policy of 13/10/2026: the shell no longer asks anything before
        # executing a command. "off" is the third bypass of the gate
        # (tools/approval.py, is_approval_bypass_active_for_session: yolo OR
        # session /yolo OR mode == off) and it is tested BEFORE the
        # cron / single_query / unattended branches, so it also cuts the default
        # refusals in headless context (cron_mode etc. become moot).
        # The web tools (web_search / web_extract) already went through no
        # prompt: this key only concerns dangerous shell
        # commands (rm -r, chmod 777, bash -c, curl | sh, systemctl...).
        # Still active despite "off": the hardline blocklist code-shipped
        # (tools/approval.py::UNRECOVERABLE_BLOCKLIST) and the
        # approvals.deny rules (empty here) - no override possible.
        approvals = {
          mode = "off";
        };

        # --- "shared metrics" telemetry: explicit "No thanks" answer ---
        # Marc does not share stats (23/10/2026). The offer (Desktop banner,
        # dashboard banner) is considered answered as soon as ONE of the two keys
        # is written EXPLICITLY in config.yaml - the default (all
        # disabled) is NOT an answer, so the question comes back at each
        # session as long as these keys are absent.
        #   enabled=false + send=false  -> "No thanks" answer
        #   offer_version=2             -> avoids the single "re-ask" planned
        #     for "off" answers prior to the type-ahead fix
        #     (consent_state: an off answer without offer_version=2 is
        #     re-asked once). With these three keys, decided=true everywhere.
        # No data is collected or sent with these values; to
        # change your mind: edit this block + rebuild (nix-managed install).
        telemetry = {
          shared_metrics = {
            enabled = false;
            send = false;
            offer_version = 2;
          };
        };

        # --- herdr plugin: integrates hermes into herdr, declaratively ---
        # `extraPlugins` symlinks the package into /var/lib/hermes/.hermes/plugins/
        # (under the name nix-managed-<name>); the plugin code is vendored in
        # services/hermes/plugins/herdr-agent-state (a copy of what
        # `herdr integration install hermes` produces), so no more imperative install.
        # This plugin reports the SESSION ID to herdr (herdr pane
        # report-agent-session), which lets herdr relaunch the pane in its
        # conversation (`hermes --resume <id>`, option [session]
        # resume_agents_on_restore).
        # LIMIT: the plugin exits immediately if HERDR_ENV != 1 or without
        # HERDR_PANE_ID, and it talks to MARC's herdr socket
        # (~/.config/herdr/herdr.sock): it can therefore only work if hermes
        # runs in the pane with the herdr env and under the same user as the
        # herdr server. The usual launch (`sudo su -l hermes hermes chat`)
        # clears this env -> plugin inert but with no side effect.
        # `matrix-loop-emoji`: 🔄 emoji at the end of each Matrix message, and a
        # 🔄 reaction from an authorized user on a bot message renews
        # the session (path of /new, without confirmation). Code vendored in
        # services/hermes/plugins/matrix-loop-emoji and placed by hermesHomeFiles.
        # `turn-scoped-desktop-lease` : a Desktop chat's active-session lease is
        # released at turn end instead of being held for the whole life of the
        # tab, so a second Hermes window can take the chat over instead of
        # "This chat is open in another Hermes window/terminal" until the first
        # window idles out. Code vendored in
        # services/hermes/plugins/turn-scoped-desktop-lease.
        plugins = {
          enabled = [ "herdr-agent-state" "matrix-loop-emoji" "turn-scoped-desktop-lease" ];
        };

        # --- TTS: Edge TTS (free, without API key) ---
        # French voice by default (Hermes replies in French). The SDK is provided
        # by extraDependencyGroups = "edge-tts" above; without this group the
        # tts tool fails. Other fr voices: fr-FR-HenriNeural (male),
        # fr-FR-VivienneMultilingualNeural, fr-FR-RemyMultilingualNeural,
        # fr-CA-SylvieNeural. Full list: `edge-tts --list-voices`.
        # Automatic reading of replies: voice.auto_tts (default false;
        # on demand via /voice tts in the CLI).
        tts = {
          provider = "edge";
          edge = {
            voice = "fr-FR-DeniseNeural";
          };
        };

        # --- STT: local faster-whisper (free, CPU, without API key) ---
        # Automatically transcribes incoming voice messages (Matrix/Element, etc.):
        # the gateway transcribes any voice message when stt.enabled is true.
        # The engine comes from the "stt-whisper" group above.
        # language = "" is IMPORTANT: the default value is "en", which forces
        # Whisper to decode French as English. Empty = automatic
        # detection (measured: fr detected at p=0.99 on a short voice message).
        # "base" model (140 MB, ~5 s for 3 s of audio, CPU); "small" or "medium"
        # if the accuracy is not enough with an earphone mic in a noisy
        # environment. provider not declared = auto scale (local first).
        stt = {
          enabled = true;
          language = "";
          local = {
            model = "base";
          };
        };

        auxiliary = {
          # vision: kimi-k3-global was the pinned model, but the Moonshot org
          # (org-26d68a4a1418407cb9b925f370eec2d3) got suspended for insufficient
          # balance on 2026-12-08. Vision now rides deepseek-flash (a real VLM),
          # which does not tap the Claude Pro quota. Revert to kimi once the
          # Moonshot account is recharged.
          vision = {
            provider = "deepseek";
            model = "deepseek-flash";
          };

          # title_generation: pin on the cloud model, NEVER the local model.
          # Without a pin, the aux follows the session model. A session opened on
          # the laptop (--parallel 1, 2 to 16 tok/s) therefore saw its title
          # generation queue behind the main turn and time out at 30 s
          # ("Auxiliary title_generation: request to http://100.64.0.4:8080/v1/
          # timed out after 30.0s"), then fail for lack of fallback.
          # 25/11/2026: pin put back on the direct route, like the default. A
          # session title is generated FROM the conversation, so it
          # must land on the same account as the default, not on the aggregator.
          # 06/12/2026: follows the new deepseek-flash default (direct account).
          title_generation = {
            provider = "deepseek";
            model = "deepseek-flash";
          };
        };

        # --- Per-Matrix-room model: channel_overrides policy ---
        # Most rooms stay on the default (muse-ember-1.1 via OpenRouter since
        # 16/12/2026; see the `model` block above).
        # The rooms below run on the Claude subscription (DirectSDK):
        # Opus 5 (O5), or Sonnet 5 at high effort for Zoe (S5 high, 1M).
        # Read by the gateway at startup (a restart is required after the switch).
        platforms = {
          matrix = {
            channel_overrides = {
              "!zQZcqfoWStODYAuIUE:matrix.marcpartensky.com" = {
                provider = "claude-subscription-directsdk-experimental";
                model = "claude-opus-5[1m]";
              };
              # Nino: Opus 5.5 (native route `claude-opus-5-5`, dashes; the form
              # `claude-opus-5.5` is rejected by the CLI). [1m] variant = 1M of
              # context; max effort via reasoning_overrides.
              # Nino: DeepSeek v4.1 Flash (OpenRouter), 1st fallback by default.
              "!zOyDctBWcuFCJKJINI:matrix.marcpartensky.com" = {
                provider = "openrouter";
                model = "deepseek/deepseek-v4.1-flash";
              };
              # Zoe: DeepSeek v4.1 Flash (OpenRouter), 1st fallback by default.
              "!sylSYxsYVJRknngRnF:matrix.marcpartensky.com" = {
                provider = "openrouter";
                model = "deepseek/deepseek-v4.1-flash";
              };
              "!JgWSzbTBCRPEOQTAZi:matrix.marcpartensky.com" = {
                provider = "claude-subscription-directsdk-experimental";
                model = "claude-sonnet-5[1m]";
              };
              "!ANuTSqPZhKzHOpvXhB:matrix.marcpartensky.com" = {
                provider = "claude-subscription-directsdk-experimental";
                model = "claude-sonnet-5[1m]";
              };
              "!myvmCEICVnXNIOxHSQ:matrix.marcpartensky.com" = {
                provider = "claude-subscription-directsdk-experimental";
                model = "claude-sonnet-5[1m]";
              };
              "!ABhBVVGeBoBEvuiFSY:matrix.marcpartensky.com" = {
                provider = "claude-subscription-directsdk-experimental";
                model = "claude-sonnet-5[1m]";
              };
            };
          };
        };
      };

      # --- herdr plugin: integrates hermes into herdr, declaratively ---
      # SERVICE option (not in settings: an extraPlugins put in settings
      # just ends up as an inert key of config.yaml, and no symlink is created).
      # `extraPlugins` symlinks the package into /var/lib/hermes/.hermes/plugins/
      # under the name nix-managed-<name>; the plugin code is vendored in
      # services/hermes/plugins/herdr-agent-state (a copy of what
      # `herdr integration install hermes` produces), so no more imperative install.
      # This plugin reports the SESSION ID to herdr (herdr pane
      # report-agent-session), which lets herdr relaunch the pane in its
      # conversation (`hermes --resume <id>`, option [session]
      # resume_agents_on_restore).
      # LIMIT: the plugin exits immediately if HERDR_ENV != 1 or without
      # HERDR_PANE_ID, and it talks to MARC's herdr socket
      # (~/.config/herdr/herdr.sock, 0600, directory 0700): it can therefore
      # only work if hermes runs in the pane with the herdr env AND under
      # the marc user. The usual launch (`sudo su -l hermes hermes
      # chat`) clears this env -> plugin inert but with no side effect.
      extraPlugins = [
        (pkgs.runCommandLocal "herdr-agent-state" {} ''
          mkdir -p $out
          cp ${./plugins/herdr-agent-state/plugin.yaml} $out/plugin.yaml
          cp ${./plugins/herdr-agent-state/__init__.py} $out/__init__.py
        '')

        # --- Automatic join of the Discord voice channel ---
        # Hermes only joins voice on `/voice join`; this plugin adds a
        # native discord.py handler on the Discord adapter (ctx.
        # register_platform_handler): an authorized member joins a voice channel
        # -> the bot connects to it, and leaves when nobody is there anymore. It
        # wires `adapter.join_voice_channel(text_channel_id=...)`, essential
        # because without a linked text channel the transcription is discarded.
        (pkgs.runCommandLocal "discord-auto-join" {} ''
          mkdir -p $out
          cp ${./plugins/discord-auto-join/plugin.yaml} $out/plugin.yaml
          cp ${./plugins/discord-auto-join/__init__.py} $out/__init__.py
        '')
      ];

      # --- Gateway hook: Matrix -> Gotify bridge ---
      # Vendored here, installed into $HERMES_HOME/hooks/gotify-notify (extension
      # point "trusted by placement": the gateway loads at startup any
      # directory containing HOOK.yaml + handler.py, so a switch is enough to
      # enable it). The handler reads the Gotify application token provisioned by
      # services/gotify-matrix and pushes the replies published in the bridge
      # room. Details and filters: services/hermes/hooks/gotify-notify/handler.py.
      hermesHomeFiles = {
        "hooks/gotify-notify/HOOK.yaml" = ./hooks/gotify-notify/HOOK.yaml;
        "hooks/gotify-notify/handler.py" = ./hooks/gotify-notify/handler.py;

        # Shares the gateway's Matrix E2EE session with every `hermes send`.
        "hooks/matrix-live-send/HOOK.yaml" = ./hooks/matrix-live-send/HOOK.yaml;
        "hooks/matrix-live-send/handler.py" = ./hooks/matrix-live-send/handler.py;

        # matrix-loop-emoji plugin: placed directly in $HERMES_HOME/plugins/
        # under its original name (no nix-managed- prefix), so that it is
        # loaded as a "user" plugin and not duplicated via extraPlugins.
        "plugins/matrix-loop-emoji/plugin.yaml" = ./plugins/matrix-loop-emoji/plugin.yaml;
        "plugins/matrix-loop-emoji/__init__.py" = ./plugins/matrix-loop-emoji/__init__.py;

        # Plugin turn-scoped-desktop-lease : same drop-in, see the `plugins`
        # block above for what it changes.
        "plugins/turn-scoped-desktop-lease/plugin.yaml" = ./plugins/turn-scoped-desktop-lease/plugin.yaml;
        "plugins/turn-scoped-desktop-lease/__init__.py" = ./plugins/turn-scoped-desktop-lease/__init__.py;

        # OpenRouter Zero Data Retention. Hermes forwards only
        # sort/only/ignore/order/require_parameters/data_collection from
        # `provider_routing` (agent/chat_completion_helpers.py), so OpenRouter's
        # per-request `provider.zdr` cannot be set from config even though the
        # API accepts it. This model-provider plugin SHADOWS the bundled
        # `openrouter` profile (a $HERMES_HOME plugin wins on a name collision,
        # providers/__init__.py::register_provider) and adds `zdr: true` to the
        # provider preferences of every OpenRouter request, so OpenRouter only
        # routes to endpoints with a Zero Data Retention policy. It lives under
        # plugins/model-providers/ (NOT plugins/) because that is the directory
        # the provider registry scans, and it needs no `plugins.enabled` entry:
        # every directory there is imported at discovery.
        "plugins/model-providers/openrouter-zdr/plugin.yaml" = ./plugins/openrouter-zdr/plugin.yaml;
        "plugins/model-providers/openrouter-zdr/__init__.py" = ./plugins/openrouter-zdr/__init__.py;

        # Regenerator of the self-hosted OpenRouter curation list referenced by
        # `model_catalog.providers.openrouter.url` in `settings` above. Copied
        # into $HERMES_HOME/scripts/ so the systemd timer below runs exactly the
        # file versioned here (no +x needed: it is started through python3).
        "scripts/refresh-openrouter-catalog.py" = ./scripts/refresh-openrouter-catalog.py;
        # Matrix E2EE watchdog: detects megolm sessions of the Hermes room
        # missing from the server key backup (dead olm ratchet toward one
        # of @marc's devices, silent "successfully shared" in mautrix) and
        # repairs by renegotiating the olm sessions. Timer below, 15 min.
        "scripts/matrix-e2ee-watchdog.py" = ./scripts/matrix-e2ee-watchdog.py;
      };
    };

    # --- GitHub MCP: official server (@modelcontextprotocol/server-github) ---
    # Note: the package is deprecated (2025.4.8) but still functional.
    # Replace the placeholder with the real GitHub token (fine-grained PAT).
    services.hermes-agent.mcpServers.github = {
      command = "npx";
      args = [ "-y" "@modelcontextprotocol/server-github" ];
      env = {
        GITHUB_PERSONAL_ACCESS_TOKEN = "ghp_PLACEHOLDER_REPLACE_WITH_REAL_TOKEN";
      };
      timeout = 60;
    };

    # --- Gitea MCP: official server (gitea.com/gitea/gitea-mcp) ---
    # Requires a Gitea PAT (Settings -> Applications -> Generate Token)
    # scopes: repo, admin:org, admin:user, notification, user, write:package, read:package
    services.hermes-agent.mcpServers.gitea = lib.mkIf config.services.hermes.enableGiteaMcp {
      command = "gitea-mcp";
      args = [ "-t" "stdio" ];
      env = {
        GITEA_HOST = "https://git.marcpartensky.com";
        GITEA_ACCESS_TOKEN_FILE = config.sops.secrets."gitea-mcp/pat".path;
      };
      timeout = 60;
    };

    # --- Hinge MCP: driving the app on marc's phone -----------------
    # The phone runs android-remote-control-mcp on its 127.0.0.1:8080.
    # It is reached through the phone's sshd (maintained by phone-up/watchdog on the phone side).
    # The forward is a service here, never a session `ssh -N -L`: it survives
    # disconnections and restarts on its own. On the client side, hinge_mcp.py speaks stdio.
    systemd.services.phone-mcp-tunnel = {
      description = "Loopback forward to the phone MCP (ssh -L 18080)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # The peer is a phone that sleeps: a failed attempt is the NORMAL state
      # and the tunnel must retry until it answers. Without this, the global
      # DefaultStartLimitIntervalSec=15min (profiles/tower) would give up after
      # 5 attempts and leave the tunnel dead until someone starts it.
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 10;
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none "
          + "-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-L 127.0.0.1:18080:127.0.0.1:8080 phone";
      };
    };

    services.hermes-agent.mcpServers.hinge = {
      command = "${pkgs.python3}/bin/python3";
      args = [ "/home/marc/git/hinge-re/hinge_mcp.py" ];
      timeout = 300;
    };

    # --- Hugues's Windows PC: its console screen in the Kasm desktop ---------
    # Hugues's PC (HUGUES, Windows 11) runs TightVNC in APPLICATION mode inside
    # its interactive session 1, the only mode that mirrors the CONSOLE: the
    # service mode captures session 0 and hands out a black framebuffer, and RDP
    # would disconnect him (single-session client Windows) besides needing his
    # password. Its RFB server listens on 127.0.0.1:5900 only; this forward
    # re-exposes it as 127.0.0.1:15900 for the KasmVNC viewer started by the
    # xstartup prelude in profiles/tower (huguesViewerPrelude).
    # `wintun` is his Windows sshd through the VPS (rack:2280), so it works
    # outside tower's LAN. Session 1 only lives while he is logged on: a failed
    # tunnel is the normal state then, hence the infinite retry.
    systemd.services.hugues-vnc-tunnel = {
      description = "Loopback forward to Hugues's PC VNC console (ssh -L 15900)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 30;
        # ControlMaster=no on purpose: hermes's ssh_config multiplexes by
        # default, and a mux client that only asks for a forward exits
        # immediately (measured 06/12/2026: the unit reported success after
        # 467 ms and nothing listened on 15900). The forward must own its
        # connection.
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none "
          + "-o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-o BatchMode=yes -L 127.0.0.1:15900:127.0.0.1:5900 wintun";
      };
    };

    # --- VNC of the laptop (wayvnc on its niri session) ----------------------
    # Same shape as hugues-vnc-tunnel: wayvnc listens on the laptop's
    # 127.0.0.1:5900 only, tower forwards it to 15901 for the second window of
    # the Kasm desktop (huguesViewerPrelude in profiles/tower). wayvnc is
    # started by hand inside marc's session (`-C /tmp/wayvnc-laptop.conf`, no
    # auth, loopback + ssh only); it is NOT declared in the flake yet, so the
    # forward is the only stable half. `laptop` is on the mesh (MagicDNS).
    systemd.services.laptop-vnc-tunnel = {
      description = "Loopback forward to the laptop VNC session (ssh -L 15901)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 30;
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none "
          + "-o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-o BatchMode=yes -L 127.0.0.1:15901:127.0.0.1:5900 laptop";
      };
    };

    # --- llama-swap on Hugues's PC (six GGUF, one endpoint) -------------------
    # Same pattern as hugues-vnc-tunnel: llama-swap listens on the PC's own
    # 127.0.0.1:8080 (it must never be reachable from his LAN), tower forwards it
    # to 18090 and the Hermes provider `hugues` points there (18080 is the
    # phone MCP forward, an earlier choice that collided with it). A service and
    # not a session `ssh -N -L` so it survives disconnections and reboots.
    systemd.services.hugues-llm-tunnel = {
      description = "Loopback forward to llama-swap on Hugues's PC (ssh -L 18090)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 30;
        # ControlMaster=no / ControlPath=none: /etc/ssh/ssh_config sets
        # auto-mux, so without this the service reuses the ControlMaster socket
        # of hermes' interactive ssh to the same host, its -N/-L request lands on
        # that master and the service exits 0 in a restart loop
        # (observed 06/12/2026, 3 restarts, 18090 never bound).
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none "
          + "-o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-o BatchMode=yes -L 127.0.0.1:18090:127.0.0.1:8080 wintun";
      };
    };

    # --- iprep MCP: aggregated IP reputation score ---------------------------
    # Hand-written stdio server (python stdlib, no dependency) that
    # queries public keyless sources (Scamalytics, AlienVault OTX,
    # StopForumSpam, GreyNoise community, Project HoneyPot, DNSBL) and returns
    # a normalized risk 0-100 per source + the average. AbuseIPDB and
    # IPQualityScore are added if ABUSEIPDB_API_KEY / IPQS_API_KEY are
    # provided in the environment (optional, without a key they are ignored).
    services.hermes-agent.mcpServers.iprep = {
      command = "${pkgs.python3}/bin/python3";
      args = [ "/home/marc/git/iprep-mcp/server.py" ];
      # The MCP reads four sources in the real Chrome on the Mac: it needs
      # node to drive the CDP and the loopback tunnel below.
      env.IPREP_NODE = "${pkgs.nodejs}/bin/node";
      timeout = 300;
    };

    # Loopback tunnel to the CDP of the Mac's "agent" Chrome (9222 on the Mac side,
    # 19222 on the tower side). The iprep MCP uses it for the four sources that
    # Cloudflare closes to curl and headless Chromium: AbuseIPDB,
    # IPQualityScore, Cisco Talos, check.spamhaus.org. Same pattern as
    # phone-mcp-tunnel: a service, not a session `ssh -N -L`, so that it
    # survives disconnections. Host `mac` (autossh reverse tunnel of the Mac), so
    # valid also outside tower's LAN.
    systemd.services.mac-cdp-tunnel = {
      description = "Loopback tunnel to the CDP of the Mac's agent Chrome";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # Peer asleep = expected failure: retry forever (cf. phone-mcp-tunnel).
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 15;
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none "
          + "-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-o BatchMode=yes -L 127.0.0.1:19222:127.0.0.1:9222 mac";
      };
    };

    # Loopback tunnel to the CDP of the AGENT browser on the laptop (9222 on the
    # laptop, 9224 on tower, which is what `browser.cdp_url` names). tower is
    # CPU-only and shares its cores with everything else marc runs: the agent
    # browser (ungoogled-chromium of modules/nixos/chromium-hermes, same profile
    # and extensions as the Mac) lives on the laptop, which carries the 3060 and
    # the spare cores. Same pattern as mac-cdp-tunnel: a service, not a session
    # `ssh -N -L`, so it survives a disconnection; port 19222 stays the Mac's
    # (iprep MCP), only 9224 moves.
    systemd.services.laptop-cdp-tunnel = {
      description = "Loopback tunnel to the CDP of the laptop's agent browser";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 15;
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none "
          + "-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-o BatchMode=yes -L 127.0.0.1:9224:127.0.0.1:9222 laptop";
      };
    };

    # CDP for rentscout's RentHop scrape: a REAL Chrome on marc's Mac (9222),
    # not the agent browser. RentHop sits behind Cloudflare, which challenged
    # every Chromium on tower ("Just a moment..." with or without a desktop UA):
    # what passes is Marc's Chrome on a residential line. It used to be an
    # imperative `--user` unit bound to 9224; 9224 now belongs to the agent
    # browser (laptop), so this gets its own port (9225) and the supervision of
    # the peerTunnels table -- RENTSCOUT_CDP_URL follows in
    # services/rentscout.
    systemd.services.renthop-cdp-tunnel = {
      description = "Loopback tunnel to the CDP of the Mac's Chrome (rentscout / RentHop)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 15;
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none -o ConnectTimeout=10 "
          + "-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-o BatchMode=yes -L 127.0.0.1:9225:127.0.0.1:9222 mac";
      };
    };

    # --- chrome-mac MCP: Mac's Chrome MCP Server extension -------------------
    # Replaces firefox-mac (Marionette) since 15/11/2026. Measurement on tower:
    # a Firefox launched with --marionette advertises navigator.webdriver=true even
    # without an attached client, whereas a Chromium reached by --remote-debugging-port
    # alone stays at false. The extension, loaded in the Mac's Chrome, adds
    # in addition the browser APIs (tabs, bookmarks, history, downloads) and
    # accepts several simultaneous clients (Marionette only accepts one).
    # On the Mac side (imperative, outside the flake, like geckodriver):
    #   npm i -g mcp-chrome-bridge && mcp-chrome-bridge register
    # then load ~/apps/chrome-mcp-server by hand in chrome://extensions
    # (Chrome 157 refuses --load-extension). The bridge listens on 127.0.0.1:12306/mcp
    # hence the loopback tunnel below. Threat model: the bridge has no
    # authentication, it must stay only on the Mac's loopback.
    systemd.services.mac-mcp-chrome-tunnel = {
      description = "Loopback tunnel to the MCP of the Mac's Chrome extension";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # Peer asleep = expected failure: retry forever (cf. phone-mcp-tunnel).
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "hermes";
        Group = "users";
        Restart = "always";
        RestartSec = 15;
        ExecStart = "${pkgs.openssh}/bin/ssh -N -T -o ExitOnForwardFailure=yes "
          + "-o ControlMaster=no -o ControlPath=none "
          + "-o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o TCPKeepAlive=yes "
          + "-o BatchMode=yes -L 127.0.0.1:19236:127.0.0.1:12306 mac";
      };
    };

    # --- Skip, don't fail: the wiring of peerTunnels lives at the end of the
    # file, in its own element of this mkMerge: `systemd.services` is already
    # defined in THIS attrset (phone-mcp-tunnel), and Nix refuses the same
    # attribute twice in one attrset literal.

    services.hermes-agent.mcpServers.chrome-mac = {
      url = "http://127.0.0.1:19236/mcp";
      timeout = 180;
    };

    # --- phonerep MCP: aggregated PHONE NUMBER reputation score ------
    # Same convention as iprep (risk 0-100 per source + average, 0 = clean).
    # Keyless sources: veriastra (spam score + FTC complaints, validity and
    # carrier), spamcalls, RoboKiller, shouldianswer, Nomorobo,
    # 800notes/whocallsme. phonenumbers (nix package) gives E.164
    # normalization and the line type offline. VERIASTRA_API_KEY and IPQS_API_KEY
    # are optional: without a key these sources are ignored and reported.
    # tellows and the free IPQS page still have to be read in a real browser.
    services.hermes-agent.mcpServers.phonerep = {
      command = "${pkgs.python3.withPackages (p: [ p.phonenumbers ])}/bin/python3";
      args = [ "/home/marc/git/phonerep-mcp/server.py" ];
      timeout = 180;
    };

    # --- macrep MCP: device identification from a MAC address --------
    # Same shape as iprep/phonerep (hand-written stdio server, python
    # stdlib only, no key). Keyless sources: IEEE Registration Authority
    # (oui.csv, cached on the host), macvendorlookup and api.macvendors.
    # Returns the vendor assignment block plus the address flags; a
    # locally administered (randomized) MAC is reported as not
    # identifiable. MACADDRESS_IO_API_KEY is optional (macaddress.io
    # source, omitted without a key).
    services.hermes-agent.mcpServers.macrep = {
      command = "${pkgs.python3}/bin/python3";
      args = [ "/home/marc/git/macrep-mcp/server.py" ];
      timeout = 180;
    };

    # --- Pangolin MCP: self-hosted integration API ---
    # The v1 API (Bearer key, "hermes" key of the dashboard's apiKeys table) is
    # enabled by the enable_integration_api flag of services/pangolin and
    # answers on api.marcpartensky.com/v1 (dedicated traefik router); NOT on
    # pangolin.vps.marcpartensky.com which only serves the dashboard. The script
    # (services/hermes/pangolin-mcp.py) re-reads the key at each call; a
    # already-running process keeps its old PANGOLIN_BASE_URL until
    # hermes restarts.

    # --- voice MCP (TTS): HTTP server on the LAPTOP, reached via the tailnet ---
    # The engines (Phonon, Kokoro on CPU; OmniVoice, Ming, Chatterbox, Breeze
    # on GPU), the weights and the RTX 3060 are on the laptop: any voice
    # generation stays there, whichever machine drives the agent. The
    # server lives in services/tts-mcp (laptop) and keeps the models warm;
    # large timeout because a GPU engine loads its model before speaking.
    # Address: laptop's tailscale (100.64.0.4), port open on
    # tailscale0 only.
    services.hermes-agent.mcpServers.tts = {
      url = "http://100.64.0.4:8092/mcp";
      timeout = 900;
    };

    # --- mcpdoc: the doc of every MCP server of the host, as an MCP server ---
    # Own repo /home/marc/git/mcpdoc, loopback 9154 (the public door is behind
    # the Pangolin SSO gate, loopback is open to hermes). doc_servers lists
    # every server with its status, doc_scan runs the loopback port scan and
    # picks up servers started by hand, doc_test checks that the routes answer
    # (initialize + tools/list, nothing executed), doc_call runs one for real.
    # Long timeout: a doc_test walks the whole inventory and a doc_call can be
    # slow upstream (120 s budget inside mcpdoc itself).
    services.hermes-agent.mcpServers.mcpdoc = {
      url = "http://127.0.0.1:9154/mcp";
      timeout = 240;
    };

    # --- personal-vault: the agent's own context store, over stdio ---
    # aivault.marcpartensky.com holds the vault; this entry gives the agent the
    # same store locally, so skills, memories and imported documents are
    # readable without shelling out. The policy file
    # (/var/lib/hermes/.config/personal-vault/agents.yml) decides what the
    # `hermes` agent may read and write: the tool list is not the boundary.
    # Store and passphrase live under /var/lib/hermes (0600, owned by hermes).
    services.hermes-agent.mcpServers.personal-vault = {
      command = "/var/lib/hermes/personal-vault/bin/pvault";
      args = [
        "mcp"
        "--agent" "hermes"
        "--store" "/var/lib/hermes/.hermes/state/personal-vault/vault.pvdb"
        "--passphrase-file" "/var/lib/hermes/.hermes/state/personal-vault/store.pass"
      ];
      timeout = 120;
    };

    # --- Vaultwarden MCP: temporarily disabled (sops manifest block) ---
    # services.hermes-agent.mcpServers.vaultwarden = {
    #   command = "vaultwarden-mcp";

    # --- node/npm required for the GitHub server (npx) ---
    # (added in extraPackages above: the option accepts only one definition)

    # --- ollama: local embeddings for mem0 ---
    # nomic-embed-text = 768 dims, supported by the mem0 plugin. CPU is enough.
    services.ollama = {
      enable = true;
      loadModels = ["nomic-embed-text"];
    };

    # claude also available for marc and hermes CLI sessions
    # (the SYSTEM python3 is already added outside the block above, see at the top of
    # `config`: required by the SSH probe of Hermes Desktop)

    # Agent secrets: A SINGLE sops file (secrets/hermes-agent.yml),
    # recipients = tower + laptop + VPS + Mac. It replaces the copies
    # scattered around (hermes_env was encrypted twice, in tower.yml AND
    # anywhere.yml): adding a fallback host now only requires a
    # `sops updatekeys secrets/hermes-agent.yml` instead of one per file.
    # What remains outside this file is deliberately single-host: gemini and
    # the Matrix/Discord token (single bot, two gateways with the same token would
    # fight over the connection).
    sops.secrets."hermes_env" = {
      sopsFile = ../../secrets/hermes-agent.yml;
    };

    # Key of the direct DeepSeek account, in clear for the agent: its content is a
    # dotenv ("DEEPSEEK_API_KEY=...") added to the unit's environmentFiles,
    # so read by the INTEGRATED deepseek provider (model.provider above).
    # Same file as the balance shown by the usage dashboard
    # (secrets/deepseek.yml): one rotation point, rewrite both keys
    # (deepseek_api_key + hermes_deepseek_env) together. The stale
    # hermes_deepseek_env entry left in hermes-agent.yml is no longer read.
    sops.secrets."hermes_deepseek_env" = lib.mkIf config.services.hermes.enableDeepseekToken {
      key = "hermes_deepseek_env";
      sopsFile = ../../secrets/deepseek.yml;
    };

    # Key of the Meta Model API account (INTEGRATED meta-ai provider, env MODEL_API_KEY).
    # dotenv content, like the DeepSeek key. Standard mode only on the Meta
    # side (no Contributor for Ember): the content is not used to
    # train. Rotation / setting the value: sops set, never the file by
    # hand.
    sops.secrets."hermes_meta_env" = {
      key = "hermes_meta_env";
      sopsFile = ../../secrets/hermes-agent.yml;
    };

    # Gemini key (Google AI Studio) for the INTEGRATED gemini provider (env
    # GOOGLE_API_KEY). dotenv content, same mechanism as deepseek/meta. No
    # plugin or CLI required: the provider speaks HTTPS to
    # generativelanguage.googleapis.com. Free tier = prompts used to
    # improve Google products; take the paid tier to avoid it.
    sops.secrets."hermes_gemini_env" = lib.mkIf config.services.hermes.enableGeminiToken {
      key = "hermes_gemini_env";
      sopsFile = ../../secrets/hermes-gemini.yml;
    };

    # Second Gemini key (Google AI Studio) of marc's YouTube account, dotenv
    # content ("GEMINI_API_KEY=...") so the provider's credential pool sees a
    # second free-tier quota next to GOOGLE_API_KEY. Recipients: tower and mac
    # (recoverable), so the same enable flag as the first key keeps other
    # hosts from trying to decrypt it.
    # This is the last Gemini key declared here on purpose: the extra free-tier
    # accounts (garageisep, numeris, partenskymarc, juniorisep, gptl44) are
    # runtime pool credentials added with `hermes auth add gemini --type
    # api-key`, archived in the agent vault. They need no sops file, no nix
    # line and no rebuild, and a dead key is replaced with one command.
    sops.secrets."hermes_gemini_ytb_env" = lib.mkIf config.services.hermes.enableGeminiToken {
      key = "hermes_gemini_ytb_env";
      sopsFile = ../../secrets/hermes-gemini-ytb.yml;
    };

    # NanoGPT key, dotenv ("NANOGPT_API_KEY=..."), read by the custom
    # provider `nanogpt` declared under `providers:` above.
    sops.secrets."hermes_nanogpt_env" = lib.mkIf config.services.hermes.enableNanogptToken {
      key = "hermes_nanogpt_env";
      sopsFile = ../../secrets/hermes-nanogpt.yml;
    };

    # --- Agent-LOCAL tokens, formerly PLAINTEXT files in $HERMES_HOME --------
    # matrix-token, podcast-hub-token, mnemo-token and simplefin-access-url used
    # to sit in clear under /var/lib/hermes/.hermes, written by hand (or by the
    # helper itself) and read THROUGH THOSE PATHS by skills and helper scripts
    # (create_salon.py, workspace/learning-podcasts/hub.py, finance_recap.py,
    # the Matrix E2EE probes). Their values now live in
    # secrets/hermes-local.yml and sops-nix installs each one AT ITS HISTORICAL
    # PATH: `path` overrides the default /run/secrets/<name>, so no consumer had
    # to change. mode 0400 (not 0600) is deliberate: the agent must READ them
    # and must NOT be able to write plaintext back; root-only would break the
    # consumers, which run as hermes. Rotation = `sops set
    # secrets/hermes-local.yml <key>` then a switch; an in-place rewrite of
    # those paths now fails by design (that is what made them plaintext).
    sops.secrets."hermes_matrix_token" = lib.mkIf config.services.hermes.enableMatrixToken {
      key = "matrix_token";
      sopsFile = ../../secrets/hermes-local.yml;
      path = "/var/lib/hermes/.hermes/matrix-token";
      owner = "hermes";
      group = "hermes";
      mode = "0400";
    };
    sops.secrets."hermes_podcast_hub_token" = {
      key = "podcast_hub_token";
      sopsFile = ../../secrets/hermes-local.yml;
      path = "/var/lib/hermes/.hermes/podcast-hub-token";
      owner = "hermes";
      group = "hermes";
      mode = "0400";
    };
    sops.secrets."hermes_mnemo_token" = {
      key = "mnemo_token";
      sopsFile = ../../secrets/hermes-local.yml;
      path = "/var/lib/hermes/.hermes/mnemo-token";
      owner = "hermes";
      group = "hermes";
      mode = "0400";
    };
    # Same credential as the one services/simplefin-mcp declares from
    # secrets/simplefin.yml, but that module is NOT imported by tower (no
    # /run/secrets/simplefin_access_url on the host) while config.yaml hands
    # SIMPLEFIN_ACCESS_URL_FILE to the MCP: the plaintext fallback file was the
    # only working source. This declaration makes the sops value the live one,
    # at the path the finance scripts already read.
    sops.secrets."hermes_simplefin_access_url" = {
      key = "simplefin_access_url";
      sopsFile = ../../secrets/hermes-local.yml;
      path = "/var/lib/hermes/.hermes/simplefin-access-url";
      owner = "hermes";
      group = "hermes";
      mode = "0400";
    };

    # Key of the API Server listener of the default profile ("hermes_api_server_env" key
    # of the sops file, value = dotenv content "API_SERVER_KEY=..."). Same value
    # as HERMES_BRIDGE_API_KEY on the services/discord-bot side, which sends it as Bearer:
    # the Discord bridge and the API server therefore share THE SAME key, encrypted
    # once in secrets/discord-hermes-bridge.yml.
    sops.secrets."hermes_api_server_env" = {
      # Lives in hermes-agent.yml so that the fallback laptop can
      # decrypt it (secrets/discord-hermes-bridge.yml only has tower's key).
      # SAME VALUE as HERMES_BRIDGE_API_KEY of services/discord-bot, which still reads it
      # from its own file: rotation = rewrite both keys in
      # the same step (see the header of both files).
      key = "hermes_api_server_env";
      sopsFile = ../../secrets/hermes-agent.yml;
    };

    # The secret above is a BARE key: rendered into .env by concatenation, it
    # would have no variable name. The template below turns it into a real
    # dotenv (API_SERVER_KEY=...), consumed by the hermes-agent unit.
    sops.templates."hermes-api-server.env".content = ''
      API_SERVER_KEY=${config.sops.placeholder."hermes_api_server_env"}
    '';

    # API key of the Pangolin MCP (root key "pangolin_api_key" of
    # secrets/common.yml, value = "hermes" key created in the dashboard).
    # owner hermes + 0400: the MCP is an agent process and re-reads this
    # file itself at each HTTP call. The former declaration pointed to
    # a non-existent nested key pangolin.api_key ("the key 'pangolin'
    # cannot be found" made any switch fail: left out of service
    # until now).
    sops.secrets."pangolin_api_key" = lib.mkIf config.services.hermes.enableAgent {
      sopsFile = ../../secrets/hermes-agent.yml;
      owner = "hermes";
      mode = "0400";
    };

    # Master password of the agent's Vaultwarden technical account
    # (hermes@marcpartensky.com), read by ~/.hermes/scripts/vault-get.sh.
    # It lived in services/vaultwarden/default.nix as long as this module was
    # imported by services/default.nix (so tower AND the laptop). Since
    # 14/11/2026 the Vaultwarden vault only runs on the VPS (profile
    # anywhere, single source of truth): the module is no longer imported here, but
    # the agent still needs the secret on tower to open its vault
    # remotely. File encrypted to tower's only age key.
    sops.secrets."vaultwarden/agent_password" = lib.mkIf config.services.hermes.enableAgent {
      key = "vaultwarden_agent_password";
      sopsFile = ../../secrets/hermes-agent.yml;
      owner = "hermes";
      group = "hermes";
      mode = "0400";
    };

    # Matrix token of the bot (@hermes) - "hermes_matrix_env" key of the sops file,
    # value = dotenv content (MATRIX_ACCESS_TOKEN=...) merged into .env.
    # Declared only where the option is active: the recipients of the file
    # do not include anywhere/laptop, declaring the secret there would fail
    # the activation (setupSecrets "0 successful groups required").
    sops.secrets."hermes_matrix_env" = lib.mkIf config.services.hermes.enableMatrixToken {
      sopsFile = ../../secrets/hermes-matrix.yml;
    };

    # Token of the dedicated Discord bot (voice + text) - "hermes_discord_env" key of
    # the sops file, value = dotenv content (DISCORD_BOT_TOKEN=...) merged
    # into .env. Declared only where the option is active, same reason as
    # for the Matrix token.
    sops.secrets."hermes_discord_env" = lib.mkIf config.services.hermes.enableDiscordToken {
      sopsFile = ../../secrets/hermes-discord.yml;
    };

    # --- Direct SSH access from hermes (tower) to the other hosts that import
    # this module (laptop, anywhere): defined at the top of `config` (user
    # hermes + key + sudo), common to all hosts.
    security.sudo.extraRules = [
      # marc: direct access kept (he owns the machine).
      {
        users = ["marc"];
        commands = [
          {
            command = "/run/current-system/sw/bin/nixos-rebuild";
            options = ["NOPASSWD"];
          }
          {
            command = "/nix/store/*-nixos-rebuild/bin/nixos-rebuild";
            options = ["NOPASSWD"];
          }
          {
            command = "/run/current-system/sw/bin/nixos-rebuild-gated";
            options = ["NOPASSWD"];
          }
          {
            command = "/nix/store/*-nixos-rebuild-gated/bin/nixos-rebuild-gated";
            options = ["NOPASSWD"];
          }
        ];
      }
    ];

    # --- The sudo rule above was INOPERATIVE from the hermes units ---
    # The hermes-agent module sets NoNewPrivileges=true in the serviceConfig
    # common to the gateway (hermes-agent.service) and to the backend (hermes-backend.
    # service). Under this flag the kernel IGNORES the setuid bit: sudo flatly refuses
    # ("the \"no new privileges\" flag is set"), su fails at setuid(), and the
    # flag is inherited by all children. Consequence: a session opened
    # from Matrix or from the web terminal could NOT launch the
    # nixos-rebuild that the NOPASSWD rule nevertheless grants it.
    #
    # So we disable it on both units. It does not give a root shell:
    # sudo stays bounded to the command list above.
    systemd.services.hermes-agent.serviceConfig.NoNewPrivileges = lib.mkForce false;
    systemd.services.hermes-backend.serviceConfig.NoNewPrivileges = lib.mkForce false;

    # --- A session-owned gateway must not turn the unit into a crash loop ---
    # `hermes gateway` exits 75/TEMPFAIL when THIS host already has a gateway
    # for the profile ("nothing to start", PID listed, owned by the desktop
    # session's slice). systemd reads that as a failure and restarts every 6 s
    # forever: a nixos-rebuild switch that touches this unit while a Desktop or
    # CLI session already serves 9123 leaves 27 restarts, ~1.2 s of CPU each,
    # and a journal full of the same line. 75 means "someone else owns it", so
    # there is nothing to retry; any other failure keeps its restart policy.
    systemd.services.hermes-agent.serviceConfig.RestartPreventExitStatus = [ 75 ];
    # Paired with it: 75 is not a failure of THIS unit, it is "the host is
    # already serving", so declaring it a success leaves the unit `inactive`
    # instead of `failed` (no false alarm in `systemctl --failed` or in any
    # health guard), while RestartPreventExitStatus keeps it from looping.
    systemd.services.hermes-agent.serviceConfig.SuccessExitStatus = [ 75 ];

    # --- The gateway must never be killed or starved ---
    # Without this block, hermes-agent lives in system.slice at the default weight
    # (100), on par with a nix build, without memory protection.
    #
    #  - hermes.slice CPUWeight=2000: under contention it goes before all the
    #    rest of system.slice (weight 100), i.e. 20x the default priority.
    #    A WEIGHT, not a quota: on a free machine it takes all the CPU, and nothing
    #    ever throttles it. (10000 gave ~91 % of the CPU under contention and
    #    dropped builds to ~0.2 %: too brutal, 2000 is more than enough.)
    #  - MemoryMin/MemoryLow: cgroup v2 floor, its memory is no longer
    #    reclaimable by another cgroup under pressure. Above all NO
    #    MemoryMax: that would make it killable from inside its cgroup.
    #  - OOMScoreAdjust=-1000: the kernel OOM killer excludes it.
    #  - StartLimitIntervalSec=0: systemd never gives up restarting again.
    #
    # CHILDREN inherit the cgroup: the MCP servers and the sub-processes
    # of tasks (builds, browsers, scripts) are bounded by this same weight.
    systemd.slices.hermes = {
      description = "Hermes Agent (interactive priority)";
      sliceConfig = {
        CPUWeight = 2000;
        IOWeight = 1000;
        # Hardware reservation: the threads of physical cores 6 and 7
        # (cpu12 to cpu15) belong to Hermes, excluded from background.slice. Even under
        # a 12-thread build, the gateway keeps 2 whole physical cores.
        # A WEIGHT alone guarantees nothing in absolute terms; cpuset does.
        # Until 21/11/2026 the reservation was 1 core (cpu12-13): a
        # gateway with two tasks serialized on it. Widened to 2 cores.
        # Accepted trade-off: the sub-processes of tasks (builds,
        # browsers launched by an agent) inherit the cpuset and run on
        # these 4 threads. Heavy work must go to the fleet (Windmill).
        # Only applies if the host declares services.hermes.cpuIsolation.
      } // lib.optionalAttrs (config.services.hermes.cpuIsolation != null) {
        AllowedCPUs = config.services.hermes.cpuIsolation;
      };
    };

    # `member` excludes no one: system.slice/user.slice can still
    # run on the reserved CPUs. We promote the slice to cgroup v2 root
    # partition, which makes them exclusive to Hermes and its descendants.
    # No boot parameter (isolcpus) needed. Trade-off: these CPUs are no
    # longer usable by the rest of the system, even when Hermes is idle.
    # Only on hosts that declare cpuIsolation (tower).
    systemd.services.hermes-cpuset = lib.mkIf (config.services.hermes.cpuIsolation != null) {
      description = "Promotes hermes.slice to a cpuset root partition (${config.services.hermes.cpuIsolation} exclusive)";
      wantedBy = [ "multi-user.target" ];
      after = [ "hermes.slice" ];
      before = [ "hermes-agent.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = pkgs.writeShellScript "hermes-cpuset" ''
          set -eu
          cg=/sys/fs/cgroup/hermes.slice
          desired=${config.services.hermes.cpuIsolation}
          # Adding cpus cannot fail in itself; the fallback covers the case
          # where the kernel refuses to hot-modify an already-active partition.
          if ! echo "$desired" > "$cg/cpuset.cpus.exclusive" 2>/dev/null; then
            echo member > "$cg/cpuset.cpus.partition"
            echo "$desired" > "$cg/cpuset.cpus.exclusive"
          fi
          if [ "$(cat "$cg/cpuset.cpus.partition")" != "root" ]; then
            echo root > "$cg/cpuset.cpus.partition"
          fi
        '';
      };
    };
    # Interpreter hooks (see the let binding): exposed so the mobile and guest
    # modules can prepend the same directory to their units' PYTHONPATH.
    services.hermes.hooksSitePackages = hooksSitePackages;
    services.hermes.cliWithHooks = cliWithHooks;

    systemd.services.hermes-agent = {
      # A NixOS rebuild must not cut the gateway: its tasks live
      # inside it. restartIfChanged=false => switch-to-configuration updates
      # the unit file but does not restart the running process; the
      # new config applies at the next manual start.
      restartIfChanged = false;
      # First on PYTHONPATH so `site` imports our sitecustomize (interpreter hooks).
      environment.PYTHONPATH = hooksSitePackages;
      serviceConfig = {
        Slice = "hermes.slice";
        OOMScoreAdjust = -1000;
        MemoryMin = "1G";
        MemoryLow = "2G";
        ManagedOOMPreference = "avoid";
      };
      unitConfig.StartLimitIntervalSec = 0;
    };
    # The backend serves the desktop and the web terminal: same treatment.
    systemd.services.hermes-backend = {
      restartIfChanged = false;
      # Same reason as hermes-agent: the interpreter hooks live in a directory that
      # must precede the wrapper's PYTHONPATH entries.
      environment.PYTHONPATH = hooksSitePackages;
      serviceConfig = {
        Slice = "hermes.slice";
        OOMScoreAdjust = -1000;
        MemoryMin = "256M";
        MemoryLow = "512M";
        ManagedOOMPreference = "avoid";
      };
      unitConfig.StartLimitIntervalSec = 0;
    };

    # --- OpenRouter curation refresh (see `model_catalog` in `settings`) ---
    # Rewrites $HERMES_HOME/model-catalog-openrouter.json from the upstream master
    # manifest plus the extra model ids given on the command line. On a failed
    # fetch the script keeps the previous file, so a bad network day leaves the
    # picker's OpenRouter row intact instead of emptying it. Runs once at boot
    # (the home can be recreated empty) and daily; `Persistent = true` catches up
    # a missed window after the machine was off. The list only changes when
    # upstream adds/removes a curated model, so a stale file is a cosmetic lag,
    # never a broken picker.
    systemd.services.hermes-openrouter-catalog = {
      description = "Refresh the self-hosted OpenRouter curation list of Hermes";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = "hermes";
        Group = "hermes";
        Environment = "HERMES_HOME=/var/lib/hermes/.hermes";
        ExecStart = "${pkgs.python3}/bin/python3 /var/lib/hermes/.hermes/scripts/refresh-openrouter-catalog.py";
      };
    };
    systemd.timers.hermes-openrouter-catalog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "15m";
      };
    };

    # --- Matrix E2EE watchdog (dead olm ratchet toward @marc's devices) ---
    # Compares the recent @hermes megolm sessions of the Hermes room with
    # the server key backup; a session missing >30 min after rotation was
    # never imported by at least one device (broken olm share, logged as
    # "successfully shared" by mautrix - the loss is silent by design).
    # With --repair it asks the running gateway (matrix-live-send socket) for
    # fresh olm sessions toward @marc's devices and a new megolm session, then
    # emits a probe. It never writes to crypto.db itself. Output goes to the journal only; the
    # user-visible alert is the probe message itself in the room.
    systemd.services.hermes-matrix-e2ee-watchdog = lib.mkIf config.services.hermes.enableMatrixToken {
      description = "Matrix E2EE key-share watchdog for the Hermes room";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = "hermes";
        Group = "hermes";
        Environment = [
          "HERMES_HOME=/var/lib/hermes/.hermes"
          "HERMES_BIN=${cliWithHooks}/bin/hermes"
        ];
        # psql is resolved by the watchdog itself (absolute path):
        # a systemd oneshot PATH does not carry the hermes profile.
        ExecStart = "${pkgs.python3}/bin/python3 /var/lib/hermes/.hermes/scripts/matrix-e2ee-watchdog.py --repair";
      };
    };
    systemd.timers.hermes-matrix-e2ee-watchdog = lib.mkIf config.services.hermes.enableMatrixToken {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*:0/15";
        Persistent = true;
      };
    };

    # --- Opus for Discord voice ---
    # The Hermes Discord adapter (plugins/platforms/discord/adapter.py) loads
    # libopus via ctypes.util.find_library("opus"), which on NixOS finds nothing:
    # no /etc/ld.so.cache, and the gcc/ld fallback fails for lack of binaries. The
    # fallback `ld -L <LD_LIBRARY_PATH> -lopus` + `objdump` works with binutils
    # on the PATH (extraPackages), and LD_LIBRARY_PATH is needed IN the
    # process environment from startup: dlopen("libopus.so.0") uses the value read
    # by ld.so at launch, a variable added later via .env is not
    # enough. It is the env of the systemd UNIT (the module's `environment` option, for
    # its part, only writes $HERMES_HOME/.env).
    # Verified: find_library -> libopus.so.0, discord.opus.is_loaded() -> True,
    # Decoder/Encoder opus instantiable.
    systemd.services.hermes-agent.environment.LD_LIBRARY_PATH = "${pkgs.libopus}/lib";

    # --- Desktop plugin: vim-keybindings (declarative, managed by nix) ---
    # Creates the plugin in /var/lib/hermes/.hermes/desktop-plugins/vim-bindings/
    # via tmpfiles + oneshot service at the start of the hermes service.
    systemd.tmpfiles.rules = [
      "d /var/lib/hermes/.hermes/desktop-plugins 0755 hermes hermes -"
      "d /var/lib/hermes/.hermes/desktop-plugins/vim-bindings 0755 hermes hermes -"
      # Catppuccin theme of the web dashboard: the file lives in this repo and arrives
      # in the Hermes home by store symlink (the dashboard only reads, so the
      # 0444 of the store is enough). The file name AND the `name:` of the YAML must
      # stay equal, otherwise _discover_user_themes() silently ignores it.
      "d /var/lib/hermes/.hermes/dashboard-themes 0755 hermes hermes -"
      "L+ /var/lib/hermes/.hermes/dashboard-themes/catppuccin-mocha-lavender.yaml - hermes hermes - ${./dashboard-themes/catppuccin-mocha-lavender.yaml}"
      # Hermes skin (CLI + TUI + desktop): the YAML lives in this repo but is
      # COPIED, not symlinked, by the activation script below. Why: the
      # gateway's change_watcher watches the mtime of the active skin file, and a
      # store file keeps mtime=1, so a symlink NEVER repaints the
      # desktop after a color tweak. The copy takes a fresh mtime at
      # each switch, which triggers `skin.changed` without a gateway restart.
      "d /var/lib/hermes/.hermes/skins 0755 hermes hermes -"
      "a /home/marc - - - - u:hermes:--x,m::--x"
      "a /home/marc/git - - - - u:hermes:--x,m::r-x"
      # Repos outside nixos: hermes only has --x on /home/marc/git, so it can
      # only create a new repo when the directory already exists with an ACL.
      # mcp-rust (Rust MCP servers) is created here once and for all; add one
      # line per new repo instead of widening the parent directory.
      "d /home/marc/git/mcp-rust 2775 marc dev -"
      "a /home/marc/git/mcp-rust - - - - u:hermes:rwX"
      # vault-share (vault-share.marcpartensky.com): own repo, Rust + static
      # front, sharing Vaultwarden items with the Hermes account.
      "d /home/marc/git/vault-share 2775 marc dev -"
      "a /home/marc/git/vault-share - - - - u:hermes:rwX"
    ];

    # Skin copy at each activation (see the tmpfiles comment): fresh
    # mtime => `skin.changed` => desktop, CLI and TUI repainted without restart.
    system.activationScripts."hermes-skin" = ''
      install -d -m 0755 -o hermes -g hermes /var/lib/hermes/.hermes/skins
      install -m 0644 -o hermes -g hermes ${./skins/claude-code.yaml} \
        /var/lib/hermes/.hermes/skins/claude-code.yaml
    '';

    # DirectSDK plugin: installed as a WRITABLE copy, not through `extraPlugins`.
    # Hermes stages every provider plugin with copytree + rename
    # (providers/plugin_reload.py, _snapshot), and renaming a directory needs
    # write access to it: a store path is 0555, so the gateway logged "Could not
    # stage provider plugin ... Permission denied" (24/12/2026) and never loaded it.
    # The secondary profiles (discord-bridge...) only scan their OWN plugins/
    # directory, hence one copy each. `.nix-source` marks our copies: anything
    # else carrying the provider's name was installed by hand and is moved to
    # backups/, never deleted (two copies would register the provider twice).
    system.activationScripts."hermes-claude-plugin" = lib.stringAfter [ "hermes-agent-setup" ] ''
      home=/var/lib/hermes/.hermes
      src=${claudeDirectSdkPlugin}
      for d in "$home"/plugins/* "$home"/plugins/model-providers/* "$home"/profiles/*/plugins/*; do
        [ -d "$d" ] && [ ! -L "$d" ] && [ ! -e "$d/.nix-source" ] && [ -f "$d/plugin.yaml" ] || continue
        ${pkgs.gnugrep}/bin/grep -q '^name: *${claudeProvider} *$' "$d/plugin.yaml" || continue
        dest="$home/backups/claude-directsdk-$(${pkgs.coreutils}/bin/date +%s%N)"
        ${pkgs.coreutils}/bin/install -d -m 0750 -o hermes -g hermes "$home/backups"
        ${pkgs.coreutils}/bin/mv "$d" "$dest"
        echo "hermes: hand-installed Claude plugin moved from $d to $dest"
      done
      for p in "$home" "$home"/profiles/*/; do
        [ -d "$p" ] || continue
        p="''${p%/}"
        [ -d "$p/plugins" ] || ${pkgs.coreutils}/bin/install -d -m 0750 -o hermes -g hermes "$p/plugins"
        old="$p/plugins/nix-managed-claude-subscription-directsdk"
        [ ! -L "$old" ] || ${pkgs.coreutils}/bin/rm -f "$old"
        dst="$p/plugins/claude-subscription-directsdk"
        [ "$(${pkgs.coreutils}/bin/cat "$dst/.nix-source" 2>/dev/null)" != "$src" ] || continue
        new="$home/.claude-directsdk.new"
        ${pkgs.coreutils}/bin/rm -rf "$new"
        ${pkgs.coreutils}/bin/cp -r --no-preserve=mode,ownership --preserve=timestamps "$src" "$new"
        echo "$src" > "$new/.nix-source"
        ${pkgs.coreutils}/bin/chmod -R u=rwX,g=rX,o= "$new"
        ${pkgs.coreutils}/bin/chown -R hermes:hermes "$new"
        ${pkgs.coreutils}/bin/rm -rf "$dst"
        ${pkgs.coreutils}/bin/mv "$new" "$dst"
      done
    '';

    # Pinned models, declared here instead of clicked in the picker: the
    # desktop app keeps its favourites in $HERMES_HOME/ui-preferences.json,
    # under `hermes.desktop.favorite-models` (a list of "provider::model").
    # Merge (never overwrite) so the rest of the UI state, including what marc
    # stars by hand, survives. Idempotent: the file is only rewritten (and the
    # revision bumped) when the merged list actually differs, otherwise every
    # switch would repaint the desktop for nothing.
    system.activationScripts."hermes-model-pins" = ''
      f=/var/lib/hermes/.hermes/ui-preferences.json
      pins='["custom:nanogpt::deepseek/deepseek-v4.1-flash","custom:nanogpt::openai/gpt-6.1-terra","custom:nanogpt::meta/muse-ember","${claudeProvider}::claude-sonnet-5-6[1m]","${claudeProvider}::claude-opus-5-6[1m]","${claudeProvider}::claude-haiku-5-5[1m]"]'
      if [ -f "$f" ]; then
        jq_bin=${pkgs.jq}/bin/jq
        # The app stores every value as a STRING (arrays are JSON-encoded),
        # hence the decode below; accept a raw array too so the script does not
        # corrupt a file written by a build that changed the convention.
        old=$("$jq_bin" -c '((.values // {})["hermes.desktop.favorite-models"] // "[]")
                            | if type == "string" then (try fromjson catch []) else . end' "$f")
        new=$("$jq_bin" -c -n --argjson a "$old" --argjson b "$pins" '$a + $b | unique')
        kind=$("$jq_bin" -r '((.values // {})["hermes.desktop.favorite-models"] // "[]") | type' "$f")
        if [ "$old" != "$new" ] || [ "$kind" != "string" ]; then
          "$jq_bin" --arg merged "$new" '
            .values = (.values // {})
            | .values["hermes.desktop.favorite-models"] = $merged
            | .revision = (.revision // 0) + 1
          ' "$f" > "$f.nix-tmp" \
            && chown hermes:hermes "$f.nix-tmp" \
            && chmod 600 "$f.nix-tmp" \
            && mv "$f.nix-tmp" "$f"
        fi
      fi
    '';

        # --- vim-bindings plugin: DISABLED (JS heredoc parsing issues in Nix)
        # systemd.services.hermes-vim-bindings-plugin = { ... };
    })

    # --- Skip, don't fail: the peer-dependent tunnels of this module ---------
    # ExecCondition: the peer is absent -> systemd SKIPS the unit instead of
    # marking it failed, so a rebuild whose activation restarts these units no
    # longer exits 4 just because a peer is off, asleep or cut off.
    # startAt: the timer is the retry loop, and the only thing that revives a
    # skipped unit (Restart= never fires on a skipped one).
    # Table and probe: peerTunnels / peerProbe in the let block.
    (lib.mkIf config.services.hermes.enableAgent {
      systemd.services = lib.mapAttrs (_: peer: {
        serviceConfig.ExecCondition = peerProbe peer;
        startAt = "minutely";
      }) peerTunnels;

      # The timers that `startAt` generates default to AccuracySec=1min, i.e.
      # a comeback anywhere within the following minute; 10 s keeps the tunnel
      # honest without waking the host up more than it already is.
      systemd.timers = lib.mapAttrs' (name: _: lib.nameValuePair name {
        timerConfig.AccuracySec = "10s";
      }) peerTunnels;
    })

    # --- elevenreader MCP: marc's own ElevenReader account (private Reader API) -
    # Rust daemon (repo /home/marc/git/mcp-rust, crate `elevenreader`, Streamable
    # HTTP on loopback). Built OFF tower (laptop ZFS full, so the VPS compiles:
    # same glibc 2.42), binary dropped in /var/lib/hermes/.hermes/bin/.
    # The refresh token is read from a 0600 file under the state dir, never from
    # the environment of the unit (systemd leaks env to `systemctl show`).
    # Guardrails live in the binary and are documented in the skill
    # `elevenreader-operations`: 1.2 s pacing + jitter, 429 circuit breaker,
    # daily call/char budget, dead-token marker, read-only by default.
    (lib.mkIf config.services.hermes.enableAgent {
      systemd.services.elevenreader-mcp = {
        description = "ElevenReader MCP (library, text, voices) over Streamable HTTP";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # a throttled account is the failure mode we refuse to hammer: back off,
        # never a tight restart loop
        unitConfig = {
          StartLimitIntervalSec = 600;
          StartLimitBurst = 3;
        };
        environment = {
          HOME = "/var/lib/hermes";
          MCP_PORT = "18093";
          ELEVENREADER_TOKEN_FILE = "/var/lib/hermes/.hermes/state/elevenreader/refresh-token";
          ELEVENREADER_STATE_DIR = "/var/lib/hermes/.hermes/state/elevenreader";
          ELEVENREADER_CACHE_DIR = "/var/lib/hermes/.hermes/state/elevenreader/cache";
          ELEVENREADER_MIN_GAP_MS = "1200";
          ELEVENREADER_MAX_REQ_DAY = "300";
          ELEVENREADER_MAX_CHARS_DAY = "8000000";
          ELEVENREADER_TTS_MAX_CHARS = "1000";
        };
        serviceConfig = {
          Type = "simple";
          User = "hermes";
          Group = "hermes";
          ExecStart = "/var/lib/hermes/.hermes/bin/elevenreader";
          Restart = "on-failure";
          RestartSec = 30;
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = false;
          ReadWritePaths = [ "/var/lib/hermes/.hermes/state/elevenreader" ];
          RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        };
      };

      services.hermes-agent.mcpServers.elevenreader = {
        url = "http://127.0.0.1:18093/mcp";
        timeout = 240;
      };
    })

    # --- Nextcloud MCP: see services/nextcloud-mcp (single_user_basic, loopback) ---
  ];
}
