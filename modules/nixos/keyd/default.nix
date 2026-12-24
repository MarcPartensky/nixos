{ pkgs, ... }:
{
  services.keyd = {
    enable = true;
    keyboards = {
      default = {  # Applies to all keyboards
        ids = [ "*" ];
        settings = {
          main = {
            # Caps Lock -> Escape, on every keyboard of every host that
            # imports this module (profiles/common: tower + laptop).
            # keyd sits below the compositor and the console, so the
            # remap also applies in niri/Wayland and on the TTYs; on
            # hosts without this module (deck, anywhere) the xkb
            # fallback in `options` below covers the desktop sessions.
            capslock = "esc";
            # Map PgDn as left Shift
            # pgdn = "leftshift";
            pagedown = "layer(shift)";
          };
        };
      };
    };
  };
}
