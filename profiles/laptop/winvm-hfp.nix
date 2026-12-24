# `winvm-hfp open|start|stop|status` and the Windows entry of the launcher (Mod+D): the guest of services.winvm, in a window, with
# network access and its sound card wired to tower, which presents itself as a
# Bluetooth headset. The radio stays with the host: passed through to the guest
# (what `winvm` does) it loses voice packets and datap cannot work.
#
# Never together with `winvm`: both use the same disk.
# `WINVM_NET=off winvm-hfp start` cuts the network, only sound is left.
# The script comes from the datap repository (tools/winvm-hfp).
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.winvm;
in {
  # `ssh win` from this machine. The key of marc@laptop is in guest.shellUserKeys.
  programs.ssh.extraConfig = ''
    Host win
      HostName 127.0.0.1
      Port ${toString cfg.sshPort}
      User marc
  '';

  environment.systemPackages = [
    (pkgs.writeShellScriptBin "winvm-hfp" ''
      export PATH=${lib.makeBinPath (with pkgs; [qemu_kvm python3 pipewire bluez gawk])}:$PATH
      export WINVM_OVMF=${pkgs.qemu_kvm}/share/qemu
      export WINVM_DIR=${dirOf cfg.disk}
      export WINVM_SSH_PORT=${toString cfg.sshPort}
      export WINVM_HEADSET="JBL Tune Buds 3"
      export WINVM_DISPLAY="''${WINVM_DISPLAY:-window}"
      exec ${pkgs.runtimeShell} ${./winvm-hfp.sh} "$@"
    '')
    (pkgs.makeDesktopItem {
      name = "winvm-hfp";
      desktopName = "Windows";
      comment = "VM Windows 11, son relié à tower (datap)";
      exec = "winvm-hfp open";
      icon = "distributor-logo-windows";
      categories = ["System"];
      keywords = ["vm" "win" "datap"];
      actions.stop = {
        name = "Éteindre";
        exec = "winvm-hfp stop";
      };
    })
  ];
}
