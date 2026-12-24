{
  lib,
  config,
  pkgs,
  ...}:
let
  cfg = config.my.prismLauncher;
  dataDir = ".local/share/PrismLauncher";
  instance = "1.21.11";
in {
  options.my.prismLauncher = {
    enable = lib.mkEnableOption "Prism Launcher (Minecraft client)";
    minecraftVersion = lib.mkOption {
      type = lib.types.str;
      default = instance;
      description = "Minecraft version of the seeded instance.";
    };
    maxMemAlloc = lib.mkOption {
      type = lib.types.int;
      default = 8192;
      description = "Max RAM (MiB) handed to the game, launcher and instance.";
    };
  };

  config = lib.mkIf cfg.enable {
    # The nixpkgs wrapper ships Java 8/17/21/25 and switches at launch
    # (PRISMLAUNCHER_JAVA_PATHS), but Prism also persists the chosen Java
    # by absolute /nix/store path in prismlauncher.cfg and instance.cfg:
    # every nixpkgs update moves that path and the stale entry breaks the
    # launch. Seed once, then re-point JavaPath at the store path of the
    # pinned pkgs.jre on every activation: that path still exists (the
    # profile keeps it referenced), works for the seeded 1.21.11, and
    # Prism's AutomaticJavaSwitch picks other JVMs for other versions.
    home.packages = [pkgs.prismlauncher pkgs.jre];

    # Prism rewrites its cfg/instance.cfg/options.txt in place, so none of
    # them can be a store symlink: seed on first activation only. accounts.json
    # (Microsoft tokens), libraries/, saves/, logs/ and caches are never
    # touched, and an existing instance is kept as is (only its JavaPath is
    # re-pointed, because a stale /nix/store path is a dead launch).
    home.activation.prismLauncher = lib.hm.dag.entryAfter ["writeBoundary"] ''
      data="$HOME/${dataDir}"
      inst="$data/instances/${cfg.minecraftVersion}"
      javaPath="${pkgs.jre}/bin/java"
      javaVersion="$(${pkgs.jre}/bin/java -version 2>&1 \
        | ${pkgs.gnugrep}/bin/grep -oE 'version "[0-9]+[^"]*"' \
        | ${pkgs.gnused}/bin/sed 's/version "//; s/"//')"
      run mkdir -p "$inst/minecraft/saves" "$inst/minecraft/mods" \
        "$inst/minecraft/resourcepacks"
      if [ ! -e "$data/prismlauncher.cfg" ]; then
        run install -m 644 ${./prismlauncher.cfg} "$data/prismlauncher.cfg"
      fi
      if [ ! -e "$inst/instance.cfg" ]; then
        run install -m 644 ${./instance.cfg} "$inst/instance.cfg"
      fi
      if [ ! -e "$inst/mmc-pack.json" ]; then
        run install -m 644 ${./mmc-pack.json} "$inst/mmc-pack.json"
      fi
      if [ ! -e "$inst/minecraft/options.txt" ]; then
        run install -m 644 ${./minecraft/options.txt} "$inst/minecraft/options.txt"
      fi
      fixJava() {
        file="$1"
        [ -f "$file" ] || return 0
        if ${pkgs.gnugrep}/bin/grep -q '^JavaPath=' "$file"; then
          run ${pkgs.gnused}/bin/sed -i "s|^JavaPath=.*|JavaPath=$javaPath|" "$file"
        else
          run ${pkgs.gnused}/bin/sed -i "/^JavaArchitecture=/a JavaPath=$javaPath" "$file"
        fi
        if ${pkgs.gnugrep}/bin/grep -q '^JavaVersion=' "$file"; then
          run ${pkgs.gnused}/bin/sed -i "s|^JavaVersion=.*|JavaVersion=$javaVersion|" "$file"
        else
          run ${pkgs.gnused}/bin/sed -i "/^JavaPath=/a JavaVersion=$javaVersion" "$file"
        fi
        if ${pkgs.gnugrep}/bin/grep -q '^MaxMemAlloc=' "$file"; then
          run ${pkgs.gnused}/bin/sed -i "s|^MaxMemAlloc=.*|MaxMemAlloc=${toString cfg.maxMemAlloc}|" "$file"
        fi
      }
      fixJava "$data/prismlauncher.cfg"
      fixJava "$inst/instance.cfg"
      if ${pkgs.gnugrep}/bin/grep -q '^SelectedInstance=' "$data/prismlauncher.cfg"; then
        run ${pkgs.gnused}/bin/sed -i "s|^SelectedInstance=.*|SelectedInstance=${cfg.minecraftVersion}|" "$data/prismlauncher.cfg"
      fi
    '';

    xdg.desktopEntries.prismlauncher = {
      name = "Prism Launcher";
      genericName = "Minecraft Launcher";
      comment = "Launch the ${cfg.minecraftVersion} instance";
      exec = "${pkgs.prismlauncher}/bin/prismlauncher --launch ${cfg.minecraftVersion}";
      icon = "prismlauncher";
      categories = ["Game" "AdventureGame"];
      terminal = false;
    };
  };
}
