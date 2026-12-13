# PUBLIC names served by tower's internal proxy with a Let's Encrypt
# certificate: `<host> = "<backend short name>"`.
#
# Why a public domain when the name is only used in the tailnet:
# no public CA signs a single-label name (`jellyfin`), and Let's Encrypt
# requires a real domain for DNS-01. The interest is TRUST: a public certificate
# is accepted by any device (Mac, Android and its Jellyfin app, TV)
# without installing a private root.
#
# The RESOLUTION remains that of the tailnet: the name only exists in the internal DNS
# (AdGuard rewrites of the two instances, plus /etc/hosts of the macOS and
# NixOS machines). No public record points to the mesh IP, so nothing of this
# network appears in a public zone.
{
  "jf.marcpartensky.com" = "jellyfin";
  # Aonsoku (music). The name is the SAME one the public Pangolin resource
  # serves, but it resolves to the mesh proxy for tailnet clients (AdGuard
  # rewrite below), so playback traffic never crosses the internet. The Pangolin
  # resource is untouched and still serves clients outside the tailnet.
  # The value is the KEY of modules/intra-hosts.nix, hence `music` and not
  # `aonsoku` (the short name follows the public name since 28/11).
  "music.marcpartensky.com" = "music";
  # Zipline (file CDN). Same name as the Pangolin resource: the mesh answers it
  # from the internal proxy, so a tailnet client never goes through the public
  # edge for a simple upload/download. The value is the KEY of
  # modules/intra-hosts.nix, hence `zip` and not `zipline`.
  "zip.marcpartensky.com" = "zip";
  # Vault Share. Same name as the Pangolin resource (SSO on): tailnet clients
  # resolve it to the mesh proxy and skip the SSO hop, clients outside the
  # mesh still go through Pangolin. Dropping the SSO on the mesh is safe here:
  # the app consumes no Remote-* header, its only credential is the vault
  # master password.
  "vault-share.marcpartensky.com" = "vault-share";
  # The WHOLE OIDC chain, kept inside the mesh. Zitadel resolves its instance from
  # the Host header, so an `.intra` or short twin is impossible for it (404
  # `Instance not found`); serving the PUBLIC name from this proxy is the only
  # door that keeps issuer, redirect_uri, cookies and the Pangolin IdP callback
  # byte-identical while the traffic stays on the tailnet. Same trick as `music`
  # and `zip`: the Pangolin resource is untouched and still serves clients
  # outside the mesh.
  #   auth   = Zitadel (issuer + authorize/token/userinfo endpoints)
  #   login  = the login form every client is redirected to
  #   pangolin.vps = the dashboard, i.e. the gate hop `/auth/resource/<guid>`
  #                  a gated resource redirects to before reaching the IdP
  "auth.marcpartensky.com" = "auth";
  "account.marcpartensky.com" = "account";
  "pangolin.vps.marcpartensky.com" = "pangolin";
  # Buildwatch (builds.marcpartensky.com, app with its own OIDC). This app pins
  # its redirect_uri to BUILDWATCH_PUBLIC_URL, so a login STARTED on the `.intra`
  # twin sets its `bw_flow` cookie there while the callback lands here: the cookie
  # is missing and the app answers 400 `login flow expired, start again`. Serving
  # this name from the mesh proxy makes start and callback the SAME origin, so the
  # whole flow stays intra with no app change. The Pangolin resource has sso 0, so
  # the mesh door bypasses no gate.
  "builds.marcpartensky.com" = "builds";
  # Hermes webapp (services/hermes-webapp). Same reason as `builds`, one step
  # further: the gateway's OIDC flow is pinned to `webapp.public_url`, and its
  # PKCE cookie is host-only, so a sign-in started on the `.intra` twin ends on
  # this name without the cookie (400 "Missing PKCE state cookie"). Serving this
  # name from the mesh proxy makes start and callback the SAME origin, so the
  # whole sign-in (Hermes + auth + account) stays on the tailnet with a public
  # certificate and no Pangolin hop, while the Pangolin resource keeps serving
  # clients outside the mesh. The value is the KEY of modules/intra-hosts.nix.
  "hermes.marcpartensky.com" = "hermes";
}
