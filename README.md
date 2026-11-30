# Personal exit VPS installer

A guarded installer for one personal VLESS/TCP/REALITY exit node using 3x-ui/Xray. The VPS remains an ordinary host using its existing default route. The installer does not configure routing, NAT, a VPN gateway, or unrelated containers and services.

## One-command install

Run as root on a supported server (Ubuntu 24.04/26.04 or Debian 12/13, amd64/arm64):

```sh
curl -fsSL https://raw.githubusercontent.com/evolvestin/exit-vps/main/bootstrap.sh | sudo bash -s -- \
  --address YOUR_SERVER_IP \
  --server-name YOUR_REALITY_SNI \
  --reality-target REACHABLE_TLS_HOST:443
```

Choose a REALITY SNI and a real TLS target reachable from that VPS. The defaults use inbound TCP port 443; change it with `--port PORT` if that port is occupied. The installer checks the requested port and existing services before it installs packages or changes firewall rules. It refuses unmanaged existing x-ui/Xray installations, occupied ports, unsupported systems, insufficient resources, and an unreachable TLS target.

The checks report listening TCP/UDP sockets, running systemd services, Docker published ports, UFW state, disk/RAM, OS/architecture, existing x-ui/Xray state, and the REALITY TLS target. Provider firewalls are not visible from inside a VPS: allow SSH and the selected inbound TCP port in the hosting provider's firewall before connecting clients.

## What it installs

- Pinned upstream 3x-ui v3.10.2 and its Xray service.
- One VLESS/TCP/REALITY inbound on the selected TCP port.
- A 3x-ui admin panel bound to loopback only; access it with an SSH tunnel.
- The separate 3x-ui subscription listener is also bound to loopback, so it does not open an extra public port.
- Root-only server state and client profile under `/etc/exit-vps/`.
- A systemd-enabled service with restart-on-failure. The installer verifies it is enabled and active, checks the inbound listener and confirms the admin panel and subscription listener are loopback-only.

If UFW is already active, it adds an allow rule only for the selected inbound port. If UFW is inactive, the installer leaves it unchanged. It does not reboot the server or stop unrelated services.

## Read-only preflight

To inspect a server without installing packages or changing its state, download the repository and run:

```sh
sudo bash ops/exit-vps/install.sh --check \
  --address YOUR_SERVER_IP \
  --server-name YOUR_REALITY_SNI \
  --reality-target REACHABLE_TLS_HOST:443
```

The one-command install always runs these same checks before making changes.

## Client profile and reboot check

The client profile is `/etc/exit-vps/outbound.json`, mode `0600`. Transfer it only over a protected channel; do not paste it into chat, shell history, or logs.

The script enables the systemd service, but it does not reboot a live VPS automatically. After a planned reboot, verify persistence with:

```sh
systemctl is-enabled x-ui
systemctl is-active x-ui
systemctl show x-ui -p Restart
ss -lnt
```

## Upstream

The installer uses the official [3x-ui v3.10.2 installer](https://github.com/MHSanaei/3x-ui/blob/v3.10.2/README.md). Review the scripts before running them on a server that contains important workloads.