# services/capi-benchmark/default.nix
# "Benchmark" sub-app of Capi (Agent Arena Pareto frontier): a static
# page + arena.json living in the Capi repo at web/public/benchmark/, served
# here on 127.0.0.1:9184 and exposed publicly WITHOUT SSO via the Pangolin
# resource `capi-benchmark` (benchmark.marcpartensky.com, services/newt).
#
# Dedicated server on purpose: pointing the public domain at the Capi dev
# loop (5173) or the shell (9130) without SSO would publish the whole
# launcher and its APIs. This unit serves only the benchmark directory,
# read live from the working tree (the Capi dev mode), so an edit to the
# page or a regenerated arena.json is public on save, no rebuild.
{config, lib, pkgs, ...}: let
  cfg = config.services.capi-benchmark;
in {
  options.services.capi-benchmark = {
    enable = lib.mkEnableOption "Capi Benchmark static page on benchmark.marcpartensky.com";
    repo = lib.mkOption {
      type = lib.types.str;
      default = "/home/marc/git/capi";
      description = "Capi working tree holding web/public/benchmark/.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 9184;
      description = "Loopback port the Pangolin (newt) target points at.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.capi-benchmark = {
      description = "Capi Benchmark sub-app (static page, public without SSO)";
      wantedBy = ["multi-user.target"];
      after = ["network.target"];
      serviceConfig = {
        # As marc, like the Capi dev loop: a DynamicUser cannot traverse
        # /home/marc (0710) down to the working tree and answers 404 to
        # everything (measured). The directory is read-only for the unit.
        User = "marc";
        Group = "users";
        ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString cfg.port}"
          + " --bind 127.0.0.1 --directory ${cfg.repo}/web/public/benchmark";
        Restart = "always";
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        # The tree is world-readable; the unit only reads the benchmark dir.
        ReadOnlyPaths = ["${cfg.repo}/web/public/benchmark"];
      };
    };
  };
}
