"""Stop strangers from creating their own ZITADEL account, with a way back.

Usage, on tower: python3 close_registration.py [--close [--keep-google] | --restore]

Without an option it only reads. --close turns off the two sign-up forms and the
creation of accounts through Google or GitHub; with --keep-google, anyone with a
Google account can still create one. Existing accounts, their links and
their passwords are not touched. The previous settings are saved first, in BACKUP,
and --restore puts them back.
"""

import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

ZITADEL = "https://auth.marcpartensky.com"
BACKUP = os.path.expanduser("~/.local/state/zitadel-registration-backup.json")

# PUT replaces the whole policy: everything it accepts has to be sent back.
POLICY = [
    "allowUsernamePassword", "allowRegister", "allowExternalIdp", "forceMfa",
    "passwordlessType", "hidePasswordReset", "ignoreUnknownUsernames",
    "defaultRedirectUri", "passwordCheckLifetime", "externalLoginCheckLifetime",
    "mfaInitSkipLifetime", "secondFactorCheckLifetime", "multiFactorCheckLifetime",
    "allowDomainDiscovery", "disableLoginWithEmail", "disableLoginWithPhone",
    "forceMfaLocalOnly",
]
OWNERS = {"IDP_OWNER_TYPE_SYSTEM": "admin", "IDP_OWNER_TYPE_ORG": "management"}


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


def open_doors(token, keep_google=False):
    """What lets strangers in: (changes to send, doors to close by hand)."""
    changes, manual, seen = [], [], set()
    for level in ("management", "admin"):  # the organization, then the instance
        policy = call(token, "GET", f"/{level}/v1/policies/login")["policy"]
        inherited = level == "management" and policy.get("isDefault")
        if policy.get("allowRegister") and not inherited:
            old = {key: policy[key] for key in POLICY if key in policy}
            changes.append({
                "what": f"sign-up form ({'organization' if level == 'management' else 'instance'})",
                "path": f"/{level}/v1/policies/login",
                "old": old,
                "new": {**old, "allowRegister": False},
            })
        links = call(token, "POST", f"/{level}/v1/policies/login/idps/_search", {})
        for link in links.get("result", []):
            if link["idpId"] in seen:
                continue
            seen.add(link["idpId"])
            idp = call(token, "GET", f"/{level}/v1/idps/templates/{link['idpId']}")["idp"]
            config = idp["config"]
            options = config.get("options", {})
            if not (options.get("isCreationAllowed") or options.get("isAutoCreation")):
                continue
            kind = next((k for k in ("google", "github") if k in config), None)
            owner = OWNERS.get(idp.get("owner"))
            name = idp.get("name") or kind or link["idpId"]
            if keep_google and kind == "google":
                continue
            if not kind or not owner:
                manual.append(f"accounts created through {name} (provider {link['idpId']})")
                continue
            # No clientSecret in the body: ZITADEL then keeps the one it has.
            old = {
                "name": idp.get("name", ""),
                "clientId": config[kind]["clientId"],
                "scopes": config[kind].get("scopes", []),
                "providerOptions": options,
            }
            shut = {**options, "isCreationAllowed": False, "isAutoCreation": False}
            changes.append({
                "what": f"accounts created through {name}",
                "path": f"/{owner}/v1/idps/{kind}/{link['idpId']}",
                "old": old,
                "new": {**old, "providerOptions": shut},
            })
    if not call(token, "GET", "/admin/v1/restrictions").get("disallowPublicOrgRegistration"):
        changes.append({
            "what": "organization sign-up form",
            "path": "/admin/v1/restrictions",
            "old": {"disallowPublicOrgRegistration": False},
            "new": {"disallowPublicOrgRegistration": True},
        })
    return changes, manual


def save(changes):
    os.makedirs(os.path.dirname(BACKUP), exist_ok=True)
    # "x": the first backup is the real "before", a second run must not replace it.
    with open(BACKUP, "x", opener=lambda p, f: os.open(p, f, 0o600)) as f:
        json.dump(changes, f, indent=2)


def main():
    flags = sys.argv[1:]
    if flags not in ([], ["--close"], ["--close", "--keep-google"], ["--restore"]):
        sys.exit(__doc__)
    if flags == ["--restore"] and not os.path.exists(BACKUP):
        sys.exit(f"no backup in {BACKUP}, nothing was done")

    secret = ["sudo", "cat", "/run/secrets/zitadel_mcp_pat"]
    read = subprocess.run(secret, stdout=subprocess.PIPE, text=True)
    if read.returncode:
        sys.exit("cannot read the ZITADEL token, nothing was done")
    token = read.stdout.strip()

    keep = "--keep-google" in flags
    closed = "registration: closed" + (", except through Google (kept on purpose)" if keep else "")
    changes, manual = open_doors(token, keep)

    if flags == ["--restore"]:
        still_open = {change["path"] for change in changes}
        for change in json.load(open(BACKUP)):
            if change["path"] not in still_open:
                call(token, "PUT", change["path"], change["old"])
                print("reopened:", change["what"])
        os.rename(BACKUP, BACKUP + ".restored")
        return 0

    for change in changes:
        print("open:", change["what"])
    for door in manual:
        print("open, to close by hand in the console:", door)
    if not changes and not manual:
        print(closed)
    if not flags or not changes:
        return 1 if flags and manual else 0

    if os.path.exists(BACKUP):
        print(f"a backup already exists and is kept: {BACKUP}")
    else:
        save(changes)
        print(f"previous settings saved in {BACKUP}")
    for change in changes:
        call(token, "PUT", change["path"], change["new"])
        print("closed:", change["what"])

    left, manual = open_doors(token, keep)
    for change in left:
        print("STILL OPEN:", change["what"], file=sys.stderr)
    if not left and not manual:
        print(closed)
    return 1 if left or manual else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except RuntimeError as error:
        sys.exit(f"stopped: {error}")
