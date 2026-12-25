"""Give the "basic" profile to every active human account of ZITADEL, once.

Usage: basic_profile.py CONFIG.json STATE.json [--dry-run]

Secrets are read from the files named in the config. See default.nix for the
rules; this file only applies them.
"""

import hashlib
import json
import os
import sys
import urllib.error
import urllib.request


def call(method, url, token, body=None):
    request = urllib.request.Request(
        url,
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
        raise RuntimeError(f"{method} {url}: {error.code} {detail}") from None


def zitadel_all(cfg, token, path):
    rows = []
    while True:
        query = {"query": {"offset": str(len(rows)), "limit": 200, "asc": True}}
        page = call("POST", cfg["zitadel"] + path, token, query).get("result", [])
        rows += page
        if len(page) < 200:
            return rows


def pangolin_users(cfg, token):
    # 20 rows per page by default: without the loop most people look absent.
    found, page = {}, 1
    while True:
        url = f"{cfg['pangolin']}/org/{cfg['org']}/users?pageSize=100&page={page}"
        rows = call("GET", url, token)["data"]["users"]
        fresh = [u for u in rows if u["id"] not in found]
        found.update({u["id"]: u for u in fresh})
        if not fresh or len(rows) < 100:
            break
        page += 1
    return {u["username"]: u for u in found.values() if u.get("idpId") == cfg["idpId"]}


def excluded(cfg, login):
    return login in cfg["exclude"] or login.startswith(tuple(cfg["excludePrefixes"]))


def save(path, state):
    with open(path + ".tmp", "w") as f:
        json.dump(state, f)
    os.replace(path + ".tmp", path)


def main():
    cfg = json.load(open(sys.argv[1]))
    state_file = sys.argv[2]
    dry = "--dry-run" in sys.argv[3:]
    zitadel = open(cfg["zitadelTokenFile"]).read().strip()
    pangolin = open(cfg["pangolinKeyFile"]).read().strip()

    try:
        state = json.load(open(state_file))
    except FileNotFoundError:
        state = {}

    # The profile's fingerprint: an account is handled once per version of the
    # profile, so an access removed by hand is not given back a minute later.
    profile = [cfg["roles"], cfg["pangolinRoleId"]]
    version = hashlib.sha256(json.dumps(profile, sort_keys=True).encode()).hexdigest()[:12]

    people = [
        u
        for u in zitadel_all(cfg, zitadel, "/v2/users")
        if "human" in u
        and u["state"] == "USER_STATE_ACTIVE"
        and not excluded(cfg, u["preferredLoginName"])
        and state.get(u["userId"]) != version
    ]
    if not people:
        return 0

    grants = {
        (g["userId"], g["projectId"])
        for g in zitadel_all(cfg, zitadel, "/management/v1/users/grants/_search")
    }
    members = pangolin_users(cfg, pangolin)

    todo = []
    for user in people:
        roles = {
            role: project
            for role, project in cfg["roles"].items()
            if (user["userId"], project) not in grants
        }
        absent = user["preferredLoginName"] not in members
        if roles or absent:
            todo.append((user, roles, absent))
        elif not dry:
            state[user["userId"]] = version

    print(f"{len(people)} account(s) to check, {len(todo)} to complete")
    if len(todo) > cfg["maxPerRun"]:
        # A bulk import of contacts must not open the apps to all of them.
        print(
            f"refused: {len(todo)} accounts at once, the limit is {cfg['maxPerRun']}"
            " (services.basicProfile.maxPerRun)",
            file=sys.stderr,
        )
        if not dry:
            save(state_file, state)
        return 1

    failed = 0
    for user, roles, absent in todo:
        login = user["preferredLoginName"]
        wanted = sorted(roles) + (["pangolin"] if absent else [])
        if dry:
            print(f"would give {login}: {', '.join(wanted)}")
            continue
        try:
            if absent:
                body = {
                    "type": "oidc",
                    "idpId": cfg["idpId"],
                    "username": login,
                    "name": user["human"]["profile"].get("displayName") or login,
                    "roleIds": [cfg["pangolinRoleId"]],
                }
                email = user["human"].get("email", {}).get("email")
                if email:
                    body["email"] = email
                call("PUT", f"{cfg['pangolin']}/org/{cfg['org']}/user", pangolin, body)
                # Out of the automatic mapping: it would otherwise recompute
                # the role at every sign-in.
                created = pangolin_users(cfg, pangolin)[login]["id"]
                url = f"{cfg['pangolin']}/org/{cfg['org']}/user/{created}"
                call("POST", url, pangolin, {"autoProvisioned": False})
            for role, project in roles.items():
                url = f"{cfg['zitadel']}/management/v1/users/{user['userId']}/grants"
                call("POST", url, zitadel, {"projectId": project, "roleKeys": [role]})
        except (RuntimeError, OSError, KeyError) as error:
            # Not recorded: the next run picks up what is still missing.
            print(f"{login}: {error}", file=sys.stderr)
            failed += 1
            continue
        state[user["userId"]] = version
        print(f"{login}: {', '.join(wanted)}")

    for user in people:
        member = members.get(user["preferredLoginName"])
        if member and any(r["roleName"] == "Admin" for r in member["roles"]):
            print(f"warning: {user['preferredLoginName']} is Admin in Pangolin, left as is")

    if not dry:
        save(state_file, state)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
