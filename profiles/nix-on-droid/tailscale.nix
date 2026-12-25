# Tailscale for an unprivileged Android app, at a pinned version.
#
# Built from source for one added file: upstream tailscaled lists the network
# interfaces through netlink, which recent Android refuses to apps, and exits.
# `unstable` provides Go only; the version is the caller's choice.
{ unstable, version, hash, vendorHash }:

unstable.buildGo126Module {
  pname = "tailscale-nod";
  inherit version vendorHash;
  src = unstable.fetchFromGitHub {
    owner = "tailscale";
    repo = "tailscale";
    rev = "v${version}";
    inherit hash;
  };
  postPatch = ''
    cp ${./tailscaled-interfaces.go} cmd/tailscaled/interfaces_unprivileged.go
  '';
  env.CGO_ENABLED = 0;
  subPackages = [ "cmd/tailscale" "cmd/tailscaled" ];
  ldflags = [
    "-s"
    "-w"
    "-X tailscale.com/version.longStamp=${version}"
    "-X tailscale.com/version.shortStamp=${version}"
  ];
  doCheck = false;
}
