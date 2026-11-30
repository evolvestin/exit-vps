# Personal exit VPS installer

Installs one personal VLESS/TCP/REALITY cascade node on an ordinary VPS. The host keeps its normal default route; the installer does not configure routing, NAT, WireGuard, or unrelated Docker services.

## One-command install

On Ubuntu 24.04/26.04 or Debian 12/13, amd64/arm64:

```sh
curl -fsSL https://raw.githubusercontent.com/evolvestin/exit-vps/main/bootstrap.sh | sudo bash -s -- --address YOUR_SERVER_IP
```

The installer audits the host before changing anything: OS, architecture, RAM/disk, listening TCP/UDP ports, active services, Docker published ports, x-ui/Xray ownership, the subscription listener, Nginx, and certificate-management state. A recognized native 3x-ui installation is reused: versions below v3.10.2 are upgraded in place, while v3.10.2 or newer is kept. If an older interactive installation has no private installer credentials file, the script creates a dedicated root-only, node-sync-scoped API token through the x-ui CLI without changing the panel password. Actual port conflicts and unmanaged Nginx configurations are refused. It never stops unrelated services or containers.

The only required input is the public IPv4 address. TCP/443 carries VLESS/REALITY. TCP/80 serves ACME HTTP validation and redirects browsers to HTTPS. The hosting provider firewall must allow inbound TCP/80 and TCP/443; the script opens those ports in UFW only if UFW is already active.

## Browser placeholder and TLS

The Xray REALITY inbound forwards ordinary browser TLS to a local Nginx placeholder on `127.0.0.1:8443`, matching the cascade entry node. Nginx redirects HTTP on port 80 to HTTPS; the HTTPS placeholder returns the same HTTP 500 status as Moscow. The installer invokes the built-in “Get SSL for IP Address” workflow in pinned 3x-ui v3.10.2, checks the issued certificate's IP SAN, and configures the 3x-ui-managed acme.sh renewal job with an Nginx reload hook. IP certificates are short-lived (about six days), so the acme.sh cron job is required.

`ops/exit-vps/placeholder.html` is the Moscow Cloudflare-style 500 placeholder template. The visitor IP is returned by the local Nginx endpoint from Xray's PROXY-protocol header, so it is the source address that connected to this VPS rather than a separate third-party IP lookup. The location text comes from a one-time country lookup for the VPS IP during installation; the page does not perform geolocation requests.

Edit `node-name.txt` beside `bootstrap.sh` to customize the node label used in installer output; the current value is `cdn-france 2`. The node label is kept out of the original placeholder. The detected country is rendered into the page at install time and stored in `/etc/exit-vps/location.txt`, so rerunning the installer does not repeat the lookup.

## State and cascade profile

The existing UUID, REALITY keypair, and short ID are preserved when adding the browser fallback. Root-only state and the client profile remain under `/etc/exit-vps/`; transfer `outbound.json` to the entry VPS only over a protected channel. The admin panel and subscription listener stay loopback-only.

## Read-only preflight

```sh
sudo bash ops/exit-vps/install.sh --check --address YOUR_SERVER_IP
```

## Reboot persistence

Nginx and x-ui are enabled in systemd; acme.sh renewal is scheduled by the root cron job managed by 3x-ui. The installer verifies the services and renewal job. It does not reboot a live server; a planned reboot acceptance should verify TCP/80, TCP/443, the page, certificate, and the same client identity afterward.

## Upstream

The installer uses the official [3x-ui v3.10.2 installer](https://github.com/MHSanaei/3x-ui/blob/v3.10.2/README.md).
