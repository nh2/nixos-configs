# `k4-tunnel on [DOWN_MBIT]` / `k4-tunnel off` / `k4-tunnel status`:
# Tunnel the whole laptop through nh2.me with Hysteria2 (QUIC), for fast bulk downloads
# over the lossy Telekom 5G at k4 (TCP over 5G directly gets only 2-20 Mbit/s,
# through the tunnel 200-380 Mbit/s, measured 2026-12-05).
#
# * The client declares `bandwidth`, which makes the server send with "Brutal"
#   congestion control at exactly that rate, ignoring the 5G link's random loss.
#   Set DOWN_MBIT clearly below the current 5G capacity (~200-400 Mbit/s depending
#   on time of day); too high only adds latency. Default: 200.
# * At k4 (detected by the ErLite's MAC as gateway), the tunnel's own UDP packets
#   leave with source 192.168.2.123, so the ErLite routes them over 5G even when
#   the laptop is on the DSL network. Elsewhere they use the normal default route.
# * Expect 150-350 ms latency while the tunnel is saturated, and ~100 ms stalls on
#   5G packet loss (Telekom's hybrid tunnel). For video calls, `k4-tunnel off` (DSL).
# * LAN, VPN (10.0.0.0/8, ...) and nh2.me itself stay outside the tunnel.
#
# Password: /var/lib/k4-tunnel-secret/password (root, 0600), same as on nh2.me.
{ pkgs, ... }:
let
  serverIPv4 = "116.202.188.98"; # nh2.me (floating IP)
  serverIPv6 = "2a01:4f8:1c0c:8227::1";
  serverPort = 8443;
  defaultDownMbit = 200;
  upMbit = 60; # 5G upload tops out around 80 Mbit/s

  # Routing for the tunnel's outer UDP packets (run as root before/after the client).
  k4-tunnel-route = pkgs.writers.writePython3Bin "k4-tunnel-route" { flakeIgnore = [ "E" "W" ]; } ''
    import json
    import os
    import subprocess
    import sys

    IP = "${pkgs.iproute2}/bin/ip"
    PING = "${pkgs.iputils}/bin/ping"
    SERVER = "${serverIPv4}"
    PORT = "${toString serverPort}"
    ERLITE_MAC = "44:d9:e7:95:ab:8a"  # ErLite eth1 (gateway for both 192.168.178.1 and 192.168.2.1)
    K4_5G_GATEWAY = "192.168.2.1"
    K4_5G_ADDRESS = "192.168.2.123"
    TABLE = "52"
    PRIORITY = "100"
    STATE = "/run/k4-tunnel-route.json"


    def ip(*args, check=True):
        return subprocess.run([IP, *args], check=check, capture_output=True, text=True).stdout


    def k4_interface():
        """Return the interface to the ErLite if we are at k4, else None."""
        routes = json.loads(ip("-j", "route", "get", SERVER))
        gw, dev = routes[0].get("gateway"), routes[0].get("dev")
        if not gw:
            return None
        subprocess.run([PING, "-c", "1", "-W", "1", gw], capture_output=True)
        neigh = json.loads(ip("-j", "neigh", "show", gw, "dev", dev))
        if neigh and neigh[0].get("lladdr", "").lower() == ERLITE_MAC:
            return dev
        return None


    def up():
        down(quiet=True)
        dev = k4_interface()
        if dev is None:
            print("Not at k4: tunnel uses the normal default route")
            return
        addrs = json.loads(ip("-j", "-4", "addr", "show", "dev", dev))
        have = [a["local"] for i in addrs for a in i.get("addr_info", []) if a["local"].startswith("192.168.2.")]
        added = not have
        src = have[0] if have else K4_5G_ADDRESS
        if added:
            ip("addr", "add", src + "/24", "dev", dev)
        ip("route", "replace", "default", "via", K4_5G_GATEWAY, "dev", dev, "src", src, "table", TABLE)
        ip("rule", "add", "priority", PRIORITY, "to", SERVER, "ipproto", "udp", "dport", PORT, "lookup", TABLE)
        with open(STATE, "w") as f:
            json.dump({"dev": dev, "src": src, "added_address": added}, f)
        print(f"At k4: tunnel packets leave via 5G (source {src} on {dev})")


    def down(quiet=False):
        ip("rule", "del", "priority", PRIORITY, check=False)
        ip("route", "flush", "table", TABLE, check=False)
        if os.path.exists(STATE):
            with open(STATE) as f:
                st = json.load(f)
            if st.get("added_address"):
                ip("addr", "del", st["src"] + "/24", "dev", st["dev"], check=False)
            os.unlink(STATE)
        if not quiet:
            print("Tunnel routing removed")


    {"up": up, "down": down}[sys.argv[1]]()
  '';

  # Builds the client config (with the password) and starts Hysteria. Argument: download Mbit/s.
  k4-tunnel-client = pkgs.writers.writePython3Bin "k4-tunnel-client" { flakeIgnore = [ "E" "W" ]; } ''
    import json
    import os
    import sys

    down = int(sys.argv[1])
    with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "password")) as f:
        password = f.read().strip()
    config = {
        "server": "${serverIPv4}:${toString serverPort}",
        "auth": password,
        "tls": {"sni": "nh2.me"},
        "bandwidth": {"up": "${toString upMbit} mbps", "down": f"{down} mbps"},
        "quic": {
            "initStreamReceiveWindow": 64 << 20,
            "maxStreamReceiveWindow": 64 << 20,
            "initConnReceiveWindow": 160 << 20,
            "maxConnReceiveWindow": 160 << 20,
        },
        "tun": {
            "name": "k4tun",
            "mtu": 1500,
            "timeout": "5m",
            "address": {"ipv4": "100.100.100.101/30", "ipv6": "2001::ffff:ffff:ffff:fff1/126"},
            "route": {
                "ipv4": ["0.0.0.0/0"],
                "ipv6": ["::/0"],
                "ipv4Exclude": ["${serverIPv4}/32", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16"],
                "ipv6Exclude": ["${serverIPv6}/128", "fc00::/7", "fe80::/10"],
            },
        },
    }
    path = os.path.join(os.environ["RUNTIME_DIRECTORY"], "config.json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(config, f)
    os.execv("${pkgs.hysteria}/bin/hysteria", ["hysteria", "client", "--disable-update-check", "-c", path])
  '';

  # User command; starting/stopping the unit is allowed for `wheel` without password (polkit rule below).
  k4-tunnel = pkgs.writers.writePython3Bin "k4-tunnel" { flakeIgnore = [ "E" "W" ]; } ''
    import argparse
    import http.client
    import subprocess
    import sys
    import time

    SYSTEMCTL = "${pkgs.systemd}/bin/systemctl"
    IP = "${pkgs.iproute2}/bin/ip"
    DEFAULT_DOWN = ${toString defaultDownMbit}


    def running():
        out = subprocess.run([SYSTEMCTL, "list-units", "--plain", "--no-legend", "--state=active", "k4-tunnel@*.service"],
                             capture_output=True, text=True).stdout
        return [line.split()[0] for line in out.splitlines() if line.strip()]


    def public_ip():
        try:
            conn = http.client.HTTPSConnection("ifconfig.me", timeout=5)
            conn.request("GET", "/ip", headers={"User-Agent": "curl/8"})
            return conn.getresponse().read().decode().strip()
        except OSError as e:
            return f"(failed: {e})"


    def status():
        units = running()
        if units:
            rate = units[0].split("@")[1].split(".")[0]
            print(f"Tunnel ON: {units[0]} (Brutal download {rate} Mbit/s, upload ${toString upMbit} Mbit/s)")
            rule = subprocess.run([IP, "rule", "show", "priority", "100"], capture_output=True, text=True).stdout.strip()
            print("Outer path:", "via 5G (k4)" if rule else "normal default route")
        else:
            print("Tunnel OFF")
        print("Public IPv4:", public_ip())


    def on(down):
        for u in running():
            subprocess.run([SYSTEMCTL, "stop", u], check=True)
        subprocess.run([SYSTEMCTL, "start", f"k4-tunnel@{down}.service"], check=True)
        for _ in range(20):  # wait for the TUN routes to appear
            if subprocess.run([IP, "link", "show", "k4tun"], capture_output=True).returncode == 0:
                break
            time.sleep(0.5)
        time.sleep(1)
        status()


    def off():
        for u in running():
            subprocess.run([SYSTEMCTL, "stop", u], check=True)
        status()


    def main():
        p = argparse.ArgumentParser(description="Tunnel the whole laptop through nh2.me (Hysteria2), e.g. for fast downloads over k4's 5G.")
        sub = p.add_subparsers(dest="cmd")
        p_on = sub.add_parser("on", help="start (or restart) the tunnel")
        p_on.add_argument("down", nargs="?", type=int, default=DEFAULT_DOWN,
                          help=f"download rate in Mbit/s; keep it below the current 5G capacity (default {DEFAULT_DOWN})")
        sub.add_parser("off", help="stop the tunnel")
        sub.add_parser("status", help="show tunnel state and public IP")
        args = p.parse_args()
        if args.cmd == "on":
            if not 1 <= args.down <= 1000:
                sys.exit("down must be 1-1000 Mbit/s")
            on(args.down)
        elif args.cmd == "off":
            off()
        else:
            status()


    main()
  '';
in
{
  environment.systemPackages = [ k4-tunnel ];

  # Replies from the tunnel arrive on `k4tun`, but the main table routes those
  # source addresses via Ethernet/Wi-Fi, so strict reverse-path filtering drops them.
  # "loose" still drops packets whose source isn't routable at all.
  networking.firewall.checkReversePath = "loose";
  # Hysteria's TUN stack hands intercepted connections back to itself through `k4tun`;
  # only tunnel traffic arrives there (no unsolicited inbound from the internet).
  networking.firewall.trustedInterfaces = [ "k4tun" ];

  systemd.services."k4-tunnel@" = {
    description = "Hysteria2 tunnel to nh2.me, download %i Mbit/s (k4-tunnel)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStartPre = "+${k4-tunnel-route}/bin/k4-tunnel-route up"; # `+`: as root
      ExecStart = "${k4-tunnel-client}/bin/k4-tunnel-client %i";
      ExecStopPost = "+${k4-tunnel-route}/bin/k4-tunnel-route down";
      DynamicUser = true;
      RuntimeDirectory = "k4-tunnel";
      LoadCredential = "password:/var/lib/k4-tunnel-secret/password";
      AmbientCapabilities = [ "CAP_NET_ADMIN" ]; # TUN device, routes, rules
      CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
      Restart = "on-failure";
      RestartSec = 3;
    };
  };

  security.polkit.extraConfig = ''
    // Let `wheel` users run `k4-tunnel on/off` without a password.
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          /^k4-tunnel@[0-9]+\.service$/.test(action.lookup("unit")) &&
          subject.isInGroup("wheel")) {
        return polkit.Result.YES;
      }
    });
  '';
}
