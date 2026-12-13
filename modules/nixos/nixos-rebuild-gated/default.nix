{ config, pkgs, lib, ... }:
# NixOS root access for the hermes agent: PURE EVAL ONLY, one rebuild at a
# time, and NO compilation on tower.
#
# Why this module exists (14/11/2026): the sudo NOPASSWD rule applied to
# nixos-rebuild WITHOUT argument restriction. A non-interactive script (the cron
# watchdog atlas-redeploy.sh) could therefore pass --impure and relaunch impure
# switches, concurrent with the pure switch in progress; two simultaneous activations
# reset /etc/passwd to 600 and break the NSS lookups.
#
# Argument filtering in sudoers does not work: the `*` of a rule
# also swallows `--impure`. The only safe form is a dedicated command that
# inspects its arguments: hermes is no longer allowed to call nixos-rebuild
# directly, only this wrapper.
#
# What the wrapper guarantees:
#   - `--impure` is refused (rc 97). NixOS only evaluates in pure mode here.
#   - rebuilds are serialized by flock (wait max 1 h, rc 98 beyond that),
#     lock shared with hermes's ~/.bashrc and the deployment scripts.
#   - on tower, `--builders` is ALWAYS injected (chosen by load via
#     nix-builders-pick, cf. builders-pick.sh): the build jobs go to
#     the laptop or the deck, never to marc's CPU. Without a reachable builder the
#     switch fails (rc 96) instead of compiling locally; `--local-build` (or
#     NIXOS_ALLOW_LOCAL_BUILD=1) forces a bounded fallback of 1 job / 1 core.
#   - the rest passes as-is to nixos-rebuild (/run/current-system).
#
# Personal projects (flakes outside NixOS) keep --impure: this lock only
# covers nixos-rebuild, not `nix build --impure` on a personal project.
#
# marc keeps his direct access: he owns the machine.
let
  lock = "/var/lib/hermes/.hermes/state/nixos-rebuild.lock";

  # Chooses the remote builders by load (laptop/deck) and prints the value
  # to pass to `nix --builders`. Exposed on the PATH (systemPackages) so that the
  # Justfile `build` and the scripts also use it.
  builders-pick = pkgs.writeShellApplication {
    name = "nix-builders-pick";
    runtimeInputs = [ pkgs.openssh pkgs.coreutils pkgs.gnused pkgs.gawk ];
    text = builtins.readFile ./builders-pick.sh;
  };

  # tower is marc's interactive machine: it does not compile.
  offload = config.networking.hostName == "tower";

  # On tower, activations (switch/boot/test/dry-activate) are accepted ONLY
  # from the canonical repo. 02/12/2026: an agent session switched from a stale
  # scratch copy (cache/scratch/nixos-deploy) to avoid staged changes; the copy
  # still pointed hermes_deepseek_env at the emptied account and the default
  # model at deepseek-flash, so the switch silently reverted both (HTTP 402
  # "Insufficient Balance"). Any copy, old checkout or remote ref lags the repo
  # in ways nobody sees: refuse it (rc 95) before evaluating anything. Plain
  # `build` / `dry-build` stay allowed from anywhere (no activation). Other
  # hosts deploy from copies (/tmp/nixos-deploy), so the rule is tower-only.
  canonical = if config.networking.hostName == "tower" then "/home/marc/git/nixos" else null;

  gated = pkgs.writeShellScriptBin "nixos-rebuild-gated" ''
    set -u
    lock="''${NIXOS_REBUILD_LOCK:-${lock}}"
    allow_local=0
    if [ -n "''${NIXOS_ALLOW_LOCAL_BUILD:-}" ]; then allow_local=1; fi
    args=()
    extra=()
    for a in "$@"; do
      case "$a" in
        --impure|--impure=*)
          printf 'REFUSED: NixOS only evaluates in PURE mode (marc policy, 13/11/2026).\n' >&2
          printf 'Remove --impure: tower is pure since infra-atlas is a locked input.\n' >&2
          exit 97
          ;;
        --local-build)
          allow_local=1
          ;;
        *)
          args+=("$a")
          ;;
      esac
    done
    set -- "''${args[@]}"

    ${
      if canonical != null then
        ''
          # Activations only from the canonical repo (see `canonical` above).
          #
          # `--store-path` is the exception: in that mode nixos-rebuild
          # evaluates NOTHING and refuses to be combined with --flake, so there
          # is no flake source to compare with the canonical repo. The tree
          # soundness is then guaranteed upstream by the fingerprint check of
          # the `nixos` recipe (services/nixos-prebuild only records a system
          # path together with the fingerprint of the tree it was built from).
          # What this wrapper can still check is the SHAPE of the path: a NixOS
          # system closure of THIS host, never an arbitrary closure.
          act=""; flake=""; want_flake=0; store_path=""; want_store=0
          for a in "$@"; do
            if [ "$want_flake" = 1 ]; then flake="$a"; want_flake=0; continue; fi
            if [ "$want_store" = 1 ]; then store_path="$a"; want_store=0; continue; fi
            case "$a" in
              --store-path) want_store=1 ;;
              --store-path=*) store_path="''${a#--store-path=}" ;;
              --flake) want_flake=1 ;;
              --flake=*) flake="''${a#--flake=}" ;;
              switch|boot|test|dry-activate) act="$a" ;;
            esac
          done
          if [ -n "$act" ] && [ -n "$store_path" ]; then
            case "$store_path" in
              *.drv)
                printf 'REFUSED: --store-path %s is a derivation, not a built system.\n' \
                  "$store_path" >&2
                exit 94
                ;;
              /nix/store/*-nixos-system-${config.networking.hostName}-*) ;;
              *)
                printf 'REFUSED: --store-path %s is not a nixos-system closure of %s.\n' \
                  "$store_path" '${config.networking.hostName}' >&2
                exit 94
                ;;
            esac
            # Second condition: the path must be the one services/nixos-prebuild
            # recorded for the tree named in /var/lib/nixos-prebuild/fp. Without
            # it, --store-path would be a hole: any closure of this host would
            # pass the shape check, including one built from a stale copy.
            recorded="$(cat /var/lib/nixos-prebuild/system 2>/dev/null || true)"
            if [ "$store_path" != "$recorded" ]; then
              printf 'REFUSED: --store-path %s is not the system recorded by services/nixos-prebuild (%s).\n' \
                "$store_path" "''${recorded:-none}" >&2
              exit 93
            fi
            printf 'nixos-rebuild-gated: activating prebuilt %s (no eval)\n' "$store_path" >&2
            # nixos-rebuild-ng re-execs itself before activating, by building
            # `config.system.build.nixos-rebuild` -- from `<nixpkgs/nixos>`
            # when there is no flake, which explodes on this machine because
            # the pure policy leaves NIX_PATH empty ("file 'nixos-config' was
            # not found"). Nothing is being built here, so skip the re-exec.
            extra+=(--no-reexec)
          elif [ -n "$act" ]; then
            src="''${flake%%#*}"
            ok=1
            case "$src" in
              # No source at all and no prebuilt path: refuse, there is nothing
              # to trust (`/etc/nixos` is not this repo).
              "") ok=0 ;;
              path:*) src="''${src#path:}" ;;
              git+file://*) src="''${src#git+file://}"; src="''${src%%\?*}" ;;
              /*|.|./*|..|../*) ;;
              *) ok=0 ;;
            esac
            real=""
            if [ "$ok" = 1 ]; then
              real="$(${pkgs.coreutils}/bin/realpath -e -- "$src" 2>/dev/null || true)"
            fi
            if [ "$real" != "${canonical}" ]; then
              printf 'REFUSED: %s only from the canonical repo ${canonical}\n' "$act" >&2
              printf '(flake source: %s -> %s).\n' "''${src:-?}" "''${real:-unresolved}" >&2
              printf 'A copy or old checkout lags the repo and silently reverts secrets\n' >&2
              printf 'and settings (02/12/2026: DeepSeek key and default model reverted).\n' >&2
              printf 'Run from the repo: cd ${canonical} && HOST=%s just nixos\n' "$(${pkgs.hostname}/bin/hostname)" >&2
              exit 95
            fi
          fi
        ''
      else
        ""
    }

    ${
      if offload then
        ''
          if [ "$allow_local" = 0 ]; then
            action=""; have_builders=0; have_maxjobs=0; have_storepath=0
            for a in "$@"; do
              case "$a" in
                --store-path|--store-path=*) have_storepath=1 ;;
                --builders|--builders=*) have_builders=1 ;;
                --max-jobs|--max-jobs=*) have_maxjobs=1 ;;
                switch|boot|test|build|dry-build|dry-activate) action="$a" ;;
              esac
            done
            # Nothing is built when activating a prebuilt system path: probing
            # ssh builders would only add up to 15 s and could even refuse the
            # activation (rc 96) for a configuration that needs no builder.
            if [ -n "$action" ] && [ "$have_storepath" = 1 ]; then
              :
            elif [ -n "$action" ] && [ "$have_builders" = 0 ]; then
              # nix-builders-pick logs its probe (headroom, RAM) to stderr: we
              # let it through and only capture the spec on stdout. Store path
              # hardcoded: sudo may restrict the PATH (secure_path).
              spec="$(${builders-pick}/bin/nix-builders-pick || true)"
              if [ -n "$spec" ]; then
                printf 'nixos-rebuild-gated: builders = %s\n' "$spec" >&2
                set -- "$@" --builders "$spec"
                # Do NOT add --max-jobs 0 here. In Nix 2.34 it disables remote
                # builds too ("Cannot build ... Reason: local builds are
                # disabled (max-jobs = 0)"), so every build fails instead of
                # going to the builder. The guard against silent local compiles
                # is the reachability check below (rc 96) plus builders-first
                # scheduling: a builder that dies mid-build can still make nix
                # recompile locally, so watch the log for "building ... on".
              else
                printf 'REFUSED: no reachable builder (laptop, deck): tower does not compile\n' >&2
                printf "for the agent (marc policy, 25/11/2026). Retry when a builder\n" >&2
                printf 'answers, or force a bounded local fallback with --local-build.\n' >&2
                exit 96
              fi
            fi
          else
            printf 'nixos-rebuild-gated: --local-build: bounded local fallback (1 job, 1 core)\n' >&2
            set -- "$@" --max-jobs 1 --cores 1
          fi
        ''
      else
        ""
    }

    mkdir -p "$(dirname "$lock")" 2>/dev/null || true
    exec 9>>"$lock" || exit 99
    chmod 0666 "$lock" 2>/dev/null || true
    if ! flock -w 3600 9; then
      printf 'REFUSED: another rebuild has held %s for more than an hour.\n' "$lock" >&2
      exit 98
    fi
    exec /run/current-system/sw/bin/nixos-rebuild "$@" ''${extra[@]}
  '';
in
{
  environment.systemPackages = [ gated builders-pick ];

  security.sudo.extraRules = [
    {
      users = [ "hermes" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/nixos-rebuild-gated";
          options = [ "NOPASSWD" ];
        }
        {
          command = "/nix/store/*-nixos-rebuild-gated/bin/nixos-rebuild-gated";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];
}
