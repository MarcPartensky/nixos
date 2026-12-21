# services/btsh-bose-hub/default.nix
# btsh hub served by tower itself, under a Bose Bluetooth identity.
#
# tower's controller (Intel AX200) refuses any public-address change
# while powered (mgmt Set Public Address answers 0x0b Rejected,
# bdaddr does not know the Intel manufacturer), but accepts it while
# powered off. The hub unit therefore powers the controller down,
# sets the public address from secrets/bose-btsh.yml, and powers it
# back on: while the hub runs, tower presents the Bose address
# (completely distinct from its factory address, kept in sops and
# restored on stop), discoverable and pairable by any device.
#
# The hub process is the btsh client in hub mode (client/btsh, GATT
# server in ble_server.py) registering its application and
# advertisement on hci0 through BlueZ. Any btsh client can then
# connect to it like it connects to the Android hub.
{
  pkgs,
  ...
}: let
  pythonEnv = pkgs.python3.withPackages (p: with p; [
    bleak
    cryptography
    dbus-python
    pygobject3
  ]);

  startScript = pkgs.writeShellScriptBin "btsh-bose-hub-start" ''
    set -u
    mac=$(tr -d '\n' < /run/secrets/bose_btsh_mac)
    name=$(tr -d '\n' < /run/secrets/bose_btsh_name)
    # Offline address change (see header): power off, set public
    # address, power on. The kernel re-enumerates the index when the
    # address changes, so the first power-on can answer Invalid
    # Index; retry until btmgmt reports the Bose address.
    ${pkgs.bluez}/bin/btmgmt power off || true
    ${pkgs.bluez}/bin/btmgmt public-addr "$mac" || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      ${pkgs.bluez}/bin/btmgmt power on || true
      sleep 1
      cur=""
      while read -r key value _rest; do
        if [ "$key" = "addr" ]; then cur="$value"; break; fi
      done <<EOF
    $(${pkgs.bluez}/bin/btmgmt info </dev/null 2>/dev/null)
    EOF
      [ "$cur" = "$mac" ] && break
    done
    export PYTHONPATH=/home/marc/git/btsh/client
    export BTSH_BLE_ADAPTER=hci0
    exec ${pythonEnv}/bin/python3 -m btsh hub \
      --transport ble \
      --ble-name "$name" \
      --identity /var/lib/btsh-bose-hub/identity
  '';

  stopScript = pkgs.writeShellScriptBin "btsh-bose-hub-stop" ''
    # Restore the factory public address (archived in sops), same
    # offline sequence as the start script.
    orig=$(tr -d '\n' < /run/secrets/tower_bt_addr)
    ${pkgs.bluez}/bin/btmgmt power off || true
    ${pkgs.bluez}/bin/btmgmt public-addr "$orig" || true
    ${pkgs.bluez}/bin/btmgmt power on || true
  '';
in {
  # The Bose identity (address + advertised name) and the factory
  # address of the controller, archived next to it. Root-only: the
  # hub unit runs as root (btmgmt + system D-Bus).
  sops.secrets.bose_btsh_mac = {
    key = "bose_btsh_mac";
    sopsFile = ../../secrets/bose-btsh.yml;
  };
  sops.secrets.bose_btsh_name = {
    key = "bose_btsh_name";
    sopsFile = ../../secrets/bose-btsh.yml;
  };
  sops.secrets.tower_bt_addr = {
    key = "tower_bt_addr";
    sopsFile = ../../secrets/bose-btsh.yml;
  };

  systemd.services.btsh-bose-hub = {
    description = "btsh BLE hub under the Bose identity";
    after = ["bluetooth.service"];
    wants = ["bluetooth.service"];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${startScript}/bin/btsh-bose-hub-start";
      ExecStopPost = "${stopScript}/bin/btsh-bose-hub-stop";
      StateDirectory = "btsh-bose-hub";
      Restart = "on-failure";
      RestartSec = 5;
    };
    wantedBy = ["multi-user.target"];
  };
}
