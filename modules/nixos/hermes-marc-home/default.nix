# hermes may activate marc's home-manager profile (accepted by marc, 09/12/2026).
#
# Why: marc's desktop configuration (niri) lives in `homeConfigurations.marc`
# on tower. hermes owns the repo and is expected to deploy it itself -- marc
# refuses to be handed a command to copy-paste -- but `home-manager switch`
# aborts when it runs as another user ("USER is \"hermes\", expected \"marc\"")
# and hermes only had the nixos-rebuild gate. The only route was the niri IPC
# bridge (spawning a shell inside marc's session); this rule makes the same
# deployment explicit, auditable, and independent of a graphical session.
#
# runAs = "marc" only: hermes can act AS marc through this single binary, not
# as root. Two command entries because sudo resolves symlinks before matching:
# the literal path marc reads, and the store path it points to (same pattern
# as the nixos-rebuild-gated rule). The activation still needs marc's session
# environment, which the caller passes explicitly:
#
#   sudo -n -u marc -H HOME=/home/marc XDG_RUNTIME_DIR=/run/user/1000 \
#     DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
#     /home/marc/.nix-profile/bin/home-manager switch --flake /home/marc/git/nixos#marc
#
# Do NOT prefix the command with `env`: sudo matches the command it runs, so
# `sudo -u marc env VAR=... home-manager` is rejected ("not allowed"), the
# variables have to be given to sudo itself (VAR=value before the command).
{
  security.sudo.extraRules = [
    {
      users = ["hermes"];
      runAs = "marc";
      commands = [
        {
          command = "/home/marc/.nix-profile/bin/home-manager";
          # SETENV: the activation talks to marc's user systemd, so the caller
          # must pass XDG_RUNTIME_DIR / DBUS_SESSION_BUS_ADDRESS / HOME.
          options = ["NOPASSWD" "SETENV"];
        }
        {
          command = "/nix/store/*-home-manager-*/bin/home-manager";
          options = ["NOPASSWD" "SETENV"];
        }
      ];
    }
  ];
}
