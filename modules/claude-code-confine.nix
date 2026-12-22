{
  config,
  lib,
  pkgs,
  claudeCodePkg,
  ...
}: let
  cfg = config.my.claudeCodeConfine;

  # Pinned recent build: `permissions.blockReadsOutsideWorkingDirectories`
  # needs >= 2.1.257, `permissions.blockWritesOutsideWorkingDirectories`
  # >= 2.1.314 and `sandbox.credentials.preset` >= 2.1.341. The nixpkgs
  # 26.05 package (2.1.223) satisfies none of them and silently ignores
  # the keys. The binary installed here must therefore be the 2.1.325
  # manifest pin (services/hermes/claude-code-manifest.json, the same
  # manifest the hermes service uses on the laptop, passed in by
  # `specialArgs` as claudeCodePkg), NOT the locked sadjow flake (2.1.283,
  # below the write-block floor). Bump = recopy a newer manifest there.

  managedSettings = pkgs.writeText "claude-code-managed-settings.json" (builtins.toJSON {
    permissions = {
      # Refuse Read/Grep/Glob/LSP outside the working directories, in
      # every mode including bypassPermissions. A `true` in any settings
      # file applies: no lower scope can lift it.
      blockReadsOutsideWorkingDirectories = true;
      # Same refusal for Write/Edit/NotebookEdit.
      blockWritesOutsideWorkingDirectories = true;
      # No session starts in bypass mode, `--dangerously-skip-permissions`
      # included: it degrades to `defaultMode` below.
      disableBypassPermissionsMode = "disable";
      # No auto mode either (classifier-approved = prompts skipped).
      disableAutoMode = "disable";
      defaultMode = "default";
      # Permission rules from user/project/local files are ignored, so a
      # checked-out repo cannot pre-approve itself out of this policy.
      # Interactive prompts still work.
      allowManagedPermissionRulesOnly = true;
    };
    # `allowManagedPermissionRulesOnly` makes managed settings the only
    # source of permission rules; it also drops `additionalDirectories`
    # from repo settings and ignores an allowlist-only `Read(*)` rule.
    allowManagedPermissionRulesOnly = true;
    # Hooks run outside the Bash sandbox and are not covered by the
    # write block: only managed hooks may run at all.
    allowManagedHooksOnly = true;
    # No MCP server except the ones managed settings deliver themselves.
    # `allowedMcpServers` stays unset (empty allowlist): every user,
    # project or local server is refused. Add a `managedMcpServers`
    # entry here later if one must load.
    allowManagedMcpServersOnly = true;
    requiredMinimumVersion = cfg.minimumVersion;
    sandbox = {
      # Bash commands run in the OS sandbox (Seatbelt on macOS,
      # bubblewrap on Linux): writes confined to the working
      # directories, credentials hidden by default.
      enabled = true;
      # Sandbox unavailable = refuse to start, never silently unsandbox.
      failIfUnavailable = true;
      # No retry outside the sandbox (`dangerouslyDisableSandbox`
      # parameter ignored).
      allowUnsandboxedCommands = false;
      # No repo-level sandbox exemptions either.
      excludedCommands = [];
      # Sandboxed commands go through the regular permission flow.
      autoAllowBashIfSandboxed = false;
      credentials.preset = "standard";
      # Only managed `allowRead` entries reopen home reads for sandboxed
      # commands; a repo cannot widen its own reads back.
      # macOS sandbox runtimes (Seatbelt, no external binary).
      filesystem.allowManagedReadPathsOnly = true;
    }
    # Linux sandbox runtimes: pinned bubblewrap/socat (sadjow's wrapper
    # already puts them on PATH; these paths make the choice explicit).
    // lib.optionalAttrs pkgs.stdenv.isLinux {
      bwrapPath = lib.getExe pkgs.bubblewrap;
      socatPath = lib.getExe pkgs.socat;
    };
  });

  # macOS reads managed settings from /Library/Application Support,
  # Linux from /etc/claude-code. nix-darwin has no environment.etc for
  # absolute paths outside /etc, so an activation script installs the
  # store file root-owned there (same shape as the Chromium policies).
  isDarwin = pkgs.stdenv.isDarwin;
  managedDir = if isDarwin then "/Library/Application Support/ClaudeCode" else "/etc/claude-code";
in {
  options.my.claudeCodeConfine = {
    enable = lib.mkEnableOption "confine Claude Code to the launched directory (managed settings + pinned package)";

    minimumVersion = lib.mkOption {
      type = lib.types.str;
      # Floor for managed `requiredMinimumVersion`. The installed binary
      # is the 2.1.325 manifest pin, which takes both blocks (>= 2.1.257
      # reads, >= 2.1.314 writes); a floor under an older binary that
      # silently ignores `blockWritesOutsideWorkingDirectories` would
      # defeat the confinement, so it stays at the pinned version.
      default = "2.1.325";
      description = "Oldest Claude Code version allowed to start (managed `requiredMinimumVersion`).";
    };

    installPackage = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Install the pinned Claude Code binary system-wide (environment.systemPackages).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = isDarwin || pkgs.stdenv.isLinux;
        message = "my.claudeCodeConfine: unsupported platform ${pkgs.stdenv.hostPlatform.system}";
      }
    ];

    environment.systemPackages = lib.mkIf cfg.installPackage [claudeCodePkg];

    environment.etc = lib.mkIf (!isDarwin) {
      "claude-code/managed-settings.json".source = managedSettings;
    };

    system.activationScripts = lib.mkIf isDarwin {
      claudeCodeManagedSettings.text = ''
        install -d -m 755 "${managedDir}"
        install -m 644 ${managedSettings} "${managedDir}/managed-settings.json"
      '';
    };
  };
}
