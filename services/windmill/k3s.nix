{ config, lib, ... }:
# Windmill server as a k3s app, tower only.
#
# This file exists because a module imported by every host cannot name
# `services.k3sApps`: the option is declared by services/k3s-apps, which only
# the cluster hosts import (services/k3s pulls it in). `lib.mkIf` does not hide
# a definition from the option-existence check, so defining the app inside
# services/windmill/default.nix broke the evaluation of laptop, anywhere and
# deck with "The option `services.k3sApps' does not exist". Import this file
# from profiles/tower alone.
let
  cfg = config.services.windmillFleet;
  # Same values as services/windmill/default.nix: the image is pinned by the
  # shared option, and the state directory is shared with the podman worker.
  image = "ghcr.io/windmill-labs/windmill:${cfg.version}";
  stateDir = "/var/lib/windmill";
in {
  config = lib.mkIf (cfg.enable && cfg.role == "server") {
    services.k3sApps.windmill-server = {
      inherit image;
      envFiles = [config.sops.templates."windmill.env".path];
      volumes = ["${stateDir}:/tmp/windmill"];
      env =
        {
          MODE = "server";
          BASE_URL = cfg.baseUrl;
          PORT = toString cfg.port;
        }
        // lib.optionalAttrs cfg.noAuth {NO_AUTH = "true";};
      ports = [{containerPort = cfg.port;}];
      # Postgres on the host loopback, like the podman container: the pod is
      # host-networked. Ordering only, the server retries its migrations.
      after = ["windmillFleet-db.service"];
      limits.memory = "3Gi";
    };
  };
}
