# One SSH alias per device of the tailnet, all pointing at the device's
# MagicDNS name (<node>.ts.marcpartensky.com, served by tailscaled): the alias
# follows a renamed node or a changed mesh address, and works at home, on a
# phone hotspot or behind another network (direct path, DERP relay otherwise).
# Requires MagicDNS on the client: without it the public wildcard
# *.marcpartensky.com would send these names to the VPS.
# Shared by every home profile (marc, root, deck, mac); the hermes agent keeps
# the same list in its own ~/.ssh/config (tower == tower.ts.marcpartensky.com).
#
#   tower -> tower.ts...    deck -> deck.ts...     laptop -> laptop.ts...
#   mac   -> mac.ts...      phone -> phone.ts...   vps    -> vps.ts...
#   tablet -> root on the tablet (tablet.ts...); tabletnix -> its Nix-on-Droid user
#
# The non-mesh aliases (LAN, public bootstrap, reverse tunnels) stay at the
# bottom as fallbacks.
{...}: {
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings = {
      "*" = {
        IdentityFile = "~/.ssh/id_ed25519";
        ServerAliveInterval = 60;
        ForwardAgent = true;
        # The tailnet aliases are MagicDNS names, so their host key is a new
        # known_hosts entry (the mesh IPs were already there). accept-new pins
        # an unknown host on first use but still refuses a CHANGED key, so an
        # alias works on a fresh machine without weakening MITM protection.
        StrictHostKeyChecking = "accept-new";
      };

      # --- Tailnet devices --------------------------------------------------
      "tower" = {
        HostName = "tower.ts.marcpartensky.com";
        User = "marc";
        Port = 22;
      };
      "deck" = {
        HostName = "deck.ts.marcpartensky.com";
        User = "marc";
        Port = 22;
      };
      "laptop" = {
        HostName = "laptop.ts.marcpartensky.com";
        User = "marc";
        Port = 22;
      };
      "mac" = {
        HostName = "mac.ts.marcpartensky.com";
        User = "marc";
        Port = 22;
      };
      # Nix-on-Droid sshd, published on the mesh by the phone itself.
      "phone" = {
        HostName = "phone.ts.marcpartensky.com";
        User = "nix-on-droid";
        Port = 8023;
      };
      # Nix-on-Droid tablet (Lenovo TB-J706F): userspace tailscaled, its sshd
      # is published on the mesh by `tailscale serve` on port 22. root is the
      # Magisk-started sshd (profiles/nix-on-droid/root-ssh.nix).
      "tablet" = {
        HostName = "tablet.ts.marcpartensky.com";
        User = "root";
        Port = 22;
      };
      # Same tablet, as the Nix-on-Droid user, inside the app: the one to use for
      # `nix-on-droid switch` (never as root). Goes through the root sshd to the
      # app's own one (8023), so it works away from the LAN too.
      "tabletnix" = {
        HostName = "127.0.0.1";
        User = "nix-on-droid";
        Port = 8023;
        ProxyJump = "tablet";
        HostKeyAlias = "tablet.ts.marcpartensky.com";
      };
      # Controller, DERP, exit node and AdGuard of the mesh.
      "vps" = {
        HostName = "vps.ts.marcpartensky.com";
        User = "root";
        Port = 22;
      };
      # Hermes agent account on tower: same machine, different account.
      "hermes" = {
        HostName = "tower.ts.marcpartensky.com";
        User = "hermes";
        Port = 22;
      };

      # Windows 11 test VM on the laptop: its sshd is only bound to the laptop's
      # loopback (qemu slirp hostfwd 2222), so these aliases jump through the
      # laptop. The account is the guest's standard user, never its admin one:
      # the guest runs with EnableLUA=0, where an admin token is unfiltered.
      # `windows` is the name marc types; `winvm` stays for scripts. Both take the
      # mesh path: the guest is its own tailnet node (MagicDNS `winvm`), so no
      # jump host and no laptop loopback in the way.
      "windows" = {
        HostName = "winvm.ts.marcpartensky.com";
        User = "marc";
      };
      "winvm" = {
        HostName = "winvm.ts.marcpartensky.com";
        User = "marc";
      };
      # Fallback when the guest's tailnet client is down: the VM still listens on
      # the laptop's loopback, reachable only through it.
      "winvmjump" = {
        HostName = "127.0.0.1";
        User = "marc";
        Port = 2222;
        ProxyJump = "laptop";
      };
      # Windows 11 test VM on the Deck (services.winvm.guest, shellUserKeys):
      # same guest image and same tailnet identity as the laptop's VM, so the
      # mesh path `winvm` cannot tell them apart. QEMU listens only on the
      # Deck's loopback (slirp hostfwd 127.0.0.1:2222), hence the jump through
      # the Deck itself. The guest's standard account, never the admin one
      # (EnableLUA=0 makes an admin token unfiltered).
      # "/dev/null" for the host key: every guest image shares one host key,
      # so the shared known_hosts would flag a change when switching between
      # winvm (laptop) and winvmdeck. accept-new keeps first-use pinning
      # inside this file instead.
      "winvmdeck" = {
        HostName = "127.0.0.1";
        User = "marc";
        Port = 2222;
        ProxyJump = "deck";
        UserKnownHostsFile = "/dev/null";
        StrictHostKeyChecking = "accept-new";
      };
      # HFP voice-modem tunnel (hfp-ip): tower is the HFP AG, the Windows VM
      # is the HF over a real SCO/eSCO voice call; SSH bytes ride a 4-FSK
      # modem in the call audio. The tower-side server listens on
      # 127.0.0.1:2230 and forwards into the guest sshd (user hermes).
      # Works only from tower itself (loopback listener).
      "hfp-test" = {
        HostName = "127.0.0.1";
        User = "hermes";
        Port = 2230;
      };

      # --- Bootstrap and fallbacks ------------------------------------------
      # Public entry point of the VPS: still works when tailscaled is down.
      "rack" = {
        HostName = "marcpartensky.com";
        User = "root";
        Port = 22;
      };
      # tower on the home LAN, if the mesh is down.
      "towerlocal" = {
        HostName = "192.168.1.44";
        User = "marc";
        Port = 22;
      };
      # Mac on the home LAN (DHCP, address may change).
      "maclan" = {
        HostName = "192.168.1.48";
        User = "marc";
      };
      # Mac through the reverse autossh tunnel of its launchd agent
      # (modules/home-mac/autossh), published by rack on 2223.
      "mactun" = {
        HostName = "localhost";
        User = "marc";
        Port = 2223;
        ProxyJump = "rack";
      };
      # Phone through its own reverse tunnel (rack:2224 -> phone:8023).
      "phonetun" = {
        HostName = "localhost";
        User = "nix-on-droid";
        Port = 2224;
        ProxyJump = "rack";
      };
      # Tablet through its own reverse tunnel (rack:2226 -> tablet:8023),
      # fallback when tailscaled is down on the device.
      "tabletrelay" = {
        HostName = "localhost";
        User = "nix-on-droid";
        Port = 2226;
        ProxyJump = "rack";
      };
      # Same fallback over the WebSocket tunnel (wstunnel, rack:2227).
      "tabletws" = {
        HostName = "localhost";
        User = "nix-on-droid";
        Port = 2227;
        ProxyJump = "rack";
        HostKeyAlias = "tablet.ts.marcpartensky.com";
      };
      # wstunnel entry point of the VPS (services/wstunnel), for networks that
      # only let 443/WSS out.
      "tunnel" = {
        HostName = "localhost";
        User = "marc";
        Port = 2222;
        ProxyJump = "rack";
      };
    };
  };
}
