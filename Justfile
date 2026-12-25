# set dotenv-load := true
set dotenv-load
# set dotenv-path := .env

# export HOST := env_var("HOST")

run:
    just {{env('RUN')}}

# Syntax check of every tracked .nix file. Milliseconds, no eval, no build:
# catches a missing comma or paren without instantiating nixpkgs.
check:
    #!/usr/bin/env bash
    set -euo pipefail
    cd {{justfile_directory()}}
    fail=0
    n=0
    while IFS= read -r f; do
      n=$((n + 1))
      nix-instantiate --parse "$f" > /dev/null || { echo "KO  $f"; fail=1; }
    done < <(git ls-files '*.nix')
    if [ "$fail" -ne 0 ]; then echo "$n files, at least one KO"; exit 1; fi
    echo "syntax OK ($n files)"

# Purity guard (marc's policy of 13/11/2026: no impure build). A pure eval
# breaks at the first unlocked reference or at the first absolute path read
# outside the repo; this lists them. Exit 0 = clean, 1 = at least one impurity.
# Authoritative check once clean:
#   nix eval .#nixosConfigurations.<host>.config.system.build.toplevel.drvPath
pure-check:
    #!/usr/bin/env bash
    set -uo pipefail
    cd {{justfile_directory()}}
    fail=0
    say() { printf '%s\n' "$*"; }
    bad() { printf 'IMPUR  %s\n' "$*"; fail=1; }

    # Modules known to be impure but NOT imported by any host: the pure eval of
    # a host never reads them. The guard at the bottom cancels the exemption as
    # soon as one of them is imported again, so this list cannot silently rot
    # into a blind spot.
    dormant=(services/winnie/default.nix)

    # Lines whose content is not a comment, this recipe itself excluded.
    scan() {
      local re="$1"
      shift
      grep -rnE "$re" "$@" 2>/dev/null | awk -F: '{
        if ($1 == "Justfile" && $3 ~ /^[ \t]*#/) next
        if ($0 ~ /:[ \t]*#/) next
        print $0
      }'
    }
    # Drops the lines that come from a dormant module.
    live() {
      local l d keep
      while IFS= read -r l; do
        keep=1
        for d in "${dormant[@]}"; do
          case "$l" in "./$d:"*) keep=0 ;; esac
        done
        if [ "$keep" -eq 1 ]; then printf '%s\n' "$l"; fi
      done
    }
    # A getFlake reference pinned to a full 40-character rev is LOCKED, and pure
    # eval accepts it (verified: `nix eval --expr 'builtins.getFlake
    # "github:rustfs/rustfs/<rev>"'` returns in 0.07 s without --impure). Only
    # an unlocked reference is an impurity.
    while IFS= read -r l; do [ -n "$l" ] && bad "getFlake: $l"; done \
      < <(scan 'builtins\.getFlake' --include='*.nix' . | live \
          | grep -vE 'builtins\.getFlake[[:space:]]+"(github|gitlab|sourcehut):[^"]+/[0-9a-f]{40}"' || true)
    while IFS= read -r l; do
      case "$l" in *'/nix/store/'*) continue ;; esac
      [ -n "$l" ] && bad "absolute path evaluated: $l"
    done < <(scan '(callPackage|import|scopedImport|builtins\.path|builtins\.readFile|builtins\.readDir)[[:space:]]+(/[A-Za-z]|\([[:space:]]*toString[[:space:]]+/)' --include='*.nix' . | live)
    while IFS= read -r l; do [ -n "$l" ] && bad "--impure : $l"; done \
      < <(scan '(nixos-rebuild|nix)[^#]*--impur[e]' --include='Justfile' --include='*.sh' . | live)
    while IFS= read -r l; do [ -n "$l" ] && bad "implicit NIX_PATH: $l"; done \
      < <(scan '(import[[:space:]]+<|/etc/nixos)' --include='*.nix' . | live)
    # Exemption guard: an uncommented import line naming a dormant module means
    # the host now evaluates it, so its impurity is live again.
    for d in "${dormant[@]}"; do
      dir="${d%/default.nix}"
      hits="$(grep -rn --include='*.nix' -E "^[[:space:]]*[^#]*${dir}[[:space:]]*$" . 2>/dev/null | grep -v "^\./$d:" || true)"
      if [ -n "$hits" ]; then
        bad "dormant module imported again: $d"
        say "$hits"
      fi
    done
    if [ "$fail" -eq 0 ]; then say "OK: no impurity detected"; else say "--- fix these, then eval the toplevel drvPath without --impure"; fi
    exit "$fail"

# Build a SINGLE flake output (a package, a dev shell), never the NixOS
# toplevel: `just build presence` compiles one derivation. Use `just nixos`
# only to activate a configuration, which necessarily evaluates it whole.
# The build jobs go to the least loaded builder (nix-builders-pick:
# laptop or deck, never tower). Without a reachable builder we refuse (rc 96) instead
# of compiling on marc's CPU; NIXOS_ALLOW_LOCAL_BUILD=1 forces a bounded
# local fallback of 1 job / 1 core.
build name:
    #!/usr/bin/env bash
    set -euo pipefail
    args=()
    if [ -n "${NIXOS_ALLOW_LOCAL_BUILD:-}" ]; then
      echo "just build: bounded local fallback (1 job, 1 core)" >&2
      args+=(--max-jobs 1 --cores 1)
    elif command -v nix-builders-pick >/dev/null; then
      spec="$(nix-builders-pick || true)"
      if [ -z "$spec" ]; then
        echo "REFUSED: no reachable builder (laptop, deck): tower does not compile (marc policy, 25/11/2026)." >&2
        echo "Retry when a builder answers, or NIXOS_ALLOW_LOCAL_BUILD=1 just build {{name}}" >&2
        exit 96
      fi
      args+=(--builders "$spec")
      # No --max-jobs 0 here: in Nix 2.34 it also disables remote builds
      # ("local builds are disabled (max-jobs = 0)"). The picker's reachability
      # check above (rc 96) is what keeps tower from compiling.
    fi
    exec nix build --no-link --print-out-paths "${args[@]}" .#{{name}}

home:
	home-manager switch --flake .#{{env('HM')}}

nixos:
    #!/usr/bin/env bash
    # Single entry point of a tower deployment. NEVER --impure: the conf
    # evaluates in PURE mode (marc's policy, 13/11/2026).
    #
    # Fast path (09/12/2026): when services/nixos-prebuild already evaluated and
    # built THIS exact tree, activating it needs neither eval nor build:
    # `nixos-rebuild switch --store-path <system>` runs the activation alone
    # (measured: seconds instead of the 90-238 s eval). The tree is compared by
    # fingerprint (HEAD + tracked diff), the same one the service stores, so a
    # stale prebuild can never be activated.
    #
    # nixos-rebuild-gated (module modules/nixos/nixos-rebuild-gated) refuses
    # --impure AND serializes the rebuilds: it takes flock on
    # /var/lib/hermes/.hermes/state/nixos-rebuild.lock itself.
    # Do NOT put a `flock` back here: it would be the SAME file, so the
    # wrapper would wait for a lock the parent shell already holds and the switch
    # would never start (observed on 14/11/2026, two switches blocked
    # 8 minutes at `flock -w 3600 9`).
    set -uo pipefail
    cd "{{justfile_directory()}}"
    host="{{env('HOST', 'tower')}}"
    state=/var/lib/nixos-prebuild
    if [ "$host" = tower ] && command -v nixos-tree-fp >/dev/null 2>&1; then
      fp="$(nixos-tree-fp || true)"
      if [ -n "$fp" ] && [ "$fp" = "$(cat "$state/fp" 2>/dev/null || true)" ]; then
        system="$(cat "$state/system" 2>/dev/null || true)"
        # A derivation is not a built system (see the ^* comment in
        # services/nixos-prebuild): never hand one to --store-path.
        case "$system" in *.drv) system="" ;; esac
        if [ -n "$system" ] && [ -e "$system" ]; then
          printf 'nixos: %s is prebuilt for this tree, activating it without eval\n' "$system" >&2
          exec sudo nixos-rebuild-gated switch --store-path "$system"
        fi
      fi
      printf 'nixos: no prebuild for this tree, full eval then activation\n' >&2
    fi
    exec sudo nixos-rebuild-gated switch --flake .#"$host"

# Deploys a container taken out of the host conf (services/quadlets/containers.nix): renders the
# podman quadlet into /etc/containers/systemd and restarts the unit.
# No nixos-rebuild, no eval of the NixOS conf.
deploy name:
    sudo {{justfile_directory()}}/services/quadlets/render.sh {{name}} --system

# Takeover of a container still declared in the host conf: stops the NixOS
# podman-<name> unit, then starts the quadlet with the same container name.
# Run BEFORE removing the oci-containers block from the module.
deploy-takeover name:
    sudo {{justfile_directory()}}/services/quadlets/render.sh {{name}} --takeover

# Runs the single MCP server in the foreground, to test a module without
# touching the systemd daemon. The default manifest is empty: only the
# repo's hot modules are served.
mcp-host-run port="4781" manifest="/dev/null":
    #!/usr/bin/env bash
    set -euo pipefail
    cd {{justfile_directory()}}
    env=$(nix build --no-link --print-out-paths .#mcp-host-env)
    MCP_HOST_MODULES=$PWD/mcp/modules \
    MCP_HOST_MANIFEST={{manifest}} \
    MCP_HOST_PORT={{port}} \
      exec "$env/bin/python" mcp/main.py

# Deploys the MCP modules hot: copies mcp/modules to the daemon folder
# and restarts the unit. No nixos-rebuild, no eval.
mcp-deploy:
    sudo install -d -o hermes -g hermes -m 0755 /var/lib/mcp/modules
    sudo rsync -a --delete {{justfile_directory()}}/mcp/modules/ /var/lib/mcp/modules/
    sudo systemctl restart mcp-host.service
    sleep 1
    systemctl --no-pager --lines=0 status mcp-host.service || true

# microvm.nix dev VM: builds if needed then launches the VM in the terminal
# (serial console, marc autologin). The state (/nix/store overlay, qmp socket)
# lives in ~/.local/state/microvms/<name>/, delete this folder to start over
# from a blank VM. Name = key of nixosConfigurations (vms/<name>.nix), default dev.
vm name="dev":
    #!/usr/bin/env bash
    set -euo pipefail
    state="${XDG_STATE_HOME:-$HOME/.local/state}/microvms/{{name}}"
    mkdir -p "$state"
    cd "$state"
    # path: deliberate: works even if vms/<name>.nix is not yet committed
    exec nix run "path:{{justfile_directory()}}#{{name}}"

# Builds a VM's runner without launching it (prewarms, handy to see
# the build errors without a VM in the middle)
vm-build name="dev":
    nix build --no-link "path:{{justfile_directory()}}#{{name}}"

iso:
    nix build .#nixosConfigurations.{{env('HOST')}}-iso.config.system.build.isoImage > nixos.iso

mac:
    # darwin-rebuild switch --flake .#macos
    # datap: declared as path:/home/marc/git/datap (Linux) for the deck, and not in
    # flake.lock yet, so the Mac has to fetch it even though it does not use it. Point
    # it at the local clone. Never writes flake.lock.
    sudo nix --extra-experimental-features 'flakes nix-command' run nix-darwin -- switch --flake .#macos --override-input datap 'git+file://{{parent_directory(justfile_directory())}}/datap'

droid:
    # Devices live in their own flake (droid/): the root flake declares path:
    # inputs a device cannot fetch. NOD_DEVICE picks the profile (default=phone).
    nix-on-droid switch --flake 'github:MarcPartensky/nixos?dir=droid#{{env("NOD_DEVICE", "default")}}' --option tarball-ttl 0

droid-tablet:
    #!/usr/bin/env bash
    # Deploy the tablet's datap server (nod-datap) + nod-power. It is the SYSTEM
    # flake's `nixOnDroidConfigurations.tablet` (not droid/flake.nix): it needs
    # the PRIVATE `datap` input, and the system flake has `path:` inputs that
    # only resolve on tower, so it MUST be EVALUATED on tower.
    #
    # tower cannot BUILD it: datap's `snow` crate SIGSEGVs under qemu, so binfmt
    # is out, and the android `proot-termux` is not buildable off nix-on-droid's
    # cache. So the work is split -- tower evaluates, the tablet (native
    # aarch64-linux, no qemu; it already holds proot-termux and datap's deps)
    # builds and activates:
    #   1. tower evaluates the generation .drv (private inputs + datap override);
    #   2. copy the DERIVATION (not an output closure) to the tablet;
    #   3. the tablet realises it natively, then switches to it.
    #
    # RUN THIS FROM TOWER, relay UP (phone-up on the device). Reach the tablet
    # ONLY via `tabletrelay` (rack) or the app's 8023 sshd -- NEVER port 22: the
    # port-22 sshd is `tailscale serve --tcp=22`, and store paths created over it
    # get an SELinux label the Nix-on-Droid app cannot read. Override with
    # TABLET_SSH=root@... if you use the 8023 root sshd.
    #
    # Step 3 is a SWITCH: it replaces the live generation and can drop sshd if
    # the config is wrong (uid/gid, rootAuthorizedKeys -- see tablet.nix). The
    # tablet also carries feat/tablet-root-ssh + tablet-home, so COORDINATE a
    # single common switch; keep generation 11 as the known-good fallback.
    set -euo pipefail
    nixos="{{justfile_directory()}}"
    # datap source: the `datap` flake input is `path:/home/marc/git/datap`,
    # MUTABLE and NOT rev-pinned in flake.lock, so the version shipped is
    # WHATEVER working tree we point at -- not what flake.lock records. The
    # canonical clone ~/git/datap may lag (it sat at 3.0.0 while 3.2.0 lived only
    # in the ephemeral /tmp/datap). So resolve it explicitly and PRINT the
    # version; set DATAP_SRC to point elsewhere, DATAP_VERSION to require one.
    # Keep ~/git/datap itself bumped to the version you intend to ship.
    datap="${DATAP_SRC:-$(dirname "$nixos")/datap}"
    [ -d "$datap" ] || { echo "datap source not found: $datap (set DATAP_SRC)"; exit 1; }
    ver="$(sed -n 's/^version *= *"\(.*\)"/\1/p' "$datap/Cargo.toml" | head -n1)"
    echo ">> datap source: $datap (version ${ver:-unknown})"
    if [ -n "${DATAP_VERSION:-}" ] && [ "$ver" != "$DATAP_VERSION" ]; then
      echo "datap version mismatch: want $DATAP_VERSION, $datap is ${ver:-unknown}"; exit 1
    fi
    host="${TABLET_SSH:-tabletrelay}"   # tabletrelay or root@<8023>; NEVER port 22
    drv="$(nix --extra-experimental-features 'nix-command flakes' eval --impure --raw \
      "$nixos#nixOnDroidConfigurations.tablet.activationPackage.drvPath" \
      --override-input datap "path:$datap")"
    nix --extra-experimental-features 'nix-command flakes' copy --derivation --to "ssh-ng://$host" "$drv"
    out="$(ssh "$host" "nix-store --realise $drv")"
    ssh "$host" "nix-env -p /nix/var/nix/profiles/nix-on-droid --set '$out' && '$out'/activate"

install:
    nix-shell -p disko --run "disko -f .#laptop -m disko --argstr device /dev/diskname"
    nixos-install --root /mnt --flake .#laptop

ventoy disk size="32000":
    ventoy -I {{disk}} -r {{size}} -g
    sh <(curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install) --no-daemon
    disko -f .#laptop -m disko --argstr "device={{disk}}" ./hosts/disk/default.nix

