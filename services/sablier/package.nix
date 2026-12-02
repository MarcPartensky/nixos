# Sablier: on-demand startup and automatic shutdown of workloads.
#
# Absent from nixpkgs 26.05 (verified: neither `sablier` nor `sablierapp`), hence this
# package. Single static Go binary, no runtime dependency other than D-Bus.
{
  lib,
  buildGoModule,
  fetchFromGitHub,
  # sablier >= 1.20 declares `go 1.27.1` in go.mod, while the nixpkgs pin
  # (26.05) ships Go 1.26.7 as its default toolchain: the build dies with
  # "go.mod requires go >= 1.27.1 (running go 1.26.7; GOTOOLCHAIN=local)".
  # The caller passes the newer Go of the same nixpkgs pin (go_1_27).
  go,
}:
(buildGoModule.override {inherit go;}) rec {
  pname = "sablier";
  version = "1.22.0";

  src = fetchFromGitHub {
    owner = "sablierapp";
    repo = "sablier";
    rev = "v${version}";
    hash = "sha256-ZYeM/j8/eABCMBH+gozbSo4HE3K7pf984R53swQ3wEk=";
  };

  vendorHash = "sha256-3PEoVCLmt/cCljpgE50PNGWA10r++5jEXydOH7zCIpk=";

  # cmd/sablier only: `client/` and `docs/` are separate Go modules, and the
  # default build of every package stops on
  # "main module does not contain package github.com/sablierapp/sablier/client".
  subPackages = ["cmd/sablier"];

  # Same tags and ldflags as the upstream goreleaser build (.goreleaser.yaml).
  tags = ["nomsgpack"];

  # No tests: the provider integration tests start a systemd or containers
  # inside testcontainers, impossible in the Nix sandbox.
  doCheck = false;

  ldflags = [
    "-s"
    "-w"
    "-X github.com/sablierapp/sablier/pkg/version.Version=${version}"
  ];

  meta = {
    description = "Start workloads on demand and stop them after inactivity";
    homepage = "https://sablierapp.dev";
    license = lib.licenses.agpl3Only;
    mainProgram = "sablier";
    platforms = lib.platforms.linux;
  };
}
