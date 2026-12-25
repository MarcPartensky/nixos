# TryNix: any nixpkgs package in a browser tab, on a Linux kernel compiled to
# WebAssembly (unkernel). Upstream https://github.com/fzakaria/trynix (MIT),
# `trynix` input of the flake.
#
#   trynix.intra.marcpartensky.com -> traefik-intra -> 127.0.0.1:9186 (nginx)
#
# Static files only: the guest runs in the visitor's browser, which downloads
# the packages from cache.nixos.org itself. tower computes nothing.
#
# Tailnet only, no Pangolin resource: the public door is upstream's own
# https://trynix.dev, and the capi tile falls back to it off the mesh.
#
# Known limit: the guest has no internet access here. Its TCP goes through the
# Wisp relay of unkernel.dev, which refuses origins other than its own list
# (measured 25/12/2026: 101 for trynix.dev, 404 for this name). Packages still
# load, the page fetches them. Settings accepts another relay.
#
# Bump: nix flake update trynix
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.trynix;

  upstream = inputs.trynix.packages.${pkgs.stdenv.hostPlatform.system}.site;

  # Upstream's tree with two changes to its pages:
  #   - no Google Analytics, which gets every boot and package name (the
  #     modules already cope without it);
  #   - no coi-serviceworker, the shim that stands in for the headers GitHub
  #     Pages cannot send. nginx sends them. In a frame (the capi tile) the
  #     browser ignores them, and the page would wait forever for the shim's
  #     reload before a boot=1 link. With no service worker in sight it boots
  #     at once, on one CPU.
  site = pkgs.runCommandLocal "trynix-site-self-hosted" {} ''
    mkdir $out
    ln -s ${upstream}/* $out/
    rm $out/bench
    mkdir $out/bench
    ln -s ${upstream}/bench/* $out/bench/
    for page in index.html bench/index.html; do
      rm $out/$page
      sed '/<!-- Google tag (gtag.js) -->/,/^ *<\/script>$/d' ${upstream}/$page > $out/$page
      if grep -q -i 'googletagmanager\|gtag(' $out/$page; then
        echo "trynix: the analytics tag of $page changed, update the sed" >&2
        exit 1
      fi
    done
    substituteInPlace $out/index.html --replace-fail \
      '<script src="coi-serviceworker.js"></script>' \
      '<script>Object.defineProperty(navigator, "serviceWorker", { value: undefined });</script>'
  '';

  # Cross-origin isolation: the guest needs it to use more than one CPU, and
  # the qemu engine to run at all. nginx drops the inherited add_header lines
  # of a location that sets its own, hence the repetition.
  isolation = ''
    add_header Cross-Origin-Opener-Policy "same-origin" always;
    add_header Cross-Origin-Embedder-Policy "require-corp" always;
  '';
in {
  options.services.trynix = {
    enable = lib.mkEnableOption "TryNix, nixpkgs packages in the browser (tailnet only)";
    port = lib.mkOption {
      type = lib.types.port;
      default = 9186;
      description = "Loopback port, the backend of `trynix` in modules/intra-hosts.nix.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.nginx.enable = true;
    services.nginx.virtualHosts."trynix.intra.marcpartensky.com" = {
      listen = [
        {
          addr = "127.0.0.1";
          port = cfg.port;
        }
      ];
      root = site;

      # index.html and assets.json name the hashes of everything else.
      locations."/".extraConfig = ''
        ${isolation}
        add_header Cache-Control "no-cache";
      '';
      # A content hash in the directory name or in the query string.
      locations."~ ^/((js|gui|certs|style)\\.|(vendor|qemu|guest)/)".extraConfig = ''
        ${isolation}
        add_header Cache-Control "public, max-age=31536000, immutable";
      '';
    };
  };
}
