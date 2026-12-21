{
  pkgs,
  lib,
  ...
}: {
  # Added 2026-12-19: the laptop winvm now takes the Intel Bluetooth radio
  # (8087:0aaa), so qemu as hermes must be able to open its USB node. The
  # module's uaccess tag only grants the seat user (marc); hermes runs the
  # headless guest. Same shape as the deck profile (13d3:3553).
  systemd.services.bt-passthrough = {
    description = "Give hermes write access to the laptop Bluetooth radio for qemu";
    wantedBy = ["multi-user.target"];
    after = ["bluetooth.service"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "bt-passthrough" ''
        set -eu
        for d in /sys/bus/usb/devices/*; do
          [ -r "$d/idVendor" ] || continue
          [ "$(cat "$d/idVendor")" = "8087" ] || continue
          [ "$(cat "$d/idProduct")" = "0aaa" ] || continue
          bus=$(cat "$d/busnum")
          num=$(cat "$d/devnum")
          ${pkgs.coreutils}/bin/chmod 0666 "/dev/bus/usb/$(printf '%03d' "$bus")/$(printf '%03d' "$num")" || true
        done
      '';
    };
  };

  services.udev.extraRules = lib.mkAfter ''
    SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0aaa", MODE="0666"
  '';
}
