# Orca release shared by every host (Linux package, macOS bundle): one place
# to bump. The hashes are the sha256 digests GitHub publishes for the assets:
#   curl -s https://api.github.com/repos/stablyai/orca/releases/latest \
#     | jq -r '.tag_name, (.assets[] | "\(.name) \(.digest)")'
#   nix hash convert --hash-algo sha256 --to sri <hex>
{
  version = "1.4.322";
  # orca-ide_<version>_amd64.deb
  linuxHash = "sha256-ommNpawAv3C8shrv/qck4N7/w6A2tunKKqDztGIfYCg=";
  # Orca-<version>-arm64-mac.zip
  darwinHash = "sha256-f3hBAzRI4n5tXeXukg/fpUYvDxy7dU23JoloXnWUst4=";
}
