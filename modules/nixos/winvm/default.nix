# Windows 11 test VM, declared instead of launched by an ad-hoc shell script.
#
# The guest is a preinstalled qcow2 (no NixOS inside), so this module only
# describes the machine: firmware, disk, memory, ports, USB passthrough and
# display. It installs one launcher (`winvm`) in the system profile and the
# udev rules that let the session user hand a USB radio to qemu without root.
#
# What lives INSIDE Windows is not described here: ./guest.nix declares it
# (autologin, admin password, OpenSSH server + authorized keys, firewall rules,
# optional Python) and renders the two commands that apply it, `winvm-provision`
# (push into the running guest) and `winvm-seed` (HERMESCFG ISO for a reinstall).
# `installMedia` below is what boots that ISO next to the Windows media.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.winvm;
  usbArgs = lib.concatMapStringsSep " " (
    d:
    "-device usb-host,bus=xhci.0,vendorid=0x${lib.removePrefix "0x" d.vendorId},productid=0x${lib.removePrefix "0x" d.productId}"
  ) cfg.usbDevices;
  tabletArgs = lib.optionalString cfg.tablet "-device usb-tablet,bus=xhci.0";
  displayArgs = if cfg.display == "gtk" then "gtk,show-cursor=on" else cfg.display;
in {
  imports = [./guest.nix];

  options.services.winvm = {
    enable = lib.mkEnableOption "the Windows 11 test VM and its launcher";

    disk = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/hermes/vms/win11.qcow2";
      description = "qcow2 holding the Windows installation.";
    };

    varsFile = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/hermes/vms/OVMF_VARS.fd";
      description = ''
        Writable copy of the OVMF variable store (holds the boot entries).
        It must stay writable by the user that runs qemu, otherwise Windows
        forgets its boot device at every start.
      '';
    };

    memory = lib.mkOption {
      type = lib.types.int;
      default = 5120;
      description = "Guest RAM in MiB.";
    };

    cpus = lib.mkOption {
      type = lib.types.int;
      default = 4;
      description = "vCPU count.";
    };

    display = lib.mkOption {
      type = lib.types.enum ["gtk" "none"];
      default = "gtk";
      description = ''
        `gtk` opens a native window in the Wayland or X11 session of the user
        that launches the VM (no VNC, no browser in between). The window always
        shows the guest cursor, so a desktop that draws no pointer is still
        navigable.
      '';
    };

    tablet = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Attach an absolute pointing device (usb-tablet). This is what makes the
        mouse work in the GTK window under a Wayland compositor: a relative PS/2
        mouse needs a pointer grab, which the compositor refuses, so the guest
        ends up with no usable cursor. With a tablet the host pointer maps 1:1
        onto the guest screen and no grab is ever requested.
      '';
    };

    sshPort = lib.mkOption {
      type = lib.types.port;
      default = 2222;
      description = "Host loopback port forwarded to the guest's sshd.";
    };

    rdpPort = lib.mkOption {
      type = lib.types.port;
      default = 3389;
      description = "Host loopback port forwarded to the guest's RDP.";
    };

    qmp = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hermes/vms/winvm-qmp.sock";
      description = ''
        QEMU monitor socket. It lives beside the disk on purpose: the
        old /tmp default raced a stale socket owned by another account,
        which the sticky bit refused to unlink and qemu exited at once.
        Created with 0777 so the hermes account can drive the guest
        display (keystrokes, screenshots) while the window belongs to
        marc's session.
      '';
    };

    usbDevices = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          vendorId = lib.mkOption {type = lib.types.str;};
          productId = lib.mkOption {type = lib.types.str;};
        };
      });
      default = [];
      example = [{vendorId = "8087"; productId = "0aaa";}];
      description = ''
        USB devices handed to the guest at boot. A Bluetooth radio listed here
        disappears from the host as soon as the VM runs, which is what makes BLE
        testing possible from inside Windows. The udev rule below tags those
        devices `uaccess`, so the logged-in user can open them for qemu.
      '';
    };

    installMedia = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule {
        options = {
          windowsIso = lib.mkOption {
            type = lib.types.path;
            description = "Windows installation media.";
          };
          seedIso = lib.mkOption {
            type = lib.types.str;
            default = "/var/lib/hermes/vms/cfg.iso";
            description = "HERMESCFG ISO written by `winvm-seed` (answer file + provision script).";
          };
        };
      });
      default = null;
      example = {windowsIso = "/var/lib/hermes/vms/win11-ent-eval.iso";};
      description = ''
        Attach the Windows media and the seed ISO, for the boot that (re)installs
        the guest. Leave null for a normal boot: the answer file wipes the disk, so
        an always-attached pair would reinstall the VM at every start.
      '';
    };

    extraQemuArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Additional qemu arguments, appended last.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.disk != null;
        message = "services.winvm.disk must point at the Windows qcow2.";
      }
    ];

    # uaccess = ACL for the user of the active seat, so no chmod is needed and
    # the grant follows the login instead of surviving as a world-writable node.
    services.udev.extraRules = lib.concatMapStringsSep "\n" (
      d: ''SUBSYSTEM=="usb", ATTR{idVendor}=="${d.vendorId}", ATTR{idProduct}=="${d.productId}", TAG+="uaccess"''
    ) cfg.usbDevices;

    environment.systemPackages = [
      (pkgs.writeShellScriptBin "winvm" ''
        set -euo pipefail

        # 0777 so the monitor socket is usable by another account than the one
        # owning the window (keystrokes and screendumps from the agent).
        umask 0000

        exec ${pkgs.qemu_kvm}/bin/qemu-system-x86_64 \
          -name winvm \
          -machine q35,accel=kvm -cpu host \
          -smp ${toString cfg.cpus},sockets=1,cores=${toString cfg.cpus},threads=1 \
          -m ${toString cfg.memory} \
          -drive if=pflash,format=raw,readonly=on,file=${pkgs.OVMF.firmware} \
          -drive if=pflash,format=raw,file=${cfg.varsFile} \
          -device ich9-ahci,id=sata0 \
          -drive file=${cfg.disk},if=none,id=disk0,format=qcow2,cache=writeback,discard=unmap \
          -device ide-hd,drive=disk0,bus=sata0.0 \
          -netdev user,id=n0,hostfwd=tcp:127.0.0.1:${toString cfg.rdpPort}-10.0.2.15:3389,hostfwd=tcp:127.0.0.1:${toString cfg.sshPort}-10.0.2.15:22 \
          -device e1000,netdev=n0 \
          ${lib.optionalString (cfg.installMedia != null) ''
            -drive file=${cfg.installMedia.windowsIso},if=none,id=cd0,media=cdrom,readonly=on \
            -device ide-cd,drive=cd0,bus=sata0.2 \
            -drive file=${cfg.installMedia.seedIso},if=none,id=cd1,media=cdrom,readonly=on \
            -device ide-cd,drive=cd1,bus=sata0.3 \
          ''}-device qemu-xhci,id=xhci \
          ${tabletArgs} \
          ${usbArgs} \
          -vga std -display ${displayArgs} \
          -rtc base=localtime,clock=host \
          -qmp unix:${cfg.qmp},server=on,wait=off \
          ${lib.escapeShellArgs cfg.extraQemuArgs}
      '')
    ];
  };
}
