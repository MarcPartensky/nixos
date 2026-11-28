# Gaming and game streaming on the laptop (28/11/2026).
#
# The laptop's RTX 3060 (6 GB) renders the game and encodes the stream; the Mac
# (M3) only displays it. Sunshine runs here, Moonlight there, both over the
# tailnet, so nothing is exposed on the LAN beyond the Steam LAN transfer.
#
# The desktop session is composited by the Intel iGPU: profiles/common sets
# hardware.nvidia.prime.offload.enable and installs the `nvidia-offload`
# wrapper, so every game launched from the session must go through
# `nvidia-offload`, otherwise it silently lands on the iGPU.
{pkgs, lib, ...}: {
  # Steam: the licence follows the ACCOUNT, so the copy already owned on the
  # Deck installs here too. localNetworkGameTransfers lets the Deck serve the
  # ~60 GB over the LAN instead of re-downloading them from the internet.
  programs.steam = {
    enable = true;
    localNetworkGameTransfers.openFirewall = true;
  };

  # Sunshine, the stream host: a USER service bound to graphical-session.target,
  # so it runs inside marc's niri session and captures its outputs.
  services.sunshine = {
    enable = true;
    # niri implements no wlr-export-dmabuf: the DRM/KMS capture path is the one
    # that works here, and it needs the wrapper carrying cap_sys_admin.
    capSysAdmin = true;
    # openFirewall stays false (the module would open the ports on EVERY
    # interface): they are opened on tailscale0 only, further down.
    settings = {
      sunshine_name = "laptop";
      # The pairing PIN is typed in the web UI (47990): reachable from the Mac
      # over the tailnet, which is not "lan" for Sunshine's origin check.
      origin_web_ui_allowed = "wan";
    };
    applications.apps = [
      {
        name = "Elden Ring";
        # Absolute paths: the module forces PATH=null on the user service.
        cmd = "/run/current-system/sw/bin/nvidia-offload /run/current-system/sw/bin/steam -applaunch 1245620";
      }
      # No cmd: Sunshine captures the desktop as-is.
      {name = "Desktop";}
    ];
  };

  # Sunshine ports, tailnet only: base port 47989 plus the offsets the module
  # itself uses (TCP -5, 0, 1, 21 and UDP 9, 10, 11, 13, 21).
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [47984 47989 47990 48010];
  networking.firewall.interfaces.tailscale0.allowedUDPPorts = [47998 47999 48000 48002 48010];

  # ========================================================================
  # GPU GAME MODE
  # tts-mcp and llama-swap hold ~5 GB of the 6 GB of VRAM (measured 28/11/2026:
  # 3.3 GB for tts-mcp, 1.9 GB for llama-server): a game cannot start with them
  # running. `hermes-game-mode on` stops them, `off` brings them back. The
  # sudoers rule lets the agent flip it without a password, the same way it
  # already drives nixos-rebuild-gated.
  # ========================================================================
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "hermes-game-mode" ''
      set -eu
      case "''${1:-}" in
        on)
          exec ${pkgs.systemd}/bin/systemctl stop tts-mcp.service tts-openai.service llm-server.service
          ;;
        off)
          exec ${pkgs.systemd}/bin/systemctl start llm-server.service tts-mcp.service tts-openai.service
          ;;
        *)
          echo "usage: hermes-game-mode on|off" >&2
          exit 2
          ;;
      esac
    '')
  ];

  security.sudo.extraRules = [
    {
      users = ["hermes"];
      commands = [
        {
          command = "/run/current-system/sw/bin/hermes-game-mode";
          options = ["NOPASSWD"];
        }
      ];
    }
  ];
}
