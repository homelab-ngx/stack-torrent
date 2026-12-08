# stack-torrent

[qBittorrent](https://www.qbittorrent.org),
[Transmission](https://transmissionbt.com) and
[Deluge](https://deluge-torrent.org) behind one WireGuard VPN, as a stack
for [homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).
[qui](https://github.com/autobrr/qui) is the web UI for qBittorrent.

Everything is built from nixpkgs. Each client saves to its own folder in the
media folder: `qbittorrent/`, `transmission/` and `deluge/`.

## The VPN

The clients run in one network namespace whose only way out is the
WireGuard tunnel. Its only routes are the tunnel and a link to the rest of
the stack. When the tunnel is down, the clients have no network and nothing
leaves outside it. Stopping the tunnel stops the clients.

The tunnel's settings are the `VPN_*` variables. Copy them from the
WireGuard config your VPN provider gives you. A WireGuard key can be used by
one tunnel at a time, so give this stack a config of its own.

With `VPN_NATPMP_GATEWAY` set, the stack asks the provider for a forwarded
port every 45 seconds. Four failed requests in a row rebuild the tunnel and
restart the clients. Two clients can't listen on one port, so the port goes
to the client in `VPN_PORT_CLIENT`, qBittorrent unless you set it. Without
`VPN_NATPMP_GATEWAY` there is no port forwarding.

The clients' own discovery is off: DHT, peer exchange, local peer discovery,
UPnP and NAT-PMP.

## The clients

All three run when the stack starts. To run fewer, disable the ones you
don't want on the stack's page (Disable in the unit's menu). The health
check skips a disabled unit, and it stays disabled after a restart.

- qBittorrent is `qbittorrent.service`. Disable `qui.service` with it.
- Transmission is `transmission.service`.
- Deluge is `deluged.service` and `delugeweb.service`. Disable both, or the
  web UI fails without its daemon.

Each client's web UI answers inside the stack only. The stack passes it on
from its own address, on qBittorrent's port 8080, Transmission's 9091 and
Deluge's 8112. Caddy serves Transmission and Deluge at their routes, and
qBittorrent through qui.

qBittorrent and Transmission ask for no login from inside the stack, so
anyone who can open `https://qui.<your domain>` or
`https://transmission.<your domain>` controls that client. Deluge's web UI
asks for a password, `deluge` until you change it under Preferences >
Interface.

## Sonarr and Radarr

Sonarr and Radarr, such as in
[stack-arr](https://github.com/homelab-ngx/stack-arr), run in a stack of
their own and reach the clients through a link. Link the two stacks with
`homelab stacks link add <arr stack> <this stack>`, or on the stack's page.
This stack's name is then its hostname. Installed as `torrent`, the clients
are:

| Client | Host | Port | Login |
| --- | --- | --- | --- |
| qBittorrent | `torrent` | 8080 | none |
| Transmission | `torrent` | 9091, URL base `/transmission/` | none |
| Deluge | `torrent` | 8112 | the web UI's password |

Imports hardlink instead of copying when both stacks mount the same media
folder at the same path, `/pool/media`, as stack-arr does. Set `MEDIA_DIR`
in both stacks to the same folder. A client reports a download at
`/pool/media/qbittorrent/...`, which Sonarr then finds at the same path, so
no remote path mapping is needed. Every client writes its files as the media
group with group write, which a hardlink from another stack needs.

## Getting started

1. Add the stack: `homelab stacks add github:homelab-ngx/stack-torrent`, or
   Add stack on the dashboard's Stacks page.
2. Set `MEDIA_DIR` to your media folder, the same one your Sonarr and
   Radarr stack uses.
3. Fill in the `VPN_*` variables.
4. Approve the grants and start the stack.
5. Disable the clients you don't want.
6. Link your Sonarr and Radarr stack to this one, and add the clients there
   as in the table above.

qui adds the qBittorrent instance itself. `QUI_SESSION_SECRET` is
optional: without it the stack makes a secret at the first start and keeps
it.

## Moving qBittorrent from stack-arr

Versions of stack-arr before `b5aa170` ran qBittorrent, qui and the VPN
themselves. Moving them here keeps your torrents, qui's settings and the
download folder. Downloads stop from step 2 until step 7.

To start with an empty qBittorrent instead, skip steps 4 to 6 except the
download folder's `chgrp` and `chmod`. Torrents left in the old
qBittorrent are then gone from Sonarr's and Radarr's queue, and their files
stay in the folder.

1. Note the download-client settings in Sonarr and Radarr: qBittorrent at
   `10.200.0.2`, port 8080.
2. Update stack-arr to a version without qBittorrent. Its old
   `/var/lib/qbittorrent` and `/var/lib/qui` stay in its root.
3. Add this stack. Set `MEDIA_DIR` to stack-arr's folder and the `VPN_*`
   variables to stack-arr's values.
4. Start this stack once, so it makes its users and folders, then stop it.
5. As root on the host, move `var/lib/qbittorrent` and `var/lib/qui` from
   stack-arr's root into this stack's root, replacing the new ones.
6. Give them to this stack's users, and the downloads to the media group.
   The commands are below.
7. Start this stack and link stack-arr's stack to it.
8. In Sonarr and Radarr, change qBittorrent's host to this stack's name,
   port 8080. The paths stay the same.
9. If you back up qBittorrent's and qui's folders, move them from
   stack-arr's backup to this stack's.

A stack's root is `machinectl show <stack> -p RootDirectory --value` while
it runs. Read the new users' ids while this stack runs, with
`homelab stacks shell torrent -- id qbittorrent` and `-- id qui`. The media
gid is the media folder's group. Then, with both stacks stopped:

```bash
old=<arr root>; new=<torrent root>
rm -rf "$new/var/lib/qbittorrent" "$new/var/lib/qui"
mv "$old/var/lib/qbittorrent" "$old/var/lib/qui" "$new/var/lib/"
chown -R <qbittorrent uid>:<media gid> "$new/var/lib/qbittorrent"
chown -R <qui uid>:<qui gid> "$new/var/lib/qui"
chgrp -R <media gid> <media folder>/qbittorrent
chmod -R g+rw <media folder>/qbittorrent
```

The last two lines matter for hardlinks: stack-arr's qBittorrent wrote files
in its own group, which Sonarr and Radarr in another stack can't hardlink.

<!-- manifest:start -->
<!-- Made from homelab-stack.json. Change the manifest, not these lines. -->

BitTorrent clients (qBittorrent, Transmission and Deluge) behind a WireGuard VPN.

## Services

- [VPN](https://www.wireguard.com) (`vpn.service`): WireGuard VPN tunnel that carries the BitTorrent clients' traffic.
- [qBittorrent](https://www.qbittorrent.org) (`qbittorrent.service`): Open-source BitTorrent client built on libtorrent.
- [qui](https://getqui.com) (`qui.service`): Web UI for qBittorrent with multi-instance management, automation and cross-seeding.
- [Transmission](https://transmissionbt.com) (`transmission.service`): BitTorrent client with a web interface.
- [Deluge](https://deluge-torrent.org) (`deluged.service`): BitTorrent client with a daemon and web interface.

## Grants

You approve each of these before the stack starts.

- Route: `qui.<your domain>` to port 7476 in the stack.
- Route: `transmission.<your domain>` to port 9091 in the stack.
- Route: `deluge.<your domain>` to port 8112 in the stack.
- Storage: the folder in `MEDIA_DIR`, at `/pool/media` in the stack, read-write.

## Variables

| Name | Kind | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `MEDIA_DIR` | path | yes |  | The media tree, the same folder your Sonarr and Radarr stack mounts, so imports hardlink. Each client saves to its own folder in it: qbittorrent/, transmission/ and deluge/. Its group becomes the stack's media group, which every client uses. |
| `VPN_PRIVATE_KEY` | secret | yes |  | The WireGuard private key from your VPN provider's config (its PrivateKey line). |
| `VPN_ADDRESS` | env | yes |  | The tunnel address from the provider's config (Address), such as 10.2.0.2/32. |
| `VPN_DNS` | env | yes |  | The DNS server inside the tunnel (DNS in the provider's config), such as 10.2.0.1. |
| `VPN_PEER_PUBLIC_KEY` | env | yes |  | The server's public key (PublicKey under [Peer]). |
| `VPN_ENDPOINT` | env | yes |  | The server's address and port (Endpoint under [Peer]), such as 203.0.113.7:51820. |
| `VPN_NATPMP_GATEWAY` | env | no |  | For a provider with NAT-PMP port forwarding (ProtonVPN: 10.2.0.1): the gateway to ask. The forwarded port goes to the client in VPN_PORT_CLIENT. Unset: no port forwarding. |
| `VPN_PORT_CLIENT` | env | no |  | The client the forwarded port goes to: qbittorrent, transmission or deluge. Unset: qbittorrent. |
| `QUI_SESSION_SECRET` | secret | no |  | Signs qui's sessions. Unset: the stack makes one at the first start and keeps it. |

## Backup

The stack recommends these folders. None is backed up until you add it to a backup.

- qBittorrent settings and torrents: `/var/lib/qbittorrent` in the stack.
  - Without `/qBittorrent/cache/**`. Temporary files.
- qui settings: `/var/lib/qui` in the stack.
  - Without `/tracker-icons/**`. Tracker icons. They download again.
- qui session secret: `/var/lib/qui-secret` in the stack.
- Transmission settings and torrents: `/var/lib/transmission` in the stack.
- Deluge settings and torrents: `/var/lib/deluge` in the stack.

## Health

An update is kept when all of this holds, and rolled back when it does not.

- `vpn.service` is active.
- `qbittorrent.service` is active.
- `qui.service` is active.
- `transmission.service` is active.
- `deluged.service` is active.
- `delugeweb.service` is active.

Manifest version 1.1, built with nixpkgs `nixos-unstable`. Runs on [homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

<!-- manifest:end -->

## License

MIT, see [LICENSE](LICENSE).
