{
  config,
  lib,
  pkgs,
  ...
}:

# qBittorrent (with qui, its web UI), Transmission and Deluge, all in the
# VPN namespace (vpn.nix). Each client saves to its own folder in the media
# folder, as the media group, so another stack that mounts the same folder
# (Sonarr, Radarr) can hardlink what it imports. The homelab daemon's host
# module gives the media group the folder's gid and opens the routes' ports.
#
# All three run by default. A client you don't want is disabled on the
# stack's page (Disable in the unit's menu), which the health check skips.

let
  nsPath = "/run/netns/vpn";
  vethNs = "10.200.0.2";
  media = "/pool/media";

  # What every client unit shares: it runs in the namespace, stops with the
  # tunnel and resolves names through the tunnel's DNS. Each client also
  # makes files the media group can write (a umask of 0002), so an import
  # can hardlink them.
  inVpn = {
    after = [ "vpn.service" ];
    bindsTo = [ "vpn.service" ];
    serviceConfig = {
      NetworkNamespacePath = nsPath;
      BindReadOnlyPaths = [ "/run/vpn/resolv.conf:/etc/resolv.conf" ];
    };
  };

  qbProfile = "/var/lib/qbittorrent";
  qbConfigTrigger = pkgs.writeText "qbittorrent-config-trigger" (
    builtins.toJSON config.services.qbittorrent.serverConfig
  );

  # Trust only this stack's gateway (/32), read at start from HOMELAB_GATEWAY.
  # If HOMELAB_GATEWAY is missing or empty (a core older than it), fall back
  # to 10.99.0.0/16.
  gatewayCidr = ''
    cidr="''${HOMELAB_GATEWAY:+''${HOMELAB_GATEWAY}/32}"
    : "''${cidr:=10.99.0.0/16}"
  '';
  quiSecret = "/var/lib/qui-secret/session-secret";

  delugeConfig = "/var/lib/deluge/.config/deluge";
in
{
  users.groups.media = { };

  systemd.tmpfiles.rules = [
    "d ${qbProfile} 0750 qbittorrent media -"
    "d ${media}/qbittorrent 2775 qbittorrent media -"
    "d ${media}/deluge 2775 deluge media -"
  ];

  # ── qBittorrent ─────────────────────────────────────────────────────────
  services.qbittorrent = {
    enable = true;
    group = "media";
    profileDir = qbProfile;
    webuiPort = 8080;
    openFirewall = false;
    extraArgs = [ "--confirm-legal-notice" ];
    serverConfig = {
      LegalNotice.Accepted = true;
      Preferences = {
        WebUI = {
          Address = vethNs;
          # Only the stack reaches the WebUI, over the veth: qui, and the
          # socket proxy that linked stacks come through.
          AuthSubnetWhitelistEnabled = true;
          AuthSubnetWhitelist = "10.200.0.0/30";
        };
        Connection = {
          UPnP = false; # a forwarded port comes from NAT-PMP
          Interface = "wg0";
          InterfaceName = "wg0";
        };
        Bittorrent = {
          DHT = false;
          PeX = false;
          LSD = false;
        };
        Downloads = {
          SavePath = "${media}/qbittorrent/";
          TempPath = "${media}/qbittorrent/.incomplete/";
          TempPathEnabled = true;
        };
        AutoTMM = {
          Enabled = true;
          DefaultSavePath = "${media}/qbittorrent/";
        };
        General.Locale = "en";
      };
    };
  };
  systemd.services.qbittorrent = lib.mkMerge [
    inVpn
    {
      restartTriggers = [ qbConfigTrigger ];
      serviceConfig = {
        Restart = "on-failure";
        UMask = "0002";
      };
    }
  ];

  # ── qui, the qBittorrent web UI ─────────────────────────────────────────
  users.users.qui.extraGroups = [ "media" ];

  # QUI_SESSION_SECRET when it is set, else a secret made at the first start
  # and kept.
  systemd.services.qui-secret = {
    description = "Choose qui's session secret";
    before = [ "qui.service" ];
    requiredBy = [ "qui.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "qui-secret";
      StateDirectoryMode = "0700";
    };
    script = ''
      set -eu
      umask 077
      if [ -s /run/secrets/QUI_SESSION_SECRET ]; then
        cp /run/secrets/QUI_SESSION_SECRET ${quiSecret}.tmp
      elif [ -s ${quiSecret} ]; then
        exit 0
      else
        ${pkgs.openssl}/bin/openssl rand -hex 32 > ${quiSecret}.tmp
      fi
      mv ${quiSecret}.tmp ${quiSecret}
    '';
  };

  services.qui = {
    enable = true;
    # The module hands this to qui through LoadCredential, so a file only
    # root reads is enough.
    secretFile = quiSecret;
    settings = {
      host = "0.0.0.0";
      port = 7476;
      checkForUpdates = false; # nix manages the version
      logLevel = "INFO";
      # No login of its own: only the stack itself and Caddy on the stack's
      # gateway connect. authDisabledAllowedCIDRs is appended to config.toml
      # at start from HOMELAB_GATEWAY.
      authDisabled = true;
      I_ACKNOWLEDGE_THIS_IS_A_BAD_IDEA = true;
    };
  };
  systemd.services.qui.serviceConfig = {
    BindPaths = [ media ];
    ReadWritePaths = [ media ];
    ExecStartPre = lib.mkAfter [
      (pkgs.writeShellScript "qui-trusted-cidrs" ''
        set -eu
        ${gatewayCidr}
        printf 'authDisabledAllowedCIDRs = ["127.0.0.1/32", "10.200.0.0/30", "%s"]\n' "$cidr" >> /var/lib/qui/config.toml
      '')
    ];
  };

  # The one qBittorrent instance, put into qui's database on every start.
  systemd.services.qui-instance = {
    description = "Declare the qBittorrent instance in qui";
    after = [ "qui.service" ];
    wantedBy = [ "qui.service" ];
    path = [
      pkgs.curl
      pkgs.jq
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      API=http://127.0.0.1:7476
      body='{"name":"qBittorrent","host":"http://${vethNs}:8080","tlsSkipVerify":false,"hasLocalFilesystemAccess":true}'
      existing=$(curl -fsS --retry 30 --retry-connrefused --retry-delay 1 "$API/api/instances")
      id=$(jq -r '.[] | select(.name=="qBittorrent") | .id' <<<"$existing")
      if [ -n "$id" ]; then
        curl -fsS -X PUT "$API/api/instances/$id" -H 'content-type: application/json' -d "$body" >/dev/null
      else
        curl -fsS -X POST "$API/api/instances" -H 'content-type: application/json' -d "$body" >/dev/null
      fi
    '';
  };

  # ── Transmission ────────────────────────────────────────────────────────
  services.transmission = {
    enable = true;
    package = pkgs.transmission_4;
    group = "media";
    downloadDirPermissions = "2775";
    settings = {
      download-dir = "${media}/transmission";
      incomplete-dir = "${media}/transmission/.incomplete";
      incomplete-dir-enabled = true;
      umask = "002";
      # The RPC and web UI answer on the veth only, without a login: only
      # the stack reaches them (Caddy and linked stacks through the proxy).
      rpc-bind-address = vethNs;
      rpc-port = 9091;
      rpc-whitelist-enabled = true;
      rpc-whitelist = "127.0.0.1,10.200.0.1";
      # Caddy and linked stacks send their own names as Host.
      rpc-host-whitelist-enabled = false;
      port-forwarding-enabled = false; # a forwarded port comes from NAT-PMP
      peer-port-random-on-start = false;
      dht-enabled = false;
      pex-enabled = false;
      lpd-enabled = false;
    };
  };
  # nixpkgs' transmission-setup makes the download folders, but nothing
  # pulls it in.
  systemd.services.transmission = lib.mkMerge [
    inVpn
    {
      requires = [ "transmission-setup.service" ];
      after = [ "transmission-setup.service" ];
      serviceConfig = {
        Restart = "on-failure";
        # nixpkgs runs Transmission in a RootDirectory= of its own. In a
        # stack's container systemd can't set one up (it fails on the
        # read-only /run/host), so it runs in the stack's root like the
        # other clients.
        RootDirectory = lib.mkForce "";
      };
    }
  ];

  # ── Deluge ──────────────────────────────────────────────────────────────
  # The daemon's RPC answers on 127.0.0.1 in the namespace only; the web UI
  # on the veth. The web UI asks for a password, `deluge` until you change
  # it.
  services.deluge = {
    enable = true;
    group = "media";
    web.enable = true;
  };
  systemd.services.deluged = lib.mkMerge [
    inVpn
    {
      serviceConfig = {
        ExecStart = lib.mkForce "${config.services.deluge.package}/bin/deluged --do-not-daemonize --config ${delugeConfig} --ui-interface 127.0.0.1";
        Restart = lib.mkForce "on-failure";
      };
    }
  ];
  systemd.services.delugeweb = lib.mkMerge [
    inVpn
    {
      serviceConfig = {
        ExecStart = lib.mkForce "${config.services.deluge.package}/bin/deluge-web --do-not-daemonize --config ${delugeConfig} --interface ${vethNs} --port 8112";
        Restart = "on-failure";
      };
    }
  ];

  # Deluge keeps its settings in its own files, so the ones the stack needs
  # are set through its console once the daemon answers.
  systemd.services.deluge-settings = {
    description = "Set Deluge's download folder and turn off its own discovery";
    after = [ "deluged.service" ];
    bindsTo = [ "deluged.service" ];
    wantedBy = [ "deluged.service" ];
    environment.HOME = "/var/lib/deluge";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "deluge";
      Group = "media";
      NetworkNamespacePath = nsPath;
    };
    script = ''
      set -eu
      console() { ${config.services.deluge.package}/bin/deluge-console -c ${delugeConfig} "$@"; }
      for attempt in $(seq 1 30); do
        console "config download_location" >/dev/null 2>&1 && break
        [ "$attempt" = 30 ] && { echo "Deluge did not answer within 60s" >&2; exit 1; }
        sleep 2
      done
      console "config --set download_location ${media}/deluge"
      console "config --set move_completed False"
      console "config --set outgoing_interface wg0"
      for key in dht upnp natpmp lsd utpex; do
        console "config --set $key False"
      done
    '';
  };
}
