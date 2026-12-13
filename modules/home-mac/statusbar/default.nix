{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.statusBar;

  # Folder SwiftBar reads plugins from. It is set through the `PluginDirectory`
  # preference (PreferencesStore.swift) because SwiftBar 2.0.1 has NO
  # command-line flag for it: with the key unset the app blocks on a modal
  # "choose a plugin folder" alert at launch, which would stall the launchd
  # agent forever (no window server interaction possible from it).
  pluginDir = "${config.home.homeDirectory}/.config/swiftbar/plugins";

  # {name}.{refresh}.{ext}: SwiftBar parses the refresh interval from the
  # FILE NAME, not from the content.
  pluginName = "llm-usage.${cfg.refresh}.py";

  # Interpreter of the plugin: nixpkgs python + pyyaml, because the endpoint
  # list is a YAML file (macOS's /usr/bin/python3 would depend on the Xcode
  # command line tools and has no pyyaml).
  python = pkgs.python3.withPackages (ps: [ps.pyyaml]);

  # The plugin is a real, executable store file (writeTextFile + executable)
  # symlinked into the plugin folder: SwiftBar execs it directly, and
  # `MakePluginExecutable` cannot chmod a Nix store path. Only the shebang is
  # rewritten, to pin the interpreter.
  plugin = pkgs.writeTextFile {
    name = pluginName;
    executable = true;
    text =
      builtins.replaceStrings
      ["#!/usr/bin/env python3"]
      ["#!${python}/bin/python3"]
      (builtins.readFile ./swiftbar-usage.py);
  };

  # Endpoints live in a file, not in the script: keeps the plugin a plain valid
  # Python file in the repo (readable, linter-clean) while the list stays a Nix
  # option.
  configFile = (pkgs.formats.yaml {}).generate "swiftbar-urls.yaml" {urls = cfg.urls;};

  # Launch wrapper. Three activation steps can run in any order (this agent,
  # the home-manager file linking, the /Applications copy of the system
  # activation), so the agent must not assume anything is in place:
  #  - the `PluginDirectory` preference is written here because SwiftBar 2.0.1
  #    has NO command-line flag for it, and with the key unset the app blocks
  #    on a modal "choose a folder" alert (invisible from a launchd agent);
  #  - the folder is created if home-manager has not linked it yet (SwiftBar
  #    resets the preference to nil, and alerts, when the folder is missing);
  #  - the bundle is awaited (bounded) instead of crash-looping at first switch.
  launcher = pkgs.writeShellScript "swiftbar-launch" ''
    set -eu
    app=/Applications/SwiftBar.app/Contents/MacOS/SwiftBar
    dir=${lib.escapeShellArg pluginDir}

    /usr/bin/defaults write com.ameba.SwiftBar PluginDirectory -string "$dir" || true
    # Sparkle would download a bundle into /Applications and drift away from the
    # nixpkgs pin, which the next activation overwrites anyway.
    /usr/bin/defaults write com.ameba.SwiftBar SUEnableAutomaticChecks -bool false || true
    /usr/bin/defaults write com.ameba.SwiftBar SUAutomaticallyUpdate -bool false || true

    waited=0
    until [ -x "$app" ] || [ "$waited" -ge 60 ]; do
      /bin/sleep 1
      waited=$((waited + 1))
    done
    if [ ! -x "$app" ]; then
      echo "swiftbar: $app missing, the system activation has not copied it" >&2
      exit 0
    fi

    /bin/mkdir -p "$dir"
    exec "$app"
  '';
in {
  options.my.statusBar = {
    enable = lib.mkEnableOption "SwiftBar menu bar item: Claude session, DeepSeek and OpenRouter balances";

    urls = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # Tailnet first: no Pangolin hop, and tailscale0 is already a trusted
        # interface of the dashboard (full payload).
        "http://100.64.0.3:9141/api/data"
        # Public fallback: the same numbers (session titles stripped).
        "https://usage.marcpartensky.com/api/data"
      ];
      description = ''
        Usage dashboard endpoints, tried in order until one answers.
        The plugin keeps the last good payload in
        `~/.cache/hermes-swiftbar/usage.json`, so a laptop outside the tailnet
        still shows the last known numbers with a stale marker.
      '';
    };

    refresh = lib.mkOption {
      type = lib.types.strMatching "[0-9]+[smhd]?";
      default = "1m";
      description = ''
        Refresh interval of the plugin, as a SwiftBar duration suffix
        (1m, 5m, 1h). The dashboard itself samples every minute.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # The bundle lives in /Applications (copied by the system activation in
    # profiles/macos/configuration.nix) and only there: a second copy on PATH
    # would give a second instance, hence a second menu bar item.

    home.file.".config/swiftbar/plugins/${pluginName}".source = plugin;
    home.file.".config/swiftbar/urls.yaml".source = configFile;

    # Watchdog, not a supervised one-shot: marc can quit the item from its
    # menu, and the agent brings it back. home-manager's launchd module (not
    # nix-darwin's `launchd.user.agents`) always bootstraps into `gui/$UID`,
    # i.e. the Aqua session a status-bar app must own its item in; the pinned
    # home-manager has no `domain` option, do not add one.
    launchd.agents.swiftbar = {
      enable = true;
      config = {
        ProgramArguments = ["${launcher}"];
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 60;
        StandardOutPath = "/tmp/swiftbar.log";
        StandardErrorPath = "/tmp/swiftbar.err";
      };
    };
  };
}
