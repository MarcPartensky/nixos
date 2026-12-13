{ config, pkgs, lib, ... }:
# Asynchronous prebuild of the tower configuration: the eval AND the build of
# the current tree happen before marc asks for the switch, so `just nixos` only
# has to ACTIVATE an already built system.
#
# Why (09/12/2026): the eval is the floor of a tower rebuild. Measured on tower:
# 90 s at rest, 196 to 238 s when the memory is paged out, mono-threaded (one
# core at 80 %, 3.5 GB peak RSS). The build itself goes to the laptop/deck
# builder; the eval cannot be offloaded without evaluating on a weaker and
# busier host. Prebuilding ahead of time is the only lever that removes it from
# the critical path, because `nixos-rebuild switch --store-path <system>`
# neither evaluates nor builds.
#
# Policy compliance:
#   - PURE eval, no --impure anywhere (marc's policy of 13/11/2026);
#   - NO compilation on tower: the build goes to the laptop/deck through
#     nix-builders-pick (installed by modules/nixos/nixos-rebuild-gated), and
#     the service gives up when no builder answers;
#   - background work only: nice 19 and idle IO, and it never touches the
#     rebuild lock, so a switch neither waits for it nor blocks it;
#   - ONE attempt per tree: the fingerprint of HEAD + tracked diff is stored
#     next to the system path, so a failed or stale prebuild is neither retried
#     in a loop nor ever activated. The same fingerprint is recomputed by the
#     `nixos` recipe of the Justfile, which is what makes the fast path sound.
let
  repo = "/home/marc/git/nixos";
  host = "tower";
  state = "/var/lib/nixos-prebuild";

  # Fingerprint of everything the evaluation can see. `--flake .#tower` is a
  # git+file reference: it reads the tracked tree only, so untracked files are
  # ignored here too (same command in the `nixos` recipe).
  tree-fp = pkgs.writeShellApplication {
    name = "nixos-tree-fp";
    runtimeInputs = [ pkgs.git pkgs.coreutils ];
    text = ''
      repo=${lib.escapeShellArg repo}
      {
        git -C "$repo" rev-parse HEAD
        git -C "$repo" status --porcelain=v1 --untracked-files=no
        git -C "$repo" diff HEAD
      } | sha256sum | cut -d' ' -f1
    '';
  };
in
{
  # `just nixos` runs as marc: the helper must be on his PATH.
  environment.systemPackages = [ tree-fp ];

  systemd.services.nixos-prebuild = {
    description = "Prebuild the tower NixOS configuration (eval and build off the switch path)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
      # /var/lib/nixos-prebuild, world-readable: the recipe reads fp + system.
      StateDirectory = "nixos-prebuild";
      StateDirectoryMode = "0755";
      TimeoutStartSec = "45min";
    };
    path = [ pkgs.git pkgs.coreutils pkgs.util-linux config.nix.package pkgs.openssh tree-fp ];
    script = ''
      set -uo pipefail
      state=${state}
      repo=${repo}
      host=${host}

      say() { printf 'nixos-prebuild: %s\n' "$*"; }

      mkdir -p "$state"
      if ! fp="$(nixos-tree-fp)"; then
        say "cannot fingerprint $repo, giving up"
        exit 0
      fi

      # Already attempted for this tree, success or deterministic failure: the
      # timer must not re-evaluate the same broken tree every 2 minutes. A
      # recorded path that is a derivation is not a result (see the ^* note
      # below), so it re-runs instead of pinning a useless system.
      if [ "$fp" = "$(cat "$state/fp" 2>/dev/null || true)" ] \
        && ! grep -q '\.drv$' "$state/system" 2>/dev/null; then
        exit 0
      fi

      # No rebuild-lock probe: the lock serialises ACTIVATIONS and this job
      # never activates, so taking it would only make switches wait, and
      # skipping on a held lock starves the prebuild whenever switches queue
      # up (observed: six queued switches, zero prebuilds). One concurrent
      # eval costs ~3.5 GB and one core at nice 19, which this machine has;
      # starving costs a full eval on every single switch.

      picker=/run/current-system/sw/bin/nix-builders-pick
      if [ ! -x "$picker" ]; then
        say "no builder picker on this system, skipping (tower does not compile)"
        exit 0
      fi
      spec="$("$picker" 2>>"$state/last.log")" || spec=""
      if [ -z "$spec" ]; then
        say "no reachable builder, skipping (tower does not compile)"
        exit 0
      fi
      say "builders: $spec"

      attr="$repo#nixosConfigurations.$host.config.system.build.toplevel.drvPath"
      if ! drv="$(nice -n 19 nix eval --raw "$attr" 2>>"$state/last.log")"; then
        say "eval FAILED (see $state/last.log), not retried until the tree changes"
        rm -f "$state/system"
        printf '%s' "$fp" > "$state/fp"
        exit 1
      fi

      # `^*` is required: a bare .drv argument is already a store path, so
      # `nix build` would hand it back untouched instead of building it.
      if ! out="$(nice -n 19 nix build --no-link --print-out-paths --builders "$spec" "$drv^*" 2>>"$state/last.log")"; then
        say "build FAILED (see $state/last.log), not retried until the tree changes"
        rm -f "$state/system"
        printf '%s' "$fp" > "$state/fp"
        exit 1
      fi
      system="$(printf '%s\n' "$out" | tail -n1)"
      # Refuse to record anything that is not a built system: a derivation or
      # an empty answer here would be activated by `just nixos` as if it were
      # the system closure.
      case "$system" in
        /nix/store/*-nixos-system-"$host"-*) ;;
        *)
          say "build returned '$system', not a nixos-system path, refusing to record it"
          rm -f "$state/system"
          printf '%s' "$fp" > "$state/fp"
          exit 1
          ;;
      esac

      printf '%s' "$drv" > "$state/drv"
      printf '%s' "$system" > "$state/system"
      printf '%s' "$fp" > "$state/fp"
      say "prebuilt $system"
    '';
  };

  systemd.timers.nixos-prebuild = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      # Idle cost is one `git status` (~50 ms). A changed tree costs the eval
      # that the next switch would pay anyway, moved out of the critical path.
      OnUnitActiveSec = "2min";
      AccuracySec = "15s";
      RandomizedDelaySec = "10s";
    };
  };
}
