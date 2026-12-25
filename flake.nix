{
  description = "NixOS configuration of Marc";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Pinned for services.pipewire/wireplumber only: PW 1.6.12 + WP 0.5.21
    # create the HFP SCO nodes on a fresh SLC; the versions in the locked
    # unstable input (PW 1.6.8) and in nixos-26.05 (1.6.6) do not (and
    # 1.6.6 also breaks HFPHF NewConnection entirely). Drop once the
    # locked unstable input carries >= PW 1.6.12 / WP 0.5.21.
    pwfix.url = "github:NixOS/nixpkgs/0e38b80e89954d74990f056730ca713b6d95cdd6";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nur = {
      url = "github:nix-community/NUR";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    nix-darwin.url = "github:nix-darwin/nix-darwin/nix-darwin-26.05";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs-darwin";

    clawdbot.url = "github:clawdbot/nix-clawdbot";
    clawdbot.inputs.nixpkgs.follows = "nixpkgs";
    # hyprland.url = "github:hyprwm/Hyprland?ref=v0.50.0";
    # hy3.url = "github:outfoxxed/hy3?ref=hl0.50.0";
    # hy3.url = "github:outfoxxed/hy3";
    # hy3.inputs.hyprland.follows = "hyprland";
    # nix-search-tv.url = "github:3timeslazy/nix-search-tv";
    catppuccin.url = "github:catppuccin/nix";
    # newt.url = "github:fosrl/newt";
    claude-code.url = "github:sadjow/claude-code-nix";

    nix-flatpak.url = "github:gmodena/nix-flatpak/?ref=latest";

    niri.url = "github:sodiboo/niri-flake";
    niri.inputs.nixpkgs.follows = "nixpkgs";
    # niri 26.04 -- both the release and the one in nixos-26.05/unstable -- predates
    # the virtual keyboard/pointer rework of niri-wm/niri#4548 (merged 2026-10-13),
    # which is what makes the compositor process its own binds for keys coming from
    # a virtual keyboard (wayvnc/RFB, wtype, lan-mouse): upstream issue #403. No
    # release carries it yet (latest tag is v26.04), so niri-unstable is pinned to a
    # main commit that does (2026-12-12, includes the Smithay follow-up of 11-05).
    # Drop the pin (and go back to pkgs.niri) once a release >= 26.11 is out.
    niri.inputs.niri-unstable.url = "github:YaLTeR/niri/87b894424e1e190517690de099542679a0eddb97";

    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";

    sops.url = "github:Mic92/sops-nix";
    sops.inputs.nixpkgs.follows = "nixpkgs";

    nixvim.url = "github:nix-community/nixvim/nixos-26.05";
    # nixvim.inputs.nixpkgs.follows = "nixpkgs";

    zen-browser.url = "github:youwen5/zen-browser-flake";
    zen-browser.inputs.nixpkgs.follows = "nixpkgs";
    # Mac only: the flake above has no darwin package, this one ships the signed
    # upstream .app for aarch64-darwin. Linux hosts stay on `zen-browser`.
    # Update: `nix flake update zen-browser-darwin`.
    zen-browser-darwin = {
      url = "github:0xc000022070/zen-browser-flake";
      inputs.nixpkgs.follows = "nixpkgs-darwin";
      inputs.home-manager.follows = "home-manager";
    };

    spicetify.url = "github:Gerg-L/spicetify-nix";
    spicetify.inputs.nixpkgs.follows = "nixpkgs";

    # rycee-nurpkgs = {
    #   url = "gitlab:rycee/nur-expressions?dir=pkgs/firefox-addons";
    #   inputs.nixpkgs.follows = "nixpkgs";
    # };
    # hyprtasking = {
    #   url = "github:raybbian/hyprtasking";
    #   inputs.hyprland.follows = "hyprland";
    # };
    catppuccin-thunderbird = {
      url = "github:catppuccin/thunderbird";
      flake = false; # The repo isn't a flake; use as raw source
    };

    # Hermes skins pack (26 palettes): raw source, cf. modules/home-mac/hermes-skins.
    hermes-menagerie = {
      url = "github:ZakiChair/hermes-catppuccin";
      flake = false; # The repo isn't a flake; use as raw source
    };

    # A SPECIAL entry is created for the phone
    # nixpkgs-droid.url = "github:NixOS/nixpkgs/nixos-24.05";

    nix-on-droid = {
      url = "github:nix-community/nix-on-droid/master";
      # url = "github:nix-community/nix-on-droid/release-24.05";

      # THIS IS THE CRUCIAL LINE:
      # It is told to follow the Droid version, not the Laptop version.
      # inputs.nixpkgs.follows = "nixpkgs-droid";

      # The internal home-manager of nix-on-droid is aligned too
      # inputs.home-manager.follows = "home-manager-droid";
    };

    # A home-manager compatible with 24.05 is also defined for the phone
    # home-manager-droid = {
    #   url = "github:nix-community/home-manager/release-24.05";
    #   inputs.nixpkgs.follows = "nixpkgs-droid";
    # };

    # nixvim-droid.url = "github:nix-community/nixvim/nixos-24.05";
    # nixvim-droid.inputs.nixpkgs.follows = "nixpkgs-droid";

    # hyprland-plugins = {
    #   url = "github:hyprwm/hyprland-plugins";
    #   inputs.hyprland.follows = "hyprland";
    # };
    sopswarden = {
      url = "github:pfassina/sopswarden";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix.url = "github:ryantm/agenix";
    microvm.url = "github:astro/microvm.nix";

    # nwg-dock-hyprland-pin-nixpkgs.url = "nixpkgs/2098d845d76f8a21ae4fe12ed7c7df49098d3f15";

    # nixgl.url = "github:guibou/nixGL";
    # nixgl.inputs.nixpkgs.follows = "nixpkgs";

    backtest.url = "github:marcpartensky/backtest-cpp-py";
    backtest.inputs.nixpkgs.follows = "nixpkgs";
    portfolio-optimizer.url = "github:marcpartensky/portfolio-optimizer";
    portfolio-optimizer.inputs.nixpkgs.follows = "nixpkgs";
    option-pricer.url = "github:marcpartensky/option-pricer";
    option-pricer.inputs.nixpkgs.follows = "nixpkgs";

    # Anki MCP addon (ankimcp.ai): no follows, its python deps (mcp >= 1.27)
    # must come from the same nixpkgs as the Anki that loads it
    anki-mcp.url = "github:ankimcp/anki-mcp-server-addon";

    uv2nix.url = "github:pyproject-nix/uv2nix";
    uv2nix.inputs.nixpkgs.follows = "nixpkgs";
    pyproject-nix.url = "github:pyproject-nix/pyproject.nix";
    pyproject-nix.inputs.nixpkgs.follows = "nixpkgs";

    discord-bot.url = "github:MarcPartensky/discord-bot";

    hermes-agent.url = "github:NousResearch/hermes-agent";
    # hermes-agent.inputs.nixpkgs.follows = "github:NousResearch/hermes-agent";

    # Web chat UI (CLI parity) for hermes-agent. Community project
    # (MIT), it publishes its own flake + NixOS module. follows nixpkgs to
    # avoid evaluating a second nixpkgs: the package only does python3 +
    # pyyaml + cryptography, 26.05 is enough.
    hermes-webui = {
      url = "github:nesquena/hermes-webui";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # typer: typing + race rooms (Rust server typer-server, terminal client
    # typer-race). Standalone flake consumed from its public Codeberg repo, so
    # the system repo no longer vendors a copy and one URL resolves on tower
    # AND on macOS. follows nixpkgs to avoid evaluating a second nixpkgs; the
    # package is built with the host's pkgs (see users/mac/home.nix, and the
    # nixos module of the typer flake).
    # Bump the deployed build with: nix flake lock --update-input typer
    typer = {
      url = "git+https://codeberg.org/mazex/typer";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # mnemo: retention engine (scan of Hermes conversations, score,
    # explanation cards, sources for the podcast and the typing). Standalone
    # flake in its own repo (/home/marc/git/mnemo); the k3s pod and its image
    # come from its module. follows nixpkgs: the image is built on the laptop
    # with the host's pkgs, and no second nixpkgs is evaluated. Only tower
    # evaluates it, so an absolute path input is enough (no vendored copy).
    mnemo = {
      url = "path:/home/marc/git/mnemo";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # usage: LLM usage dashboard (usage.marcpartensky.com). Rust rewrite of the
    # Python that used to live in services/usage-dashboard/; own repo, own
    # flake, same systemd units and the same JSON contract. follows nixpkgs so
    # the package is built once, with the host's pkgs (on the laptop builder,
    # never on tower).
    usage = {
      url = "path:/home/marc/git/usage";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # capi: the shell of Marc's web apps (capi.marcpartensky.com), own repo at
    # /home/marc/git/capi. Rust backend + Svelte launcher, packaged by its
    # own module; the Android APK loads the deployed launcher first, so a
    # launcher change is a redeploy here and not a reinstall on the phone.
    # follows nixpkgs: built once on the laptop builder, never on tower.
    # Bump the deployed build with: nix flake update capi
    capi = {
      url = "path:/home/marc/git/capi";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # kube: the k3s deployment panel of tower, now an app of its own
    # (kube.marcpartensky.com) instead of a panel inside capi. Own repo at
    # /home/marc/git/kube: Rust server + Svelte front, published by its module
    # (systemd unit on tower, loopback 9153, Pangolin resource in the module).
    # follows nixpkgs: built once on the laptop builder, never on tower.
    # Bump the deployed build with: nix flake update kube
    kube = {
      url = "path:/home/marc/git/kube";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # boomers: the wealth pivot age dashboard (boomers.marcpartensky.com).
    # Own repo at /home/marc/git/boomers: static page + generated data.json
    # (Fed DFA / Census / CDC), published by its module (systemd unit on
    # tower, loopback 9172, Pangolin resource without SSO in the module).
    # Bump the deployed build with: nix flake update boomers
    boomers = {
      url = "path:/home/marc/git/boomers";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # arr: the phone-first front for Radarr (:8086) and Sonarr (:8006) of
    # tower. Own repo at /home/marc/git/arr: Rust server proxying the two
    # *arr v3 APIs (keys server-side) + static mobile front, published by
    # its module (systemd unit on tower, loopback 9163, Pangolin resource
    # in the module). The upstream UIs stay untouched for desktop work.
    # follows nixpkgs: built once on the laptop builder, never on tower.
    # Bump the deployed build with: nix flake update arr
    arr = {
      url = "path:/home/marc/git/arr";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # datap: shell/HTTP/MCP/audio chiffres par le son (modem AFSK), un seul
    # binaire client/serveur. Repo /home/marc/git/datap ; fournit
    # nixosModules.default -> services.datap (le service user `datap up`).
    datap = {
      url = "path:/home/marc/git/datap";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # tablet-home: home screen and app list of the Nix-on-Droid tablet. Kept out
    # of this public repo; own repo at /home/marc/git/tablet-home, no inputs.
    # Bump it with: nix flake update tablet-home
    tablet-home.url = "path:/home/marc/git/tablet-home";

    # mcpdoc: every MCP server of tower, documented like a swagger, as an app of
    # its own (mcpdoc.marcpartensky.com) instead of a page inside capi. Own repo
    # at /home/marc/git/mcpdoc: Rust server + Vite front, published by its module
    # (systemd unit on tower, loopback 9154, Pangolin resource with SSO).
    # follows nixpkgs: built once on the laptop builder, never on tower.
    # Bump the deployed build with: nix flake update mcpdoc
    mcpdoc = {
      url = "path:/home/marc/git/mcpdoc";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # vault-share: the page that hands one Vaultwarden item to the Hermes
    # account by moving it into an organization collection (no copy, revocable).
    # Own repo at /home/marc/git/vault-share: Rust server + static front,
    # published by its module (systemd unit on tower, loopback 9162, Pangolin
    # resource with SSO in the module).
    # follows nixpkgs: built once on a builder, never on tower.
    # Bump the deployed build with: nix flake update vault-share
    vault-share = {
      url = "path:/home/marc/git/vault-share";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # trynix: nixpkgs packages in a browser tab (services/trynix, tower). No
    # follows on purpose: with its own nixpkgs the site keeps the store path
    # upstream publishes on trynix.cachix.org; otherwise its guest kernel is
    # compiled again at every nixpkgs bump.
    # Bump the deployed build with: nix flake update trynix
    trynix.url = "github:fzakaria/trynix";

    # YouTube Music TUI clients (see modules/home/{ytm-player,yututui,yt-collate,youtube-music-cli})
    ytm-player = {
      url = "github:peternaame-boop/ytm-player";
      # v2.1.0 requires dbus-fast >= 5.0.0, absent from 26.05 (4.0.4):
      # unstable is followed, the nixpkgs the upstream flake tests against.
      inputs.nixpkgs.follows = "unstable";
    };
    yututui = {
      url = "github:Ochichan/Yututui";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    stalwart-mcp = {
      # Rust MCP server for Stalwart Mail Server (webpatser/stalwart-mcp).
      # JMAP access: read, search, real-time notifications via EventSource.
      # Pinned on main commit (no tagged release).
      url = "github:webpatser/stalwart-mcp/be2c16d5921f45395996a130a5a643c542ef2105";
      flake = false;
    };

    ankimcp = {
      url = "github:ankimcp/anki-mcp-server-addon";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    jovian.url = "github:Jovian-Experiments/Jovian-NixOS";
    # jovian.inputs.nixpkgs.follows = "nixpkgs";

    steam-config-nix = {
      url = "github:different-name/steam-config-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # 3D atlas of the infra (atlas.marcpartensky.com): separate project under
    # /var/lib/hermes/workspace/infra-atlas. Input `path:` LOCKED in
    # flake.lock instead of a `builtins.getFlake` in the tower profile: it was
    # that getFlake that made the WHOLE tower evaluation impure (pure-eval
    # policy, cf. skill nixos-pure-eval). The atlas flake has no input,
    # so nothing to follow. Consequences to know: a modification of the
    # atlas project only enters the conf after `nix flake update infra-atlas`
    # (the module evaluated remains the one from the lock, not the working tree).
    infra-atlas.url = "path:/home/marc/git/infra-atlas";
  };
  outputs = {
    self,
    nixpkgs,
    ...
  } @ inputs: {
    nixosConfigurations = {
      laptop = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = {
          inherit inputs self;
          # 2.1.325 manifest pin (same as services/hermes), NOT the locked
          # sadjow flake (2.1.283 < 2.1.314 write-block floor).
          claudeCodePkg = (import nixpkgs rec {
            system = "x86_64-linux";
            config.allowUnfree = true;
          }).claude-code.override {manifest = nixpkgs.lib.importJSON ./services/hermes/claude-code-manifest.json;};
        };
        modules = [
          ./profiles/common
          ./profiles/laptop/configuration.nix
          # ./services is tower's monolith: sops secrets of which the laptop
          # is not a recipient, so build is impossible (cf. comment in
          # services/laptop.nix). The laptop imports only what it uses.
          ./services/laptop.nix
        ];
      };

      tower = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = {inherit inputs self;};
        modules = [
          ./profiles/common
          ./profiles/tower/configuration.nix
          ./services
        ];
      };

      deck = inputs.jovian.inputs.nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = {inherit inputs self;};
        modules = [
          ./profiles/deck/configuration.nix
          # ./services
        ];
      };

      laptop-iso = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = {inherit inputs self;};
        modules = [
          ./modules/nixos/iso

          inputs.disko.nixosModules.disko
          inputs.nixvim.nixosModules.default
          inputs.sopswarden.nixosModules.default
          inputs.home-manager.nixosModules.default
          ./hosts/laptop/disko.nix
          ./hosts/laptop/hardware-configuration.nix
          ./profiles/laptop/configuration.nix
          ./services
          ./users.nix
        ];
      };

      deck-iso = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [./modules/nixos/iso ./users.nix {programs.zsh.enable = true;}];
      };

      anywhere = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = {inherit inputs self;};
        modules = [
          ./profiles/anywhere/configuration.nix
          ./users.nix
        ];
      };

      # microvm.nix dev VM (input `microvm`, see vms/): `just vm` or
      # `nix run .#dev`. Duplicate vms/dev.nix for a 2nd VM.
      dev = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        specialArgs = {inherit inputs self;};
        modules = [
          inputs.microvm.nixosModules.microvm
          ./vms/dev.nix
        ];
      };
    };

    # Nix-on-Droid: the TABLET as a datap server. It lives in THIS (system)
    # flake, not droid/flake.nix, because it needs the PRIVATE `datap` input --
    # and a flake fetches every input before evaluating any output, so a private
    # input in the public device flake would break phone/phone2's on-device
    # `just droid`. droid/flake.nix still builds a public, datap-less `tablet`
    # (relay + tailscale only); this output adds nod-datap on top of the same
    # profile + tablet identity. Built OFF-DEVICE and pushed as a closure with
    # `just droid-tablet` (datap resolved from the local clone on tower, or from
    # Gitea with tower's token via --override-input). aarch64-linux only.
    nixOnDroidConfigurations.tablet = inputs.nix-on-droid.lib.nixOnDroidConfiguration {
      pkgs = import inputs.nix-on-droid.inputs.nixpkgs {system = "aarch64-linux";};
      extraSpecialArgs = {inherit inputs;};
      modules = [
        ./profiles/nix-on-droid/configuration.nix
        ./profiles/nix-on-droid/tablet.nix
        ./profiles/nix-on-droid/datap.nix
        inputs.tablet-home.nixOnDroidModules.default
        {nod-datap.enable = true;}
      ];
    };

    # Dev VM runners, launchable directly: `nix run .#dev`.
    # Plus the in-house MCP servers (mcp/default.nix), buildable without
    # evaluating the NixOS conf: `nix build .#shlink-mcp`.
    packages.x86_64-linux =
      import ./mcp {pkgs = nixpkgs.legacyPackages.x86_64-linux;}
      // {
        dev = self.nixosConfigurations.dev.config.microvm.declaredRunner;
      }
      // {
        # Python environment of the single MCP server, for `just mcp-host-run`.
        # Exposed as a package: it replaces the `nix build --impure --expr` that
        # did a getFlake of the current flake.
        mcp-host-env = nixpkgs.legacyPackages.x86_64-linux.python3.withPackages (ps: [ps.fastmcp]);
        # hcpu: CPU per task at five granularities (Python, copy-only build):
        # `nix run .#hcpu`, `just build hcpu`. Same derivation as the one in
        # profiles/common/packages.nix.
        hcpu = nixpkgs.legacyPackages.x86_64-linux.callPackage ./services/cpu-by-task {};
        # Single-page account UI for ZITADEL (Rust): `nix build .#zitadel-account-ui`
        # without evaluating the NixOS conf.
        zitadel-account-ui = nixpkgs.legacyPackages.x86_64-linux.callPackage ./services/zitadel-account-ui/package.nix {};
        # Playerr (the "Radarr of games", upstream .NET binary): `nix build .#playerr`.
        playerr = nixpkgs.legacyPackages.x86_64-linux.callPackage ./services/playerr/package.nix {};
        # Presence service (Rust): `nix build .#presence` without evaluating the NixOS conf.
        presence = nixpkgs.legacyPackages.x86_64-linux.callPackage ./services/presence/package.nix {};
        # Sablier (Go, on-demand start / idle stop): `nix build .#sablier`.
        sablier = nixpkgs.legacyPackages.x86_64-linux.callPackage ./services/sablier/package.nix {
          go = nixpkgs.legacyPackages.x86_64-linux.go_1_27;
        };
        # marcbar (Rust/GTK4 layer-shell menu bar): `nix build .#marcbar`.
        marcbar = import ./modules/home/marcbar/package.nix {pkgs = nixpkgs.legacyPackages.x86_64-linux;};
      };

    # Containers TAKEN OUT of the host conf (services/quadlets/containers.nix), read by
    # `just deploy`. Never imported by nixosConfigurations: modifying them
    # triggers no eval of the NixOS conf.
    deploy.containers = import ./services/quadlets/containers.nix;

    # Nix-on-Droid devices are declared in their OWN flake, `droid/flake.nix`:
    #
    #   nix-on-droid -F 'github:MarcPartensky/nixos?dir=droid#tablet' switch
    #
    # They cannot live here: Nix resolves and fetches EVERY input of a flake
    # before evaluating any output, so a device installing from this flake first
    # hits the `path:` inputs (local projects), e.g.
    # `error: lock file contains a mutable lock path './projects/mnemo'`, or a
    # path that only exists on tower. `droid/` declares public git inputs only
    # and re-exports the same devices from
    # profiles/nix-on-droid/configuration.nix; keep its ports in sync with
    # nod-access (profiles/nix-on-droid/hermes-access.nix).

    homeConfigurations = {
      "marc" = inputs.home-manager.lib.homeManagerConfiguration {
        extraSpecialArgs = {inherit inputs; hostName = "tower";};
        pkgs = import nixpkgs {
          system = "x86_64-linux";
          overlays = [inputs.nur.overlays.default inputs.clawdbot.overlays.default];
        };
        modules = [./users/marc/home.nix];
      };
      # Same home as `marc`, deployed on the laptop: the agent browser
      # (modules/home/chromium-hermes) is enabled there, not on tower.
      # Deploy with `HM=marc@laptop just home`.
      "marc@laptop" = inputs.home-manager.lib.homeManagerConfiguration {
        extraSpecialArgs = {inherit inputs; hostName = "laptop";};
        pkgs = import nixpkgs {
          system = "x86_64-linux";
          overlays = [inputs.nur.overlays.default inputs.clawdbot.overlays.default];
        };
        modules = [./users/marc/home.nix];
      };
      "marc@macos" = inputs.home-manager.lib.homeManagerConfiguration {
        extraSpecialArgs = {inherit inputs;};
        pkgs = import inputs.nixpkgs-darwin {
          system = "aarch64-darwin";
          # Same two settings as darwinConfigurations."macos"
          # (profiles/macos/configuration.nix): the browser add-ons come from
          # NUR and wappalyzer is unfree.
          config.allowUnfree = true;
          overlays = [inputs.nur.overlays.default];
        };
        modules = [./users/mac/home.nix];
      };
      "marc@deck" = inputs.home-manager.lib.homeManagerConfiguration {
        extraSpecialArgs = {inherit inputs;};
        pkgs = import nixpkgs {
          system = "x86_64-linux";
          config.allowUnfree = true;
        };
        modules = [./users/deck];
      };
    };

    darwinConfigurations."macos" = inputs.nix-darwin.lib.darwinSystem {
      system = "aarch64-darwin";
      specialArgs = {
        inherit inputs self;
        # 2.1.325 manifest pin (same as services/hermes), NOT the locked
        # sadjow flake (2.1.283 < 2.1.314 write-block floor).
        claudeCodePkg = (import inputs.nixpkgs-darwin rec {
          system = "aarch64-darwin";
          config.allowUnfree = true;
        }).claude-code.override {manifest = nixpkgs.lib.importJSON ./services/hermes/claude-code-manifest.json;};
      };
      # `overlays` must be given here, not through `nixpkgs.overlays` in
      # profiles/macos/configuration.nix: passing `pkgs` to darwinSystem sets
      # `nixpkgs.pkgs`, and the nixpkgs module options are then inert. The NUR
      # overlay is what exposes `pkgs.nur.repos.rycee.firefox-addons`, used by
      # modules/home-mac/{librewolf,zen-browser}; `allowUnfree` is required for
      # wappalyzer.
      pkgs = import inputs.nixpkgs-darwin {
        system = "aarch64-darwin";
        config.allowUnfree = true;
        overlays = [inputs.nur.overlays.default];
      };
      modules = [
        ./profiles/macos/configuration.nix
        {nixpkgs.config.allowUnfree = true;}
      ];
    };
  };
}
