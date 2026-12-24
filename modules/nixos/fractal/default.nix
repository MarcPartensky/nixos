# modules/nixos/fractal/default.nix
# Fractal on the laptop: the native Rust Matrix client (GTK4 + matrix-rust-sdk),
# the Linux counterpart of Mactrix (macOS-only, Swift/AppKit on the same SDK).
#
# Why this one and not the other Rust clients (checked 23/12/2026):
# - Fractal is the only mature Rust client with a nixpkgs package (14.1 in the
#   pinned nixpkgs) AND a binary in cache.nixos.org: `nix build --max-jobs 0`
#   succeeds, so nothing compiles anywhere.
# - Tesseract (surakin/tesseract), Robrix, Lightning and Komai are not in
#   nixpkgs at all; building them would mean compiling a Rust/Qt stack on the
#   laptop builder for a Beta client. `pkgs.tesseract`, `pkgs.rivet` and
#   `pkgs.lightning` in nixpkgs are unrelated software (OCR, HEP physics,
#   GNU JIT) — same name, different project.
# - Tesseract additionally requires sliding sync (MSC4186): the laptop's
#   homeserver answers 404 on
#   `/_matrix/client/unstable/org.matrix.msc4186/sync`, so it could not log in.
# - Fractal uses classic /sync, which Synapse serves, and follows the GTK theme
#   like the rest of the desktop (Catppuccin Mocha, modules/home/gtk).
#
# System-level, like element-desktop / capi-desktop / claude-desktop in
# profiles/laptop/configuration.nix: marc's home-manager is standalone and has
# not been activated on the laptop in months, so a home.packages entry would
# land nowhere. The binary and its .desktop entry come from the systemPackages
# symlink farm under /run/current-system/sw.
#
# Homeserver: Fractal has no packaged config.json to preselect. The login
# screen asks for the homeserver, pre-filled by discovery on
# matrix.marcpartensky.com (the public name) — on the tailnet `https://matrix`
# resolves to the same Synapse (modules/intra-hosts.nix).
#
# E2EE note: Fractal keeps its own device keys in
# ~/.local/share/fractal, independent from Element's store
# (~/.config/Element). First login therefore asks for device verification
# against Element (cross-signing), like any new client.
{ pkgs, ... }:

{
  environment.systemPackages = [ pkgs.fractal ];
}
