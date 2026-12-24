{
  pkgs,
  lib,
  ...
}: {
  security.rtkit.enable = true;
  hardware.bluetooth.enable = true; # enables support for Bluetooth
  hardware.bluetooth.powerOnBoot = true; # powers up the default Bluetooth controller on boot
  # BlueZ 5.86 active son propre client mains libres des que Experimental=true. Il
  # repond aux AT a la place de WirePlumber, puis personne ne prend l'audio : le
  # noyau refuse alors chaque appel vocal entrant (mesure du 22/12/2026).
  hardware.bluetooth.disabledPlugins = [ "hfp" ];
  hardware.bluetooth.settings = {
    General = {
      # "dual" = BR/EDR + LE. LE is required for Bluetooth LE HID keyboards
      # (MX Keys channels 2/3) and for BLE sensors; it also fixes BT audio
      # dropouts, which was the original reason for "bredr".
      ControllerMode = "dual";
      Experimental = true;
      # LE Audio (BAP): enables the kernel ISO socket experimental feature
      # (BlueZ Experimental ISO socket, 6fbaf188-...).
      # Required in addition to Experimental=true, it only enables D-Bus
      # experimental interfaces. Without the ISO socket, no CIS can be
      # created and LC3/LE Audio stays unavailable even on capable hardware.
      KernelExperimental = "6fbaf188-05e0-496a-9885-d6ddfdb4e03e";
      FastConnectable = true;
      ClassicBondedOnly = false;
      # Essential for pairing with the Switch
      Class = "0x000540";
      # ControllerMode = "dual";
      # Enable = "Source,Sink,Media,Socket";
      AutoConnect = true; # Tries to connect to known devices
      # Tries to reconnect even if the device seems "off"
      ReconnectAttempts = 7;
      ReconnectIntervals = "1, 2, 4, 8, 16, 32, 64";
    };
    Policy = {
      ReconnectAttempts = 10;
      ReconnectIntervals = 4;
      AutoEnable = true;
    };
  };

  # systemd.services.bluetooth.serviceConfig.ExecStart = [
  #   ""
  #   "${pkgs.bluez}/get/bluetooth/bluetoothd --compat"
  # ];

  services.blueman.enable = true;

  # Intel Bluetooth USB adapters must never autosuspend: USB
  # autosuspend mid-connection drops BR/EDR links and wedges
  # paging in br-connection-busy (observed on tower AX200
  # 8087:0029, power/control was "auto"). Covers laptop's
  # internal Jefferson Peak (8087:0aaa) too.
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ATTRS{idVendor}=="8087", ATTRS{idProduct}=="0029|0aaa", ATTR{power/control}="on"
    SUBSYSTEM=="usb", ATTRS{idVendor}=="8087", ATTRS{idProduct}=="0029|0aaa", ATTR{power/autosuspend_delay_ms}="-1"
  '';

  services.pipewire.wireplumber.extraConfig."51-bluez" = {
    "monitor.bluez.properties" = {
      "bluez5.enable-sbc-xq" = true;
      "bluez5.enable-msbc" = true;
      "bluez5.enable-hw-volume" = true;
      # bap_sink/bap_source = LE Audio (LC3). Removed 30/07/2026 together
      # with a ControllerMode=bredr experiment, restored here: keep
      # ControllerMode=dual (never "le" alone, it would cut BR/EDR audio
      # devices), the ISO socket above is what unlocks LE Audio.
      "bluez5.roles" = ["a2dp_sink" "a2dp_source" "bap_sink" "bap_source" "hsp_hs" "hsp_ag" "hfp_hf" "hfp_ag"];
    };
  };
  systemd.user.services.mpris-proxy = {
    description = "Mpris proxy";
    after = ["network.target" "sound.target"];
    wantedBy = ["default.target"];
    serviceConfig.ExecStart = "${pkgs.bluez}/bin/mpris-proxy";
  };

  systemd.user.services.bluetooth-autoconnect = {
    description = "Force Bluetooth connection on login";
    after = ["graphical-session.target"];
    wantedBy = ["graphical-session.target"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "bt-auto" ''
        # Wait until the blueman agent is really up
        sleep 5
        # Try to connect all trusted devices
        ${pkgs.bluez}/bin/bluetoothctl devices Paired | cut -d ' ' -f 2 | while read -r mac; do
          ${pkgs.bluez}/bin/bluetoothctl connect "$mac"
        done
      '';
    };
  };
}
