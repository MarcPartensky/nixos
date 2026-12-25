"""Add a sign-in provider to ZITADEL, so that it shows up on the sign-in page.

Usage, on tower: python3 add_provider.py [google|apple|microsoft|x|discord|reddit|github]

Without a name it lists what is there. The client id and secret come from the
provider's developer console; they are asked here and only sent to ZITADEL.
"""

import base64
import getpass
import json
import subprocess
import sys
import urllib.error
import urllib.request

ZITADEL = "https://auth.marcpartensky.com"
CALLBACK = ZITADEL + "/idps/callback"
# The sign-in page itself, as ZITADEL sees it: it flattens these two profiles.
PROFILE = "http://127.0.0.1:9182/social/userinfo/"

OPTIONS = {"isLinkingAllowed": True, "isCreationAllowed": True}


def oauth(name, authorize, token, user, scopes, pkce=False):
    return {
        "name": name,
        "authorizationEndpoint": authorize,
        "tokenEndpoint": token,
        "userEndpoint": user,
        "scopes": scopes,
        "idAttribute": "id",
        "usePkce": pkce,
    }


# key: (ZITADEL route, where to create the application, body)
PROVIDERS = {
    "google": ("google", "https://console.cloud.google.com/apis/credentials",
               {"name": "Google", "scopes": ["openid", "profile", "email"]}),
    "github": ("github", "https://github.com/settings/developers",
               {"name": "GitHub", "scopes": ["openid", "profile", "email"]}),
    "microsoft": ("azure", "https://entra.microsoft.com (App registrations)",
                  {"name": "Microsoft", "scopes": ["openid", "profile", "email", "User.Read"],
                   "tenant": {"tenantType": "AZURE_AD_TENANT_TYPE_COMMON"}, "emailVerified": False}),
    "apple": ("apple", "https://developer.apple.com/account/resources (paid membership)",
              {"name": "Apple", "scopes": ["name", "email"]}),
    "discord": ("oauth", "https://discord.com/developers/applications",
                oauth("Discord", "https://discord.com/oauth2/authorize", "https://discord.com/api/oauth2/token",
                      "https://discord.com/api/users/@me", ["identify", "email"])),
    "reddit": ("oauth", "https://www.reddit.com/prefs/apps (type: web app)",
               oauth("Reddit", "https://www.reddit.com/api/v1/authorize", "https://www.reddit.com/api/v1/access_token",
                     PROFILE + "reddit", ["identity"])),
    "x": ("oauth", "https://developer.x.com (OAuth 2.0, web app)",
          oauth("X", "https://x.com/i/oauth2/authorize", "https://api.x.com/2/oauth2/token",
                PROFILE + "x", ["users.read", "tweet.read"], pkce=True)),
}


def call(token, method, path, body=None):
    request = urllib.request.Request(
        ZITADEL + "/management/v1" + path,
        method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={
            "Authorization": "Bearer " + token,
            "Content-Type": "application/json",
            "User-Agent": "zitadel-account-ui",
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as answer:
            return json.loads(answer.read() or b"{}")
    except urllib.error.HTTPError as error:
        detail = error.read().decode(errors="replace")[:200]
        sys.exit(f"stopped: {method} {path}: {error.code} {detail}")


def ask(label, hidden=False):
    value = (getpass.getpass if hidden else input)(label + ": ").strip()
    if not value:
        sys.exit("empty answer, nothing was done")
    return value


def ask_key():
    print("Paste the .p8 key, down to its END line:")
    lines = []
    while not lines or "END PRIVATE KEY" not in lines[-1]:
        lines.append(input().strip())
    return base64.b64encode(("\n".join(lines) + "\n").encode()).decode()


def main():
    name = sys.argv[1].lower() if len(sys.argv) == 2 else None
    if len(sys.argv) > 2 or (name and name not in PROVIDERS):
        sys.exit(__doc__)

    secret = ["sudo", "cat", "/run/secrets/zitadel_mcp_pat"]
    read = subprocess.run(secret, stdout=subprocess.PIPE, text=True)
    if read.returncode:
        sys.exit("cannot read the ZITADEL token, nothing was done")
    token = read.stdout.strip()

    policy = call(token, "GET", "/policies/login")["policy"]
    active = call(token, "POST", "/policies/login/idps/_search", {}).get("result", [])
    print("active:", ", ".join(i.get("idpName") or i.get("idpType", "?") for i in active) or "none")
    if not policy.get("allowExternalIdp"):
        print("warning: the login policy does not allow external providers")
    if not name:
        return
    if policy.get("isDefault"):
        sys.exit("the organization has no login policy of its own: create it in the console first")

    route, console, body = PROVIDERS[name]
    kind = {"azure": "AZURE_AD"}.get(route, route.upper())
    for idp in active:
        same = idp.get("idpName", "").lower() == name
        if same or (route != "oauth" and idp.get("idpType", "").endswith("_" + kind)):
            sys.exit(f"{body['name']} is already active, nothing was done")

    print(f"\n1. Create an application on {console}")
    print(f"2. Give it this redirect address: {CALLBACK}")
    print("3. Copy what it gives you here.\n")
    body = {**body, "clientId": ask("Client id"), "providerOptions": OPTIONS}
    if name == "apple":
        body.update(teamId=ask("Team id"), keyId=ask("Key id"), privateKey=ask_key())
    else:
        body["clientSecret"] = ask("Client secret (hidden)", hidden=True)

    made = call(token, "POST", "/idps/" + route, body)["id"]
    call(token, "POST", "/policies/login/idps", {"idpId": made, "ownerType": "IDP_OWNER_TYPE_ORG"})
    print(f"{body['name']} is active (provider {made}); the page shows it within a minute")


if __name__ == "__main__":
    main()
