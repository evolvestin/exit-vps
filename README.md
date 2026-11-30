# Personal exit VPS installer

Installs one personal VLESS/TCP/REALITY cascade node on an ordinary VPS. The host keeps its normal default route; the installer does not configure routing, NAT, WireGuard, or unrelated Docker services.

## One-command install

On Ubuntu 24.04/26.04 or Debian 12/13, amd64/arm64:

```sh
curl -fsSL https://raw.githubusercontent.com/evolvestin/exit-vps/main/bootstrap.sh | sudo bash -s -- --address YOUR_SERVER_IP
```

The installer audits the host before changing anything: OS, architecture, RAM/disk, listening TCP/UDP ports, active services, Docker published ports, x-ui/Xray ownership, the subscription listener, Nginx, and certificate-management state. A recognized native 3x-ui installation is reused: versions below v3.10.2 are upgraded in place, while v3.10.2 or newer is kept. If an older interactive installation has no private installer credentials file, the script creates a dedicated root-only, node-sync-scoped API token through the x-ui CLI without changing the panel password. Actual port conflicts and unmanaged Nginx configurations are refused. It never stops unrelated services or containers.

### Existing 3x-ui behavior

- `--check` is read-only. For a recognized installed 3x-ui it reports the detected version and whether the install will upgrade or reuse it; it does not install packages, alter settings, or change services.
- With no native 3x-ui binary, install the pinned v3.10.2 release. If a native binary is present but its version cannot be read, stop before changing the host.
- For versions below v3.10.2, run the pinned official installer to upgrade in place. For v3.10.2 or newer, keep the installed version. The existing database and panel settings are preserved by the official upgrade path.
- A preinstalled x-ui/Xray is not rejected solely because `/etc/exit-vps/provision.json` does not exist. TCP/443 can be reused when the x-ui service is active and Xray owns the listener; the provisioner then checks that the port is not owned by another inbound before adding the managed inbound.
- If `/etc/x-ui/install-result.env` has no exit-node API token, read panel port/base path from the native CLI and issue a dedicated `node-sync` token named `exit-vps`. Store it in that file with root ownership and mode `0600`; do not reset the panel username/password. The provisioner uses that token for the 3x-ui API.
- Unmanaged Nginx configurations and actual port conflicts still stop installation. The installer does not take them over.

### Validation status

The published implementation was checked with Bash syntax parsing, Python bytecode compilation for `preflight.py` and `provision.py`, and `git diff --check`. The preinstalled-x-ui upgrade/reuse flow has not yet been exercised end to end on a VPS. No live VPS was changed as part of this code/documentation update.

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

## Installer cleanup

On success, an ordinary error, or SIGINT/SIGTERM, the installer removes its downloaded bootstrap source under `/run/exit-vps-bootstrap.*`, its work files and logs under `/run/exit-vps-installer`, the pinned 3x-ui installer archive/checksum and temporary `x-ui-temp.<pid>` wrapper it started, and known interrupted provisioner `.tmp` files. The temporary installer directory is removed when empty. At the start of a later run, stale 3x-ui wrappers are removed only when their recorded PID is no longer running; matching archive files are then removed too. A live updater's wrapper/archive is left alone.

Required runtime data stays in place: `/etc/exit-vps` state and node label, `/etc/x-ui/install-result.env`, x-ui settings/database, Nginx configuration, acme.sh configuration/renewal job, and `/root/cert/ip`. SIGKILL or sudden power loss cannot run shell cleanup; the next run cleans recognized stale files. Bootstrap source lives in `/run`, which the OS clears at reboot. The installer does not sweep unrelated system caches or files.

## Upstream

The installer uses the official [3x-ui v3.10.2 installer](https://github.com/MHSanaei/3x-ui/blob/v3.10.2/README.md).
