{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.btSink;

  stateDir = "/var/lib/bt-sink";
  recDir = "${stateDir}/rec";
  # marc has no hardcoded uid: the relay derives its runtime dir via id -u
  binPath = lib.makeBinPath [pkgs.bluez pkgs.pipewire pkgs.alsa-utils pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.systemd];

  # Root part: Bluetooth identity (Class of Device + name) and relay control.
  # Called via sudo only, cf. security.sudo.extraRules further down.
  rootHelper = pkgs.writeShellScriptBin "bt-sink-root" ''
    set -u
    export PATH=${binPath}:$PATH
    ADAPTER=${cfg.adapter}
    PATH_OBJ=/org/bluez/$ADAPTER
    STATE=${stateDir}

    get_class() {
      busctl --system get-property org.bluez $PATH_OBJ org.bluez.Adapter1 Class | cut -d' ' -f2
    }
    get_alias() {
      busctl --system get-property org.bluez $PATH_OBJ org.bluez.Adapter1 Alias | cut -d'"' -f2
    }
    status() {
      echo "adapter   : $ADAPTER"
      echo "class     : 0x$(printf '%06x' "$(get_class)")  (0x240404 = earbuds/wearable headset, 0x240418 = headphones)"
      echo "name      : $(get_alias)"
      echo "discoverable : $(busctl --system get-property org.bluez $PATH_OBJ org.bluez.Adapter1 Discoverable | cut -d' ' -f2)"
      echo "mode      : $(cat "$STATE/mode" 2>/dev/null || echo play)  (play | silent | replace:<file>)"
      echo "relay     : $(systemctl is-active bt-sink-relay 2>/dev/null || true)  /  agent : $(systemctl is-active bt-sink-agent 2>/dev/null || true)  /  hfp-relay : $(systemctl is-active bt-sink-hfp-relay 2>/dev/null || true)"
      ${lib.optionalString cfg.hfpModem.enable ''
        echo "hfp-modem : $(systemctl is-active bt-sink-hfp-modem 2>/dev/null || true)  (btsh hfpip_server --backend pw, 127.0.0.1:2230)"
      ''}
      echo "hfp-mode  : $(cat "$STATE/hfp-mode" 2>/dev/null || echo play)  (play | silent | replace:<file>)"
      echo "captures  : $(find "$STATE/rec" -name '*.raw' 2>/dev/null | wc -l) file(s) in $STATE/rec"
    }

    case "''${1:-status}" in
      on)
        mkdir -p "$STATE/rec"
        if [ ! -f "$STATE/orig.class" ]; then
          get_class > "$STATE/orig.class"
          get_alias > "$STATE/orig.alias"
        fi
        # Public-address disguise (optional): if the tower sops secret
        # exists, present its address. The AX200 only accepts a public
        # address change while powered off; the mgmt index changes with
        # the address, hence -i $ADAPTER everywhere and the retry loop.
        if [ -s /run/secrets/bose_btsh_mac ]; then
          if [ ! -f "$STATE/orig.addr" ]; then
            hciconfig "$ADAPTER" 2>/dev/null | awk '/BD Address/{print $3}' > "$STATE/orig.addr" || true
          fi
          want=$(tr -d '\n' < /run/secrets/bose_btsh_mac)
          btmgmt -i "$ADAPTER" power off || true
          sleep 1
          btmgmt -i "$ADAPTER" public-addr "$want" || true
          cur=""
          for i in 1 2 3 4 5 6 7 8 9 10; do
            btmgmt -i "$ADAPTER" power on || true
            sleep 1
            cur=$(btmgmt info </dev/null 2>/dev/null | awk -v a="$ADAPTER:" '$0 ~ "^" a {f=1; next} f && /addr/ {print $2; exit}')
            [ "$cur" = "$want" ] && break
          done
          echo "address applied: $cur (want $want)"
        fi
        hciconfig "$ADAPTER" class ${cfg.class} 2>&1 | sed 's/^/hciconfig: /' || true
        sleep 1
        echo "class applied: 0x$(printf '%06x' "$(get_class)")"
        busctl --system set-property org.bluez $PATH_OBJ org.bluez.Adapter1 Alias s "${cfg.alias}"
        busctl --system set-property org.bluez $PATH_OBJ org.bluez.Adapter1 DiscoverableTimeout u 0
        busctl --system set-property org.bluez $PATH_OBJ org.bluez.Adapter1 Discoverable b true
        [ -s "$STATE/mode" ] || echo play > "$STATE/mode"
        # The direct HFP modem owns the SCO in hfpModem mode; the HFP
        # voice relay would compete for the same SCO link, so skip it.
        systemctl start bt-sink-agent bt-sink-relay bt-sink-leadv${lib.optionalString (!cfg.hfpModem.enable) " bt-sink-hfp-relay"}${lib.optionalString cfg.hfpModem.enable " bt-sink-hfp-modem"}
        # bluetoothd reverts HCI class changes to the class it loaded
        # when the adapter (re)appeared; after an address change that is
        # the firmware default, not main.conf. If our class did not
        # stick, restart bluetoothd (re-reads main.conf Class), reapply
        # and restart our units so they re-register.
        want_class=$(printf %s "${cfg.class}" | sed 's/^0x0*/0x/')
        cur_class=$(get_class | sed 's/^0x0*/0x/')
        if [ "$cur_class" != "$want_class" ]; then
          echo "class $cur_class did not stick, restarting bluetoothd..."
          systemctl restart bluetooth.service || true
          sleep 2
          hciconfig "$ADAPTER" class ${cfg.class} 2>&1 | sed 's/^/hciconfig: /' || true
          systemctl restart bt-sink-agent bt-sink-relay bt-sink-leadv${lib.optionalString (!cfg.hfpModem.enable) " bt-sink-hfp-relay"}${lib.optionalString cfg.hfpModem.enable " bt-sink-hfp-modem"} || true
          sleep 2
          busctl --system set-property org.bluez $PATH_OBJ org.bluez.Adapter1 Discoverable b true || true
        fi
        status
        ;;
      off)
        if [ -f "$STATE/orig.class" ]; then
          hciconfig "$ADAPTER" class "$(printf '0x%06x' "$(cat "$STATE/orig.class")")" || true
          busctl --system set-property org.bluez $PATH_OBJ org.bluez.Adapter1 Alias s "$(cat "$STATE/orig.alias" 2>/dev/null || echo deck)" || true
        fi
        busctl --system set-property org.bluez $PATH_OBJ org.bluez.Adapter1 Discoverable b false || true
        busctl --system set-property org.bluez $PATH_OBJ org.bluez.Adapter1 DiscoverableTimeout u 180 || true
        systemctl stop bt-sink-relay bt-sink-hfp-relay bt-sink-agent bt-sink-leadv${lib.optionalString cfg.hfpModem.enable " bt-sink-hfp-modem"} || true
        if [ -s /run/secrets/tower_bt_addr ] && [ -f "$STATE/orig.addr" ]; then
          want=$(tr -d '\n' < /run/secrets/tower_bt_addr)
          btmgmt -i "$ADAPTER" power off || true
          sleep 1
          btmgmt -i "$ADAPTER" public-addr "$want" || true
          cur=""
          for i in 1 2 3 4 5 6 7 8 9 10; do
            btmgmt -i "$ADAPTER" power on || true
            sleep 1
            cur=$(btmgmt info </dev/null 2>/dev/null | awk -v a="$ADAPTER:" '$0 ~ "^" a {f=1; next} f && /addr/ {print $2; exit}')
            [ "$cur" = "$want" ] && break
          done
          echo "address restored: $cur (want $want)"
        fi
        rm -f "$STATE/orig.class" "$STATE/orig.alias" "$STATE/orig.addr"
        status
        ;;
      mode)
        shift
        echo "''${*:-play}" > "$STATE/mode"
        echo "mode = $(cat "$STATE/mode")"
        ;;
      hfpmode)
        shift
        echo "''${*:-play}" > "$STATE/hfp-mode"
        echo "hfp-mode = $(cat "$STATE/hfp-mode")"
        ;;
      autostart)
        # Persistent presentation: the units the helper starts on demand
        # must also come up at boot and after WirePlumber restarts, or
        # the headset identity (class, alias, LE advertisement) quietly
        # reverts to the firmware defaults while the relay keeps
        # recording silence. State lives in /var/lib/bt-sink/persistent
        # so a plain `on` stays session-scoped and `off` clears it.
        shift
        case "''${1:-}" in
          on) : > "$STATE/persistent"; echo "persistent = on" ;;
          off) rm -f "$STATE/persistent"; echo "persistent = off" ;;
          *) echo "persistent = $(test -e "$STATE/persistent" && echo on || echo off)" ;;
        esac
        ;;
      status) status ;;
      *)
        echo "usage: bt-sink-root [on|off|status|mode <play|silent|replace:/path/file>|hfpmode <play|silent|replace:/path/file>]" >&2
        exit 2
        ;;
    esac
  '';

  # Relay: catches the incoming A2DP stream (bluez_input.*) and pushes it into
  # the user's default PipeWire output, copying it along the way.
  relay = pkgs.writeShellScriptBin "bt-sink-relay" ''
    set -u
    export PATH=${binPath}:$PATH
    # launched by systemd with User=marc: id -u gives 1000, and the
    # PipeWire socket of his session lives in /run/user/1000
    if [ ! -S "''${XDG_RUNTIME_DIR:-/nonexistent}/pipewire-0" ]; then
      export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    fi
    STATE=${stateDir}

    # Hardware output stage our direct ALSA playback needs, independent of
    # any PipeWire/ACP state: Master + Line Out on, sane level.
    CARDNUM=$(printf '%s' "${cfg.hardwarePlaybackDevice}" | sed -e 's/hw://' -e 's/,.*//')
    amixer -c "$CARDNUM" sset Master 70% on >/dev/null 2>&1 || true
    amixer -c "$CARDNUM" sset 'Line Out' on >/dev/null 2>&1 || true

    log() { echo "bt-sink-relay: $*"; }

    seen="init"
    while :; do
      if ! dump=$(pw-dump 2>/dev/null); then
        log "pw-dump unavailable (XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-empty})"
        sleep 5
        continue
      fi
      all=$(printf '%s' "$dump" | grep -o '"node.name": "bluez_[^"]*"' | sed -e 's/.*: "//' -e 's/"$//' | sort -u | tr '\n' ' ')
      if [ "$all" != "$seen" ]; then
        log "bluez nodes: ''${all:-none}"
        seen="$all"
      fi
      # Real SCO/A2DP nodes use underscores (bluez_input.<MAC_underscores>.0);
      # the colon-named bluez_input.<MAC:colons> is a loopback helper that
      # carries silence. Prefer the underscore nodes, A2DP sink node
      # (bluez_output.*) included, and only fall back to the loopback.
      node=$(echo "$all" | tr ' ' '\n' | grep '^bluez_input' | grep -v ':' | head -n1)
      if [ -z "$node" ]; then
        node=$(echo "$all" | tr ' ' '\n' | grep '^bluez_output' | grep -v ':' | head -n1)
      fi
      if [ -z "$node" ]; then
        node=$(echo "$all" | tr ' ' '\n' | grep '^bluez_input' | head -n1)
      fi
      if [ -z "$node" ]; then
        sleep 2
        continue
      fi

      prof=$(printf '%s' "$dump" | grep -o '"api\.bluez5\.\(codec\|profile\)": "[^"]*"' | sort -u | tr '\n' ' ')
      log "transport: ''${prof:-not exposed}"
      mode=$(cat "$STATE/mode" 2>/dev/null || echo play)
      out="$STATE/rec/$(date +%Y%m%dT%H%M%S)-a2dp-sink-48k-stereo-s16.raw"
      log "incoming stream on $node, mode=$mode, capture=$out"

      case "$mode" in
        silent)
          pw-record --target="$node" --rate 48000 --channels 2 --format s16 - | tee -a "$out" > /dev/null
          ;;
        replace:*)
          file="''${mode#replace:}"
          if [ -r "$file" ]; then
            (
              while :; do
                pw-play --rate 48000 --channels 2 --format s16 "$file" || sleep 1
                sleep 0.2
              done
            ) &
            pid=$!
            pw-record --target="$node" --rate 48000 --channels 2 --format s16 - | tee -a "$out" > /dev/null
            kill "$pid" 2>/dev/null
          else
            log "replacement file unreadable: $file, play mode"
            pw-record --target="$node" --rate 48000 --channels 2 --format s16 - | tee -a "$out" | aplay -D ${cfg.hardwarePlaybackDevice} -q -f S16_LE -r 48000 -c 2 -
          fi
          ;;
        *)
          pw-record --target="$node" --rate 48000 --channels 2 --format s16 - | tee -a "$out" | aplay -D ${cfg.hardwarePlaybackDevice} -q -f S16_LE -r 48000 -c 2 -
          ;;
      esac

      log "stream finished, $(stat -c %s "$out" 2>/dev/null || echo 0) bytes in $out"
      sleep 1
    done
  '';

  # HFP relay: duplex voice on the handsfree pair, same shape as the A2DP
  # relay above. An HFP peer is two PipeWire nodes belonging to one device:
  # bluez_output.* is the sink we speak into (our voice up the SCO uplink),
  # bluez_input.* the source we record (the gateway's voice down). Both
  # carry an hfp profile and exist only while the SCO link is open. Modes
  # live in their own state file because the replace file is 16 kHz mono,
  # where the A2DP relay's is 48 kHz stereo.
  hfpRelay = pkgs.writeShellScriptBin "bt-sink-hfp-relay" ''
    set -u
    export PATH=${binPath}:$PATH
    if [ ! -S "''${XDG_RUNTIME_DIR:-/nonexistent}/pipewire-0" ]; then
      export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    fi
    STATE=${stateDir}

    log() { echo "bt-sink-hfp-relay: $*"; }

    while :; do
      if ! dump=$(pw-dump 2>/dev/null); then
        log "pw-dump unavailable (XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-empty})"
        sleep 5
        continue
      fi
      # An hfp profile in the graph plus an input/output sibling pair is
      # the handsfree device; A2DP-only peers have no input sibling.
      if ! printf '%s' "$dump" | grep -q '"api\.bluez5\.profile": "hfp'; then
        sleep 2
        continue
      fi
      node_in=$(printf '%s' "$dump" | grep -o '"node.name": "bluez_input[^"]*"' | sed -e 's/.*: "//' -e 's/"$//' | grep -v ':' | head -n1)
      if [ -z "$node_in" ]; then
        node_in=$(printf '%s' "$dump" | grep -o '"node.name": "bluez_input[^"]*"' | sed -e 's/.*: "//' -e 's/"$//' | head -n1)
      fi
      if [ -z "$node_in" ]; then
        sleep 2
        continue
      fi
      node_out=$(printf '%s' "$node_in" | sed 's/^bluez_input/bluez_output/')
      if ! printf '%s' "$dump" | grep -q "\"node.name\": \"$node_out\""; then
        log "hfp source $node_in without its sink sibling, waiting"
        sleep 2
        continue
      fi

      mode=$(cat "$STATE/hfp-mode" 2>/dev/null || echo play)
      stamp=$(date +%Y%m%dT%H%M%S)
      in_out="$STATE/rec/$stamp-hfp-in-16k-mono-s16.raw"
      mic_out="$STATE/rec/$stamp-hfp-mic-16k-mono-s16.raw"
      log "call on in=$node_in out=$node_out mode=$mode captures=$in_out $mic_out"

      pids=""
      # Downlink: record every call, and in play mode push it to the
      # user's default output (the speakers). A second pw-record on the
      # same source is a second listener, PipeWire allows it.
      pw-record --target="$node_in" --rate 16000 --channels 1 --format s16 "$in_out" &
      pids="$pids $!"
      case "$mode" in
        play)
          pw-record --target="$node_in" --rate 16000 --channels 1 --format s16 - \
            | pw-play --rate 16000 --channels 1 --format s16 - &
          pids="$pids $!"
          pw-record --rate 16000 --channels 1 --format s16 - \
            | tee -a "$mic_out" \
            | pw-play --target="$node_out" --rate 16000 --channels 1 --format s16 - &
          pids="$pids $!"
          ;;
        silent)
          pw-record --rate 16000 --channels 1 --format s16 "$mic_out" &
          pids="$pids $!"
          ;;
        replace:*)
          file="''${mode#replace:}"
          if [ -r "$file" ]; then
            (
              while :; do
                pw-play --rate 16000 --channels 1 --format s16 "$file" || sleep 1
                sleep 0.2
              done
            ) | pw-play --target="$node_out" --rate 16000 --channels 1 --format s16 - &
            pids="$pids $!"
          else
            log "replacement file unreadable: $file, uplink stays silent"
            pw-play --target="$node_out" --rate 16000 --channels 1 --format s16 /dev/zero &
            pids="$pids $!"
          fi
          ;;
        *)
          log "unknown hfp-mode $mode, uplink stays silent"
          pw-play --target="$node_out" --rate 16000 --channels 1 --format s16 /dev/zero &
          pids="$pids $!"
          ;;
      esac

      # The first pipeline to end means the SCO link closed (or a node
      # vanished): stop the rest and re-scan for the next call.
      wait -n $pids 2>/dev/null || sleep 2
      kill $pids 2>/dev/null
      wait $pids 2>/dev/null
      log "call finished, in=$(stat -c %s "$in_out" 2>/dev/null || echo 0) mic=$(stat -c %s "$mic_out" 2>/dev/null || echo 0) bytes"
      sleep 1
    done
  '';

  # User command (marc): no direct root, everything goes through the helper.
  cli = pkgs.writeShellScriptBin "bt-sink" ''
    set -u
    export PATH=${binPath}:$PATH
    R=${rootHelper}/bin/bt-sink-root
    SUDO=/run/wrappers/bin/sudo
    STATE=${stateDir}

    case "''${1:-status}" in
      on|off)
        "$SUDO" -n "$R" "$1"
        ;;
      mode)
        shift
        "$SUDO" -n "$R" mode "$*"
        ;;
      hfp-mode)
        shift
        "$SUDO" -n "$R" hfpmode "$*"
        ;;
      autostart)
        shift
        "$SUDO" -n "$R" autostart "$*"
        ;;
      status)
        "$R" status
        ;;
      play)
        f=$(ls -t "$STATE"/rec/*.raw 2>/dev/null | head -n1)
        if [ -z "''${f:-}" ]; then
          echo "no capture in $STATE/rec" >&2
          exit 1
        fi
        echo "playing $f"
        pw-play --rate 48000 --channels 2 --format s16 "$f"
        ;;
      list|ls)
        ls -lht "$STATE"/rec 2>/dev/null | head -n 20
        ;;
      *)
        cat >&2 <<'EOF'
    usage: bt-sink <command>

      on                       becomes a fake Bluetooth headset (name + headset class,
                               discoverable, audio relay started)
      off                      restores the original class and name
      status                   current state
      mode play                the received stream plays through the speakers (default)
      mode silent              the stream is only recorded
      mode replace:/path.raw   the received stream is recorded, and it is this file
                               that plays through the speakers
      hfp-mode play            call audio plays on the speakers, the local mic
                               goes up the SCO uplink (default)
      hfp-mode silent          the call is only recorded, nothing is sent back
      hfp-mode replace:/path.raw
                               the call is recorded, this 16 kHz mono file is
                               sent up the SCO uplink instead of the mic
      autostart on             keep the headset presentation across reboots
      autostart off            drop the persistent presentation (next `off`)
      list                     available captures
      play                     replays the last capture
    EOF
        exit 2
        ;;
    esac
  '';
in {
  options.services.btSink = {
    enable = lib.mkEnableOption "fake Bluetooth headset (A2DP receiver, HFP duplex voice relay)";
    user = lib.mkOption {
      type = lib.types.str;
      default = "marc";
      description = "User whose PipeWire session receives the sound.";
    };
    adapter = lib.mkOption {
      type = lib.types.str;
      default = "hci0";
    };
    alias = lib.mkOption {
      type = lib.types.str;
      default = "AirPods Pro";
      description = "Name announced during the disguise.";
    };
    class = lib.mkOption {
      type = lib.types.str;
      default = "0x240404";
      description = "Class of Device (0x240404 earbuds/wearable headset, 0x240418 headphones).";
    };
    hardwarePlaybackDevice = lib.mkOption {
      type = lib.types.str;
      default = "hw:1,0";
      description = "ALSA device the relay plays captured streams to directly, bypassing PipeWire sinks (WirePlumber/ACP route muting on the analog card made the default sink unusable).";
    };
    hfpModem = {
      enable = lib.mkEnableOption "btsh hfpip modem (SCO voice feeds the btsh hub instead of the speakers)";
    };
    autostart = lib.mkEnableOption "persistent headset presentation at boot (opt-in until `bt-sink autostart on` creates the state marker)";
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [cli rootHelper];

    systemd.tmpfiles.rules = [
      "d ${stateDir} 0755 root root -"
      "d ${recDir} 0755 ${cfg.user} users -"
      "f ${stateDir}/mode 0664 root ${cfg.user} -"
      "f ${stateDir}/hfp-mode 0664 root ${cfg.user} -"
    ];

    systemd.services.bt-sink-relay = {
      description = "A2DP sink relay (incoming Bluetooth audio to the speakers + capture)";
      after = ["bluetooth.service"];
      # Started on demand by `bt-sink on`, or at boot when btSink.autostart
      # is set and the persistent marker exists (condition below).
      wantedBy = lib.optional cfg.autostart "multi-user.target";
      unitConfig = lib.optionalAttrs cfg.autostart {
        ConditionPathExists = "${stateDir}/persistent";
      };
      serviceConfig = {
        User = cfg.user;
        ExecStart = "${relay}/bin/bt-sink-relay";
        Restart = "always";
        RestartSec = 3;
      };
    };

    systemd.services.bt-sink-hfp-relay = {
      description = "HFP voice relay (duplex SCO call: speakers + mic + capture, 16 kHz mono)";
      after = ["bluetooth.service"];
      # Started on demand by `bt-sink on`, or at boot in autostart mode
      # (only when the modem is disabled: the modem owns the SCO then).
      wantedBy = lib.optional (cfg.autostart && !cfg.hfpModem.enable) "multi-user.target";
      unitConfig = lib.optionalAttrs cfg.autostart {
        ConditionPathExists = "${stateDir}/persistent";
      };
      serviceConfig = {
        User = cfg.user;
        ExecStart = "${hfpRelay}/bin/bt-sink-hfp-relay";
        Restart = "always";
        RestartSec = 3;
      };
    };

    # Interaction-free pairing agent (Just Works): without a registered agent,
    # bluetoothd refuses a pairing initiated by the phone.
    systemd.services.bt-sink-agent = {
      description = "Bluetooth pairing agent for bt-sink (NoInputNoOutput)";
      after = ["bluetooth.service"];
      wantedBy = lib.optional cfg.autostart "multi-user.target";
      unitConfig = lib.optionalAttrs cfg.autostart {
        ConditionPathExists = "${stateDir}/persistent";
      };
      serviceConfig = {
        # bluetoothd reloads the firmware class whenever the adapter
        # (re)appears; re-assert ours on every agent start (root via
        # the systemd '+' prefix, hciconfig needs CAP_NET_ADMIN).
        ExecStartPre = "+${lib.getBin pkgs.bluez}/bin/hciconfig ${cfg.adapter} class ${cfg.class}";
        ExecStart = "${pkgs.bluez-tools}/bin/bt-agent --capability=NoInputNoOutput";
        Restart = "always";
        RestartSec = 3;
      };
    };

    # btsh hfpip modem: the SCO voice link becomes the btsh data pipe
    # (the phone runs the hfp transport against this server). Takes
    # over the SCO nodes from bt-sink-hfp-relay: keep hfpmode silent.
    systemd.services.bt-sink-hfp-modem = lib.mkIf cfg.hfpModem.enable {
      description = "btsh hfpip modem (HFP SCO voice to btsh hub data link)";
      after = ["bluetooth.service"];
      # Started on demand by `bt-sink on`, or at boot in autostart mode.
      wantedBy = lib.optional cfg.autostart "multi-user.target";
      unitConfig = lib.optionalAttrs cfg.autostart {
        ConditionPathExists = "${stateDir}/persistent";
      };
      serviceConfig = {
        User = cfg.user;
        ExecStart = "${
          pkgs.writeShellScriptBin "bt-sink-hfp-modem" ''
            export PATH=${binPath}
            export PYTHONPATH=/home/marc/git/btsh/client
            exec ${pkgs.python3}/bin/python3 -m btsh.hfpip_server \
              --backend direct --peer B0:A4:60:8B:38:F4 --no-pair \
              --listen 127.0.0.1:2230 \
              --target-host 127.0.0.1 --target-port 22
          ''
        }/bin/bt-sink-hfp-modem";
        Restart = "on-failure";
        RestartSec = 3;
      };
    };

    # Named LE advertisement (earbud appearance): the macOS nearby
    # scan only lists LE advertisers carrying a name, so BR inquiry
    # alone never surfaces the disguise there. The Mac's old
    # "tower" entry points at the factory address and stays dead.
    systemd.services.bt-sink-leadv = {
      description = "LE advertisement for bt-sink disguise (named peripheral, earbud appearance)";
      after = ["bluetooth.service"];
      # Started on demand by `bt-sink on`, or at boot in autostart mode.
      wantedBy = lib.optional cfg.autostart "multi-user.target";
      unitConfig = lib.optionalAttrs cfg.autostart {
        ConditionPathExists = "${stateDir}/persistent";
      };
      serviceConfig = {
        ExecStartPre = [ "${lib.getBin pkgs.bluez}/bin/btmgmt appearance 0x0941"
        # Kernel advertising instance: complete local name embedded
        # in the advertising data (flags + name AD structures), the
        # appearance rides in the scan response (-a). The D-Bus
        # LEAdvertisement1 route was dropped: bluetoothd rejects our
        # property set ("Failed to parse advertisement") and the
        # synchronous registration deadlocks before the main loop.
          "${pkgs.writeShellScript "bt-sink-leadv-add" ''
          name="${cfg.alias}"
          name_hex=$(printf %s "$name" | od -An -tx1 | tr -d ' \n' | tr 'a-f' 'A-F')
          len_hex=$(printf '%02X' "$(printf %s "$name" | wc -c)")
          lenplus=$((0x$len_hex + 1))
          len_hex=$(printf '%02X' "$lenplus")
          exec ${lib.getBin pkgs.bluez}/bin/btmgmt add-adv -c -d "020106''${len_hex}09''${name_hex}" -a 1
        ''}" ];
        ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        ExecStop = "-${lib.getBin pkgs.bluez}/bin/btmgmt rm-adv 1";
        Restart = "always";
        RestartSec = 3;
      };
    };

    security.sudo.extraRules = [
      {
        users = [cfg.user "hermes"];
        commands = [
          {
            command = "${rootHelper}/bin/bt-sink-root";
            options = ["NOPASSWD"];
          }
        ];
      }
    ];
  };
}
