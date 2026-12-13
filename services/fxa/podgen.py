#!/usr/bin/env python3
"""Turn the generated FxA compose file into what k3s needs.

Upstream ships a podman-compose project; tower runs k3s as its only container
runtime, so the same stack has to become ONE pod: every service keeps the
hostnames it already uses (`mysqldb`, `redis`, `fxa-auth-server`, ...) and all
of them resolve to 127.0.0.1 through hostAliases, because the containers share
the pod network namespace exactly like they shared the compose network.

No secrets are duplicated here: the per-service environment is read from the
compose file (itself rendered at activation from sops) and written to env files
that the activation turns into Kubernetes Secrets.

Ordering is what the compose file could not express:

  - MySQL and Redis are SIDECAR init containers (initContainers with
    restartPolicy Always, GA since 1.29): they start before every other init
    container and stay up for the whole life of the pod, so the one-shot
    migrations can simply wait on their readiness probe;
  - fxa-db-migrations is a normal init container: kubelet retries it with
    backoff until it exits 0, which is exactly the loop fxa-start used to run
    by hand;
  - the profile worker needs `public/` writable before it starts, hence
    fxa-profile-worker-make-writable as an init container too.

Usage: podgen.py <docker-compose.yml> <services.json> <env-dir> <manifest-out>
  services.json is `yq -o=json '.services' <docker-compose.yml>`.
"""

import json
import os
import re
import shlex
import sys
from typing import NoReturn

COMPOSE, SERVICES_JSON, ENV_DIR, MANIFEST_OUT = sys.argv[1:5]
NAMESPACE = "fxa"
NAME = "fxa"

# Role of each compose service in the pod. Anything not listed here is a hard
# error: a new upstream service must be placed on purpose, never silently
# dropped (that is how a stack ends up half migrated).
SIDECARS = ["mysqldb", "redis"]
INITS = ["fxa-profile-worker-make-writable", "fxa-db-migrations"]
CONTAINERS = [
    "fxa-auth-server",
    "fxa-profile-static",
    "fxa-profile-worker",
    "fxa-profile-server",
    "fxa-content-server",
    "nginx",
]

# Readiness is what makes a sidecar a barrier: kubelet waits for it before
# starting the next init container.
PROBES = {
    "mysqldb": ["mysqladmin", "ping", "-h", "127.0.0.1", "--silent"],
    "redis": ["redis-cli", "ping"],
}

# Only nginx is published, on loopback: Pangolin/newt target 127.0.0.1:8181 and
# the four *.<domain> names never resolve to this host.
PORT_PUBLISH = {"nginx": {"containerPort": 80, "hostPort": 8181, "hostIP": "127.0.0.1"}}


def fail(msg) -> NoReturn:
    print(f"podgen: {msg}", file=sys.stderr)
    sys.exit(1)


with open(COMPOSE) as fh:
    compose = fh.read()
with open(SERVICES_JSON) as fh:
    services = json.load(fh)

known = set(services)
expected = set(SIDECARS) | set(INITS) | set(CONTAINERS)
if known != expected:
    fail(
        "compose services changed: missing=%s unexpected=%s"
        % (sorted(expected - known), sorted(known - expected))
    )


def env_pairs(svc):
    """compose `environment` -> list of KEY=VALUE lines, order preserved."""
    env = services[svc].get("environment") or []
    if isinstance(env, dict):
        return [f"{k}={v}" for k, v in env.items()]
    return list(env)


def env_name(svc):
    return f"{NAME}-{svc}-env"


os.makedirs(ENV_DIR, exist_ok=True)
for svc in SIDECARS + INITS + CONTAINERS:
    pairs = env_pairs(svc)
    if not pairs:
        continue
    path = os.path.join(ENV_DIR, f"{svc}.env")
    with open(path, "w") as fh:
        fh.write("\n".join(pairs) + "\n")
    os.chmod(path, 0o600)


volumes = {}


def vol_name(raw):
    """k8s wants a lowercase RFC 1123 label: no '_', no '.', no leading '-'.

    The names are derived from the bind paths (`/var/lib/fxa/_init/...`), which
    contain underscores, so they are normalised and de-duplicated here.
    """
    name = re.sub(r"[^a-z0-9-]+", "-", raw.lower()).strip("-")
    if not name:
        name = "vol"
    return name[:63]


def volume_for(svc, spec):
    """`host:container[:ro]`, a dict (tmpfs), or a named volume -> volume spec."""
    if isinstance(spec, dict):
        if spec.get("type") != "tmpfs":
            fail(f"{svc}: unsupported mount type {spec.get('type')}")
        key = vol_name(f"{svc}-{spec['target']}")
        volumes[key] = {"name": key, "emptyDir": {"medium": "Memory"}}
        return key, spec["target"], False
    parts = spec.split(":")
    if len(parts) == 3:
        src, dst, mode = parts
    elif len(parts) == 2:
        src, dst = parts
        mode = ""
    else:
        fail(f"{svc}: unsupported volume {spec}")
    if not src.startswith("/"):
        # a bind of a file the generate script copied next to the compose file
        src = os.path.join(os.path.dirname(COMPOSE), src[2:] if src.startswith("./") else src)
    key = vol_name(src)
    if key not in volumes:
        volumes[key] = {"name": key, "hostPath": {"path": src}}
    return key, dst, mode == "ro"


def container_spec(svc):
    svc_cfg = services[svc]
    name = svc
    spec = {"name": name, "image": svc_cfg["image"]}
    spec["imagePullPolicy"] = "IfNotPresent"

    command = svc_cfg.get("command")
    workdir = svc_cfg.get("working_dir")
    if isinstance(command, str):
        argv = ["/bin/sh", "-c", command]
    elif command:
        argv = list(command)
        # a compose command whose first item is `sh -c` is a shell string again
        if len(argv) == 3 and argv[0] in ("sh", "/bin/sh") and argv[1] == "-c":
            argv = ["/bin/sh", "-c", argv[2]]
    else:
        argv = None

    if argv is None:
        if workdir:
            fail(f"{svc}: working_dir without command, refusing to guess")
    elif argv[0].startswith("-"):
        # compose `command` on an image WITH an entrypoint (mysqld) is a list of
        # arguments: `command` in Kubernetes would try to exec the flag itself.
        spec["args"] = argv
    elif workdir:
        spec["command"] = ["/bin/sh", "-c",
                           "cd %s && exec %s" % (shlex.quote(workdir), " ".join(shlex.quote(a) for a in argv))]
    else:
        spec["command"] = argv

    if svc_cfg.get("user"):
        user = str(svc_cfg["user"])
        spec["securityContext"] = {"runAsUser": int(user)} if user.isdigit() else {"runAsUser": 0}

    if env_pairs(svc):
        spec["envFrom"] = [{"secretRef": {"name": env_name(svc)}}]

    mounts = []
    for vol in svc_cfg.get("volumes") or []:
        key, dst, ro = volume_for(svc, vol)
        mounts.append({"name": key, "mountPath": dst, "readOnly": ro})
    if mounts:
        spec["volumeMounts"] = mounts

    if svc in PROBES:
        probe = {"exec": {"command": PROBES[svc]}, "periodSeconds": 5, "timeoutSeconds": 3}
        spec["readinessProbe"] = probe
        spec["startupProbe"] = {"exec": {"command": PROBES[svc]}, "failureThreshold": 120, "periodSeconds": 5}
    if svc in PORT_PUBLISH:
        spec["ports"] = [PORT_PUBLISH[svc]]
    # journald-like: what the operator reads with `kubectl logs`
    spec["terminationMessagePolicy"] = "FallbackToLogsOnError"
    return spec


init_containers = []
for svc in SIDECARS:
    c = container_spec(svc)
    c["restartPolicy"] = "Always"  # sidecar: k8s >= 1.29
    init_containers.append(c)
for svc in INITS:
    init_containers.append(container_spec(svc))

pod_spec = {
        "restartPolicy": "Always",
        "enableServiceLinks": False,
        "hostAliases": [{"ip": "127.0.0.1", "hostnames": SIDECARS + INITS + CONTAINERS}],
        "initContainers": init_containers,
        "containers": [container_spec(svc) for svc in CONTAINERS],
    "volumes": list(volumes.values()),
}

# A Deployment, not a bare Pod: a bare pod that the kubelet evicts is never
# recreated. Recreate, never RollingUpdate: one pod may own the MySQL data
# directory and the loopback port.
manifest = {
    "apiVersion": "apps/v1",
    "kind": "Deployment",
    "metadata": {"name": NAME, "namespace": NAMESPACE, "labels": {"app": NAME}},
    "spec": {
        "replicas": 1,
        "strategy": {"type": "Recreate"},
        "selector": {"matchLabels": {"app": NAME}},
        "template": {
            "metadata": {"labels": {"app": NAME}},
            "spec": pod_spec,
        },
    },
}

with open(MANIFEST_OUT, "w") as fh:
    json.dump(manifest, fh, indent=2, sort_keys=True)
    fh.write("\n")
