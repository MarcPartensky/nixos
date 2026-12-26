# Play the Steam games of any plugged drive, without installing them here.
#
# At each start of Steam, every drive that holds a `SteamLibrary` folder is
# registered as a Steam library. No game is named: whatever the drive holds
# shows up as installed. Plug the drive before starting Steam.
#
# Proton prefixes need symlinks, which exFAT, FAT and NTFS drives cannot
# store. For those drives only, `steamapps/compatdata` is replaced, inside
# Steam's own sandbox, by a folder of the home. Nothing is mounted on the host:
# the drive can be ejected as soon as Steam is closed.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.programs.steam.externalLibraries;

  register = pkgs.writers.writePython3 "steam-register-library" {
    flakeIgnore = ["E501"];
  } (builtins.readFile ./register.py);

  # Sourced by the launcher right before it calls bubblewrap.
  preBwrap = ''
    steam_external_binds=()
    shopt -s nullglob
    steam_external_libs=(${lib.concatStringsSep " " cfg.patterns})
    shopt -u nullglob
    for lib in "''${steam_external_libs[@]}"; do
      [[ -d "$lib/steamapps" && -w "$lib/steamapps" ]] || continue
      ${register} "$lib" || echo "steam: could not register $lib" >&2
      case "$(${pkgs.coreutils}/bin/stat -f -c %T "$lib")" in
        exfat|msdos|fuseblk|ntfs*)
          prefixes="''${XDG_DATA_HOME:-$HOME/.local/share}/steam-external/compatdata"
          if ${pkgs.coreutils}/bin/mkdir -p "$prefixes" "$lib/steamapps/compatdata"; then
            steam_external_binds+=(--bind "$prefixes" "$lib/steamapps/compatdata")
          fi
          ;;
      esac
    done
  '';
in {
  options.programs.steam.externalLibraries = {
    enable = lib.mkEnableOption "the Steam libraries found on plugged drives";
    patterns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [''/run/media/"$USER"/*/SteamLibrary''];
      description = "Bash globs of the library folders to look for.";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.steam.package = pkgs.steam.override {
      extraPreBwrapCmds = preBwrap;
      extraBwrapArgs = [''"''${steam_external_binds[@]}"''];
      # Laptops with an NVIDIA card in offload mode: Vulkan, hence Proton, only
      # sees that card. OpenGL, hence Steam's own window, stays on the iGPU.
      extraEnv = lib.optionalAttrs config.hardware.nvidia.prime.offload.enable {
        # (The usual __VK_LAYER_NV_optimus filter was measured to have no effect.)
        VK_DRIVER_FILES = lib.concatMapStringsSep ":" (d: "/run/${d}/share/vulkan/icd.d/nvidia_icd.json") [
          "opengl-driver"
          "opengl-driver-32"
        ];
      };
    };

    # profiles/common also installs the plain pkgs.steam: this one must win.
    environment.systemPackages = [(lib.hiPrio config.programs.steam.package)];
  };
}
