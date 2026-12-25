"""Open ZITADEL projects to every active account, or put them behind their role again.

Usage, on tower: python3 open_projects.py [--open | --close] [PROJECT_ID...]

Without --open or --close it only reads. Without ids it takes the basic apps.
Everybody gets the basic apps, people who sign up by themselves included: the
ways to do so are listed, not refused. Nobody's roles are touched, so --close brings back exactly the previous situation.
"""

import json
import subprocess
import sys
import urllib.error
import urllib.request

ZITADEL = "https://auth.marcpartensky.com"
BASIC = {
    "401662258221941036": "jellyfin",
    "401835224507351340": "event",
    "403892945939333420": "rentscout",
    "399205276126806316": "wiki (docs-compare)",
}
KEPT = ["name", "projectRoleAssertion", "hasProjectCheck", "privateLabelingSetting"]


def call(token, method, path, body=None):
    request = urllib.request.Request(
        ZITADEL + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Authorization": "Bearer " + token,
            "Content-Type": "application/json",
            "User-Agent": "basic-profile",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as answer:
            return json.loads(answer.read() or b"{}")
    except urllib.error.HTTPError as error:
        detail = error.read().decode(errors="replace")[:200]
        raise RuntimeError(f"{method} {path}: {error.code} {detail}") from None


def ways_to_register(token):
    """Every way somebody can get an account without Marc, for information."""
    ways = []
    for level in ("management", "admin"):  # the organization, then the instance
        try:
            policy = call(token, "GET", f"/{level}/v1/policies/login")["policy"]
            if policy.get("allowRegister"):
                ways.append(f"{level}: self-registration is on")
            if not policy.get("allowExternalIdp"):
                continue
            path = f"/{level}/v1/policies/login/idps/_search"
            for link in call(token, "POST", path, {}).get("result", []):
                idp = call(token, "GET", f"/{level}/v1/idps/templates/{link['idpId']}")["idp"]
                options = idp["config"].get("options", {})
                if options.get("isCreationAllowed") or options.get("isAutoCreation"):
                    ways.append(f"{level}: provider {idp.get('name') or link['idpId']} can create accounts")
        except (RuntimeError, OSError, KeyError) as error:
            ways.append(f"{level}: could not be checked ({error})")
    # /ui/login/register/org: a stranger's own organization, whose accounts an
    # open project may let in as well.
    try:
        if not call(token, "GET", "/admin/v1/restrictions").get("disallowPublicOrgRegistration"):
            ways.append("instance: anyone can register an organization")
    except (RuntimeError, OSError) as error:
        ways.append(f"instance: organization sign-up could not be checked ({error})")
    return ways


def main():
    args = sys.argv[1:]
    flags = {a for a in args if a.startswith("--")}
    if flags - {"--open", "--close"} or len(flags) > 1:
        sys.exit(__doc__)
    ids = [a for a in args if not a.startswith("--")] or list(BASIC)

    secret = ["sudo", "cat", "/run/secrets/zitadel_mcp_pat"]
    read = subprocess.run(secret, stdout=subprocess.PIPE, text=True)
    if read.returncode:
        sys.exit("cannot read the ZITADEL token, nothing was done")
    token = read.stdout.strip()

    ways = ways_to_register(token)
    print("sign-up:", "closed" if not ways else "")
    for way in ways:
        print("  -", way)

    path = "/management/v1/projects/"
    projects = {i: call(token, "GET", path + i)["project"] for i in ids}
    for i, project in projects.items():
        door = "role required" if project.get("projectRoleCheck") else "open"
        print(f"{BASIC.get(i, project['name'])}: {door}")

    if not flags:
        return 0

    check = "--close" in flags
    for i, project in projects.items():
        if bool(project.get("projectRoleCheck")) == check:
            continue
        # PUT replaces the whole project: send back what it already had.
        body = {key: project[key] for key in KEPT if key in project}
        call(token, "PUT", path + i, {**body, "projectRoleCheck": check})
        now = bool(call(token, "GET", path + i)["project"].get("projectRoleCheck"))
        if now != check:
            print(f"{project['name']}: unchanged, stopping", file=sys.stderr)
            return 1
        print(f"{project['name']}: now {'role required' if check else 'open'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
