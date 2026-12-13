# Trust for the tailnet internal CA (modules/nixos/intra-ca).
#
# The short names served by the internal TLS proxy on tower (`https://vault`,
# `https://mesh`) are signed by a private CA: no public CA can issue a
# single-label name. Without this module curl/Safari answer `unable to get
# local issuer certificate` (tls=20) while the FQDN variant
# `<name>.intra.marcpartensky.com` keeps working, since that one carries a
# publicly trusted Let's Encrypt certificate.
#
# Import this module on every client that should accept those names.
#
# The root certificate lives in secrets/intra-ca-certs.yml (sops), NOT in the
# repository. That forbids `security.pki.certificateFiles`: the option feeds the
# `cacert` derivation, built when the CA bundle is built, so a /run/secrets path
# there fails the build ("path ... does not exist"). The bundle is therefore
# rendered at ACTIVATION by sops-nix (`sops.templates`, written during
# setupSecrets, before any unit starts), and the three OpenSSL bundle paths of
# /etc point at that rendered file: every consumer reads the same file as
# before, the root simply is not in the nix store anymore.
{ config, lib, ... }:
let
  # /run/secrets/rendered/intra-ca-bundle.crt, rewritten at every activation.
  bundle = config.sops.templates."intra-ca-bundle.crt".path;
in
{
  sops.secrets.intra_ca_root_crt = {
    sopsFile = ../../secrets/intra-ca-certs.yml;
    key = "root_crt";
    mode = "0400";
  };

  # Mozilla roots (the bundle security.pki would have produced) + our root.
  # 0644: a CA bundle is read by every user (curl, git, node...), not only root.
  sops.templates."intra-ca-bundle.crt" = {
    mode = "0644";
    content = ''
      ${builtins.readFile config.security.pki.caBundle}
      ${config.sops.placeholder.intra_ca_root_crt}
    '';
  };

  # NixOS canonical location, Debian/Ubuntu and CentOS/Fedora compatibility:
  # the three paths security.pki.certificateFiles would have filled.
  environment.etc."ssl/certs/ca-certificates.crt".source = lib.mkForce bundle;
  environment.etc."ssl/certs/ca-bundle.crt".source = lib.mkForce bundle;
  environment.etc."pki/tls/certs/ca-bundle.crt".source = lib.mkForce bundle;
}
