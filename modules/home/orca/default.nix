# Orca: IDE that runs coding agents in parallel git worktrees.
#   - Linux: ./package.nix, command `orca-ide` (plain `orca` is the GNOME
#     screen reader) and a desktop entry.
#   - macOS: the signed .app is copied to /Applications by
#     profiles/macos/configuration.nix; only the `orca` CLI is linked here.
# Version and hashes: ./release.nix.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.orca;
in {
  options.my.orca.enable = lib.mkEnableOption "Orca, the IDE for parallel coding agents";

  config = lib.mkIf cfg.enable (lib.mkMerge [
    (lib.mkIf pkgs.stdenv.isLinux {
      home.packages = [(pkgs.callPackage ./package.nix {})];
    })
    (lib.mkIf pkgs.stdenv.isDarwin {
      home.file.".local/bin/orca".source =
        config.lib.file.mkOutOfStoreSymlink "/Applications/Orca.app/Contents/Resources/bin/orca";
    })
  ]);
}
