# modules/nixos/vscode/default.nix
# VS Code (Microsoft build, pkgs.vscode: bin `code`) with the coding-agent
# harness extensions pre-installed system-wide, plus the two agent CLIs they
# shell out to. Installed at system level because marc's home-manager profile
# is standalone on the laptop/deck (HM=marc@laptop just home): a
# `nixos-rebuild switch` never reaches it, same reasoning as the system-wide
# Chromium and Supersonic in profiles/laptop/configuration.nix.
#
# Extensions are PINNED VSIX downloads, built with buildVscodeExtension.
# The VSIX files are NOT in the repo: two of them exceed GitHub's 100 MB
# file limit (anthropic 176 MB, openai 447 MB), so each one is a fetchurl
# to its versioned Marketplace URL, pinned by SRI hash. The build is
# reproducible: the hash is checked against the fixed output, so the
# fetched bytes are exactly the pinned ones; only the download itself
# needs the network (once, then the store keeps it). To bump one:
# update version + hash here (`nix hash file --type sha256 --sri <vsix>`
# on the new download must match).
#
#   anthropic.claude-code   2.1.356 (bundled claude binary; the system
#                           claude 2.1.325 from services/hermes stays the
#                           CLI of record, the extension needs no wiring)
#   openai.chatgpt          26.51218.42203 linux-x64 (the Codex extension;
#                           the Marketplace linux-x64 VSIX, hash-pinned.
#                           Wired to the system codex CLI via
#                           chatgpt.cliExecutable in the settings below,
#                           so the extension and `codex` in a terminal
#                           share one config.toml / one login.)
#
# Settings are seeded into ~/.config/Code/User/settings.json for marc (and
# hermes) by a tmpfiles `L+` once, on first activation only if the file
# does not exist yet... actually `L+` always replaces the link target path:
# it symlinks the whole settings.json to the store file. That is the
# declarative choice here: the harness settings are repo-owned, an edit in
# the GUI is overwritten at the next activation. Theme: Catppuccin Mocha,
# lavender accent (marc's standing theme).
{
  config,
  lib,
  pkgs,
  ...
}: let
  # One pinned VSIX -> extension derivation. `src` is a fetchurl to the
  # versioned Marketplace URL, pinned by SRI hash: the fetched bytes are
  # the pinned ones (fixed-output derivation), only the download needs
  # the network. The two big agent extensions (anthropic 176 MB,
  # openai 447 MB) cannot live in the repo: GitHub rejects files over
  # 100 MB (the repo is mirrored on GitHub, Codeberg and GitLab).
  extFromVsix = {
    publisher,
    name,
    version,
    hash,
  }:
    pkgs.vscode-utils.buildVscodeExtension {
      # buildVscodeExtension requires pname (it prefixes it itself):
      # without it the name is "vscode-extension-null" and eval dies.
      pname = "${publisher}-${name}";
      vscodeExtPublisher = publisher;
      vscodeExtName = name;
      vscodeExtUniqueId = "${publisher}.${name}";
      inherit version;
      src = pkgs.fetchurl {
        url = "https://marketplace.visualstudio.com/_apis/public/gallery/publishers/${publisher}/vsextensions/${name}/${version}/vspackage";
        inherit hash;
      };
    };

  extensions = [
    (extFromVsix {
      publisher = "Anthropic";
      name = "claude-code";
      version = "2.1.356";
      hash = "sha256-XtzI7uyixcUp9rYB6xivq583YdpNvoJj6fecDmVuBkU=";
    })
    (extFromVsix {
      publisher = "openai";
      name = "chatgpt";
      version = "26.51218.42203";
      hash = "sha256-FZykBj/ViSi1DYTU1OXCPH5gzYlPPC9WMoOhAsVX+go=";
    })
    pkgs.vscode-extensions.catppuccin.catppuccin-vsc
    pkgs.vscode-extensions.catppuccin.catppuccin-vsc-icons
    (extFromVsix {
      publisher = "EditorConfig";
      name = "EditorConfig";
      version = "0.18.2";
      hash = "sha256-y8A3D/IEvBbYSj7mgwU2/AQ1WFb6DolasGThoDz8uEo=";
    })
    (extFromVsix {
      publisher = "jnoortheen";
      name = "nix-ide";
      version = "0.5.13";
      hash = "sha256-5Jp4slwIFUmbusTZlOw8tDXLEznkVXS7bzZxmRoitY0=";
    })
    pkgs.vscode-extensions.rust-lang.rust-analyzer
  ];

  vscodeWithHarness = pkgs.vscode-with-extensions.override {
    vscodeExtensions = extensions;
  };

  # User settings seeded once per user home. Codex points at the system
  # codex CLI (pkgs.codex, installed below) instead of the binary bundled
  # in the extension, so editor and terminal share ~/.codex/config.toml.
  # nix-ide points at the system nixd (pkgs.nixd, installed below).
  harnessSettings = pkgs.writeText "vscode-user-settings.json" (builtins.toJSON {
    "workbench.colorTheme" = "Catppuccin Mocha";
    "workbench.iconTheme" = "catppuccin-mocha";
    "workbench.preferredDarkColorTheme" = "Catppuccin Mocha";
    "editor.fontFamily" = "JetBrains Mono, monospace";
    "editor.formatOnSave" = false;
    "files.eol" = "\\n";
    "chatgpt.cliExecutable" = "${pkgs.codex}/bin/codex";
    "nix.serverPath" = "${pkgs.nixd}/bin/nixd";
    "rust-analyzer.server.path" = "${pkgs.rust-analyzer}/bin/rust-analyzer";
  });
in {
  environment.systemPackages = [
    vscodeWithHarness
    pkgs.codex
    pkgs.nixd
    pkgs.rust-analyzer
  ];

  # Seed ~/.config/Code/User/settings.json for marc and hermes. `L+`
  # replaces whatever is at the path (link or file) with a symlink to the
  # store settings on every activation: the harness settings stay
  # declarative. A pre-existing real settings.json is replaced, not
  # merged; there is none on the laptop yet (no ~/.config/Code).
  # Order matters: the `d` lines for every parent must come before the
  # `L+`, owned by the user, or tmpfiles creates them as root and then
  # refuses the marc-owned parent -> root-owned child transition
  # ("Detected unsafe path transition") and skips the symlink.
  systemd.tmpfiles.rules = [
    "d /home/marc/.config/Code 0755 marc users -"
    "d /home/marc/.config/Code/User 0755 marc users -"
    "L+ /home/marc/.config/Code/User/settings.json - - - - ${harnessSettings}"
    "d /var/lib/hermes/.config/Code 0755 hermes hermes -"
    "d /var/lib/hermes/.config/Code/User 0755 hermes hermes -"
    "L+ /var/lib/hermes/.config/Code/User/settings.json - - - - ${harnessSettings}"
  ];
}
