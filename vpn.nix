{ lib, pkgs, ... }:

# The WireGuard tunnel every client uses. The stack builds a network
# namespace `vpn` whose only way out is the tunnel, and the clients run in
# it (stack.nix). A veth pair joins the namespace to the stack: the stack
# reaches the clients at 10.200.0.2, and socket proxies on the stack's own
# address pass their web ports on, so Caddy and linked stacks reach them.
#
# The kill switch is the routing: inside the namespace the only routes are
# the default route through wg0 and the veth's /30. With the tunnel down or
# gone there is no route out, and stopping vpn.service stops the clients.
#
# The tunnel's settings are the stack's variables: the private key a secret,
# the rest settings, all read when the tunnel comes up (the base module gives
# every service /run/secrets/env).
#
# Inside the stack's user namespace `ip netns exec` and `ip -n` fail (they
# remount /sys), so commands run in the namespace through nsenter.

let
  ns = "vpn";
  nsPath = "/run/netns/${ns}";
  vethHost = "10.200.0.1/30";
  vethNs = "10.200.0.2";
  # The tunnel's resolv.conf and the forwarded port, kept while vpn.service
  # is up.
  runDir = "/run/vpn";
  portFile = "${runDir}/forwarded-port";
  inNs = "${pkgs.util-linux}/bin/nsenter --net=${nsPath}";
  delugeConfig = "/var/lib/deluge/.config/deluge";

  # Each client's web port, passed on from the stack's address to the
  # namespace.
  proxies = {
    qbittorrent = 8080;
    transmission = 9091;
    deluge = 8112;
  };
in
lib.mkMerge [
  {
    environment.systemPackages = [
      pkgs.wireguard-tools
      pkgs.libnatpmp
    ];

    # The namespace, the tunnel and the veth. Stopping it removes the
    # namespace, which takes wg0 and both veth ends with it.
    systemd.services.vpn = {
      description = "WireGuard namespace for the BitTorrent clients";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.iproute2
        pkgs.wireguard-tools
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = "vpn";
        RuntimeDirectoryPreserve = true;
        ExecStop = "-${pkgs.iproute2}/bin/ip netns del ${ns}";
      };
      script = ''
        set -eu
        : "''${VPN_ADDRESS:?set VPN_ADDRESS on the stack}" "''${VPN_DNS:?set VPN_DNS on the stack}"
        : "''${VPN_PEER_PUBLIC_KEY:?set VPN_PEER_PUBLIC_KEY on the stack}" "''${VPN_ENDPOINT:?set VPN_ENDPOINT on the stack}"
        printf 'nameserver %s\n' "$VPN_DNS" > ${runDir}/resolv.conf
        ip netns del ${ns} 2>/dev/null || true
        ip link del veth-host 2>/dev/null || true
        ip netns add ${ns}
        ip link add wg0 type wireguard
        ip link set wg0 netns ${ns}
        ${inNs} wg set wg0 private-key /run/secrets/VPN_PRIVATE_KEY \
          peer "$VPN_PEER_PUBLIC_KEY" endpoint "$VPN_ENDPOINT" allowed-ips 0.0.0.0/0 persistent-keepalive 25
        ${inNs} ip address add "$VPN_ADDRESS" dev wg0
        ${inNs} ip link set wg0 up
        ${inNs} ip link set lo up
        ${inNs} ip route add default dev wg0
        ip link add veth-host type veth peer name veth-vpn
        ip link set veth-vpn netns ${ns}
        ip address add ${vethHost} dev veth-host
        ip link set veth-host up
        ${inNs} ip address add ${vethNs}/30 dev veth-vpn
        ${inNs} ip link set veth-vpn up
      '';
    };

    # NAT-PMP port forwarding, only when VPN_NATPMP_GATEWAY is set. A mapping
    # lasts 60 s and is renewed every 45 s; the mapped port goes to
    # ${portFile}, which torrent-port-sync applies. Four failed renewals in a
    # row mean the tunnel is gone: the namespace is rebuilt, which restarts the
    # clients with it.
    systemd.services.vpn-port-forward = {
      description = "Keep the VPN's NAT-PMP port forward open";
      after = [ "vpn.service" ];
      bindsTo = [ "vpn.service" ];
      wantedBy = [ "vpn.service" ];
      unitConfig.ConditionPathExists = "/run/secrets/VPN_NATPMP_GATEWAY";
      path = [
        pkgs.libnatpmp
        pkgs.gnugrep
        pkgs.systemd
      ];
      serviceConfig = {
        NetworkNamespacePath = nsPath;
        Restart = "always";
        RestartSec = 10;
      };
      script = ''
        gw=$(cat /run/secrets/VPN_NATPMP_GATEWAY)
        fails=0
        while true; do
          out=$(natpmpc -g "$gw" -a 1 0 udp 60 && natpmpc -g "$gw" -a 1 0 tcp 60) || out=""
          port=$(printf '%s\n' "$out" | grep -o 'Mapped public port [0-9]*' | grep -o '[0-9]*$' | tail -1)
          if [ -n "$port" ]; then
            fails=0
            if [ "$(cat ${portFile} 2>/dev/null)" != "$port" ]; then
              echo "$port" > ${portFile}.tmp && mv ${portFile}.tmp ${portFile}
              echo "forwarded port is $port"
            fi
          else
            fails=$((fails + 1))
            echo "NAT-PMP renewal failed ($fails in a row)"
            if [ "$fails" -ge 4 ]; then
              echo "rebuilding the tunnel"
              systemctl restart --no-block vpn.service
              exit 1
            fi
          fi
          sleep 45
        done
      '';
    };

    # The forwarded port goes to one client, VPN_PORT_CLIENT (qbittorrent
    # unless set): two clients can't listen on the same port. Run when the
    # port changes and when a client starts; a client that is disabled or not
    # running is left alone.
    systemd.paths.torrent-port-sync = {
      description = "Watch the forwarded port";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathChanged = portFile;
        Unit = "torrent-port-sync.service";
      };
    };
    systemd.services.torrent-port-sync = {
      description = "Apply the forwarded port to the chosen client";
      after = [
        "qbittorrent.service"
        "transmission.service"
        "deluged.service"
      ];
      wantedBy = [
        "qbittorrent.service"
        "transmission.service"
        "deluged.service"
      ];
      startLimitBurst = 20;
      startLimitIntervalSec = 60;
      path = [
        pkgs.curl
        pkgs.gnugrep
        pkgs.systemd
        pkgs.transmission_4
        pkgs.util-linux
      ];
      serviceConfig.Type = "oneshot";
      script = ''
        set -eu
        [ -r ${portFile} ] || { echo "no forwarded port yet"; exit 0; }
        PORT=$(cat ${portFile})
        case "$PORT" in "" | *[!0-9]*) echo "invalid port: '$PORT'" >&2; exit 1 ;; esac
        client=$(cat /run/secrets/VPN_PORT_CLIENT 2>/dev/null || echo qbittorrent)
        case "$client" in
          qbittorrent) unit=qbittorrent.service ;;
          transmission) unit=transmission.service ;;
          deluge) unit=deluged.service ;;
          *) echo "VPN_PORT_CLIENT is '$client': use qbittorrent, transmission or deluge" >&2; exit 1 ;;
        esac
        systemctl is-active --quiet "$unit" || { echo "$unit is not running, port $PORT not applied"; exit 0; }

        # Wait up to a minute for the client to answer.
        wait_for() {
          for attempt in $(seq 1 30); do
            "$@" >/dev/null 2>&1 && return 0
            sleep 2
          done
          echo "$client did not answer within 60s" >&2
          exit 1
        }

        case "$client" in
          qbittorrent)
            API=http://${vethNs}:${toString proxies.qbittorrent}
            wait_for curl -fsS --max-time 2 "$API/api/v2/app/version"
            curl -fsS --data-urlencode "json={\"listen_port\":$PORT}" "$API/api/v2/app/setPreferences" >/dev/null
            APPLIED=$(curl -fsS "$API/api/v2/app/preferences" | grep -o '"listen_port":[0-9]*' | grep -o '[0-9]*$')
            ;;
          transmission)
            RPC=${vethNs}:${toString proxies.transmission}
            wait_for transmission-remote "$RPC" --session-info
            transmission-remote "$RPC" --port "$PORT" >/dev/null
            APPLIED=$(transmission-remote "$RPC" --session-info | grep -o 'Peer port: [0-9]*' | grep -o '[0-9]*$')
            ;;
          deluge)
            console() {
              nsenter --net=${nsPath} runuser -u deluge -- env HOME=/var/lib/deluge \
                ${pkgs.deluge-2_x}/bin/deluge-console -c ${delugeConfig} "$@"
            }
            wait_for console "config listen_ports"
            console "config --set random_port False" >/dev/null
            console "config --set listen_ports ($PORT, $PORT)" >/dev/null
            APPLIED=$(console "config listen_ports" | grep -o '[0-9]*' | head -1)
            ;;
        esac
        [ "$APPLIED" = "$PORT" ] || { echo "$client listens on $APPLIED after applying $PORT" >&2; exit 1; }
        echo "applied port $PORT to $client"
      '';
    };

    # qBittorrent's port has no route, so the stack opens it for linked
    # stacks itself. The routes' ports are opened by the host.
    networking.firewall.allowedTCPPorts = [ proxies.qbittorrent ];
  }

  # The clients' web ports on the stack's own address, passed on to the
  # namespace. Caddy reaches Transmission and Deluge through their routes;
  # a linked stack (Sonarr, Radarr) reaches all three on these ports.
  {
    systemd.sockets = lib.mapAttrs' (
      name: port:
      lib.nameValuePair "proxy-${name}" {
        description = "Listen for ${name} on port ${toString port}";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "0.0.0.0:${toString port}" ];
      }
    ) proxies;
    systemd.services = lib.mapAttrs' (
      name: port:
      lib.nameValuePair "proxy-${name}" {
        description = "Pass port ${toString port} on to ${name} in the VPN namespace";
        requires = [ "proxy-${name}.socket" ];
        after = [
          "proxy-${name}.socket"
          "vpn.service"
        ];
        serviceConfig.ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${vethNs}:${toString port}";
      }
    ) proxies;
  }
]
