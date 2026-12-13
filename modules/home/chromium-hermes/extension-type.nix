# One entry of the extensions list, as the option system sees it. Shared by the
# two consumers (home module on macOS, system module on Linux) so the schema
# cannot drift between them.
#
# The list itself lives in ./extensions.nix; the comments there say where the
# values come from and which keys may be declared.
{ lib }:
lib.types.submodule {
  options = {
    name = lib.mkOption {
      type = lib.types.str;
      description = "Short name, also the derivation name of the unpacked CRX.";
    };
    id = lib.mkOption {
      type = lib.types.str;
      description = "Web Store extension ID.";
    };
    version = lib.mkOption {
      type = lib.types.str;
      description = "Version of the pinned blob, for humans and the file name.";
    };
    url = lib.mkOption {
      type = lib.types.str;
      description = "Versioned Web Store blob URL (clients2.googleusercontent.com/crx/blobs/...).";
    };
    hash = lib.mkOption {
      type = lib.types.str;
      description = "Hash of that blob.";
    };
    probe = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        One page of the extension, opened in a background tab when no process of
        the extension is running: the only way to reach its chrome.storage.
        Needed only by an entry that declares settings.
      '';
    };
    settings = lib.mkOption {
      type = lib.types.submodule {
        options = {
          local = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            description = "chrome.storage.local keys this config owns.";
          };
          sync = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
            description = "chrome.storage.sync keys this config owns.";
          };
        };
      };
      default = { };
      description = ''
        Preference keys written by chromium-hermes-extseed. Keys not listed are
        never touched; runtime state an extension maintains itself (ids,
        counters, caches, install dates) must never be declared here.
      '';
    };
  };
}
