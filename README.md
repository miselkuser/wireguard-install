# wireguard-install

Lightweight, interactive WireGuard installer that provisions a server and its first client on common Linux distributions (Debian/Ubuntu, RHEL/Alma/Rocky/Amazon Linux/Fedora, Arch). It sets up a single interface, generates keys, writes server/client configs, enables forwarding, and prints a QR code for quick mobile import.

## Requirements
- Root privileges and `systemd`
- Working `iptables` (the script manages rules directly) and kernel WireGuard support
- Network access to install packages and fetch your public IP

## Usage
```bash
curl -O https://raw.githubusercontent.com/<your-org>/wireguard-install/main/wireguard-install.sh
chmod +x wireguard-install.sh
sudo ./wireguard-install.sh
```

The installer will prompt you for:
- VPN subnet: 10.8.0.0/24 (default), 10.9.0.0/24, or 192.168.100.0/24; it refuses a subnet already present in the routing table
- AllowedIPs: full-tunnel (`0.0.0.0/0`, default) or split-tunnel (VPN subnet only)
- Listen port (default 51820)
- MTU (default 1420)
- Client name (default `client`)
- Public endpoint (auto-detected via api.ipify.org, editable)
- Client DNS (default 1.1.1.1)
- Whether to block traffic between VPN clients (peer isolation)

On completion it writes:
- Server config: `/etc/wireguard/wg0.conf`
- Client config: `/etc/wireguard/clients/<client>.conf` (mode 600), plus an ANSI QR if `qrencode` is available
- Keys: `/etc/wireguard/keys` (umask 077 enforced)

## Credits
- Script structure and flow are inspired by the community-maintained https://github.com/angristan/openvpn-install project.

## Important behavior
- Uses raw `iptables` PostUp/PostDown; it does not manage `firewalld`/`ufw` rules beyond warning you. Open/allow UDP `$WG_PORT` yourself if needed.
- Enables IPv4 forwarding system-wide (`/etc/sysctl.d/99-wireguard.conf`).
- Peer-to-peer traffic is allowed by default; choose the isolation prompt to insert a drop rule for wg↔wg forwarding.
- MTU defaults to 1420 (safe for most WANs); lower it if you run over PPPoE or nested tunnels to avoid fragmentation.
- Client DNS is configurable (default `1.1.1.1`); edit generated client configs if you need internal resolvers or split-DNS.
- Keys live in `/etc/wireguard/keys` (mode 600, umask 077); `SaveConfig=false` prevents runtime mutations of `wg0.conf`.

## Managing clients and removal
- Run the script again when `wg0.conf` exists to add another client or remove WireGuard entirely.
- Removal stops and disables `wg-quick@wg0`, brings the `wg0` interface down, deletes `/etc/wireguard`, and uninstalls WireGuard/qrencode packages for your distro.

## Notes and limitations
- IPv4 only; IPv6 peers and routes are not configured.
- Assumes direct `iptables` management; if `firewalld` or `ufw` is active you will be prompted before continuing. A peer isolation option inserts a drop rule to block client-to-client traffic.
- Default DNS for clients is configurable at install time (default `1.1.1.1`).
