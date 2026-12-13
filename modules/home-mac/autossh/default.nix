# Permanent reverse SSH tunnel Mac -> rack (VPS): exposes the Mac's sshd on
# 127.0.0.1:2223 of the VPS (GatewayPorts no: never exposed publicly).
# Imported by profiles/macos/configuration.nix (nix-darwin module); the Mac's
# key (marc@Air-de-Marc) is already authorized for root@rack.
# From tower (alias `mac` in hermes's ~/.ssh/config):
#   ssh -J rack -p 2223 marc@localhost
# Requires Remote Login enabled (services.openssh.enable in the profile).
{ pkgs, ... }: {
  environment.systemPackages = [ pkgs.autossh ];

  launchd.user.agents.rack-tunnel = {
    serviceConfig = {
      ProgramArguments = [
        "${pkgs.autossh}/bin/autossh"
        "-M" "0"
        "-N"
        "-o" "ServerAliveInterval=30"
        "-o" "ServerAliveCountMax=3"
        # Without this, a failed forward (port taken, sshd down at boot) would leave
        # a useless session; with it, autossh exits and launchd retries.
        "-o" "ExitOnForwardFailure=yes"
        "-R" "2223:localhost:22"
        "root@marcpartensky.com"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardOutPath = "/tmp/autossh-rack-tunnel.log";
      StandardErrorPath = "/tmp/autossh-rack-tunnel.err";
    };
  };

  # --- Forward watchdog: a live ssh is not a live forward -------------------
  # autossh -M 0 only watches the TCP link: it cannot see a session that
  # outlived its -R forward. Measured on 13/12/2026: the autossh ssh process
  # had been up 13 h while 127.0.0.1:2223 on the VPS listened to nobody, so
  # `ssh mactun` failed while everything looked healthy on the Mac. The only
  # honest signal is the LISTENER on the VPS itself, checked from the Mac
  # (that key is already authorized there for root), and the repair is a
  # kickstart of the agent, i.e. exactly what a human would do.
  launchd.user.agents.rack-tunnel-watchdog = {
    serviceConfig = {
      ProgramArguments = [
        "/bin/bash"
        "-c"
        ''
          if ! ${pkgs.openssh}/bin/ssh -o BatchMode=yes -o ConnectTimeout=10 \
              -o ControlMaster=no -o ControlPath=none root@marcpartensky.com \
              'ss -ltn | grep -q "127.0.0.1:2223"' >/dev/null 2>&1; then
            echo "$(date) forward 2223 absent on the VPS: restarting rack-tunnel" >&2
            /bin/launchctl kickstart -k "gui/$(id -u)/org.nixos.rack-tunnel"
          fi
        ''
      ];
      RunAtLoad = true;
      StartInterval = 300;
      StandardErrorPath = "/tmp/rack-tunnel-watchdog.err";
    };
  };
}
