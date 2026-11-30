#!/usr/bin/env python3
"""Read-only safety and resource preflight for a personal exit VPS."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

STATE = Path('/etc/exit-vps')
MANAGED_NGINX = Path('/etc/nginx/conf.d/exit-vps.conf')
MIN_XUI_VERSION = (3, 10, 2)


def run(args, timeout=12):
    try:
        return subprocess.run(args, check=False, capture_output=True, text=True,
                              timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None


def port_of(endpoint):
    try:
        return int(endpoint.rsplit(':', 1)[1].rstrip(']'))
    except (IndexError, ValueError):
        return None


def listeners():
    result = run(['ss', '-H', '-lntup'])
    if result is None or result.returncode:
        return [], ['ss is unavailable; cannot inspect listening sockets']
    rows = []
    for line in result.stdout.splitlines():
        fields = line.split()
        if len(fields) >= 5:
            rows.append((fields[0], port_of(fields[4]), fields[4], line.strip()))
    return rows, []


def docker_ports():
    if not shutil.which('docker'):
        return [], []
    result = run(['docker', 'ps', '-q'], timeout=15)
    if result is None or result.returncode:
        return [], ['Docker is installed but its daemon could not be queried']
    identifiers = list(filter(None, result.stdout.splitlines()))
    if not identifiers:
        return [], []
    inspected = run(['docker', 'inspect', *identifiers], timeout=30)
    if inspected is None or inspected.returncode:
        return [], ['Could not inspect running Docker containers']
    try:
        decoded = json.loads(inspected.stdout)
    except (ValueError, TypeError):
        return [], ['Docker returned unreadable container metadata']
    rows = []
    for container in decoded:
        mappings = []
        for target, bindings in (container.get('NetworkSettings', {}).get('Ports') or {}).items():
            for binding in bindings or []:
                host_port = int(binding.get('HostPort', 0) or 0)
                if host_port:
                    mappings.append((host_port, f"{binding.get('HostIp', '*')}:{host_port}->{target}"))
        rows.append((container.get('Name', 'unknown').lstrip('/'), mappings))
    return rows, []


def xui_version():
    binary = Path('/usr/local/x-ui/x-ui')
    if not binary.is_file() or not os.access(binary, os.X_OK):
        return None
    result = run([str(binary), '-v'])
    if result is None or result.returncode:
        return None
    import re
    match = re.search(r'(?<![0-9])v?(\d+)\.(\d+)\.(\d+)(?![0-9])',
                      result.stdout + '\n' + result.stderr)
    return tuple(map(int, match.groups())) if match else None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--address', required=True)
    parser.add_argument('--server-name')  # accepted for old invocations; the managed client uses the IP.
    parser.add_argument('--reality-target')  # accepted for old invocations; fallback is loopback nginx.
    parser.add_argument('--port', type=int, default=443)
    args = parser.parse_args()
    errors = []

    try:
        address = ipaddress.ip_address(args.address)
        if address.version != 4 or not address.is_global:
            errors.append('a public IPv4 address is required for the automatically issued IP certificate')
    except ValueError:
        errors.append('server address must be a public IPv4 address')

    os_release = {}
    try:
        for line in Path('/etc/os-release').read_text().splitlines():
            if '=' in line:
                key, value = line.split('=', 1)
                os_release[key] = value.strip('"')
    except OSError:
        errors.append('/etc/os-release is missing')
    os_id, version = os_release.get('ID', ''), os_release.get('VERSION_ID', '')
    supported_versions = ({'24.04', '26.04'} if os_id == 'ubuntu' else
                          {'12', '13'} if os_id == 'debian' else set())
    if version not in supported_versions:
        errors.append(f'unsupported OS: {os_id or "unknown"} {version}')
    print(f"OS: {os_release.get('PRETTY_NAME', 'unknown')}")

    arch = os.uname().machine
    if arch not in {'x86_64', 'aarch64', 'arm64'}:
        errors.append(f'unsupported architecture: {arch}')
    disk_free = shutil.disk_usage('/').free
    if disk_free < 1024 ** 3:
        errors.append(f'root filesystem has only {disk_free // 1024**2} MiB free; need 1024 MiB')
    mem_kib = 0
    try:
        for line in Path('/proc/meminfo').read_text().splitlines():
            if line.startswith('MemTotal:'):
                mem_kib = int(line.split()[1])
                break
    except (OSError, ValueError):
        pass
    if mem_kib < 512 * 1024:
        errors.append(f'RAM is only {mem_kib // 1024} MiB; need 512 MiB')
    print(f'Resources: {disk_free // 1024**2} MiB free disk, {mem_kib // 1024} MiB RAM, {arch}')

    if not shutil.which('systemctl'):
        errors.append('systemd/systemctl is required')
    else:
        services = run(['systemctl', 'list-units', '--type=service', '--state=running',
                        '--no-legend', '--no-pager'])
        if services is None or services.returncode:
            errors.append('could not enumerate active systemd services')
        else:
            active = [line.split()[0] for line in services.stdout.splitlines() if line.split()]
            print('Active systemd services: ' + (', '.join(active) if active else 'none reported'))

    managed_path = STATE / 'provision.json'
    try:
        managed = json.loads(managed_path.read_text()) if managed_path.exists() else None
    except (OSError, ValueError):
        managed = None
        errors.append('managed state is unreadable; refusing to change the host')
    if managed is not None and (managed.get('address') != args.address or managed.get('port') != args.port):
        errors.append('requested address/port differs from managed state; refusing implicit identity changes')
    xui_present = (shutil.which('x-ui') is not None or Path('/usr/local/x-ui/x-ui').exists()
                   or Path('/etc/x-ui/x-ui.db').exists()
                   or Path('/usr/local/x-ui/bin/config.json').exists())
    xui_running = run(['systemctl', 'is-active', '--quiet', 'x-ui'])
    xui_active = xui_running is not None and xui_running.returncode == 0
    xray_active = False
    for comm in Path('/proc').glob('[0-9]*/comm'):
        try:
            name = comm.read_text().strip()
        except OSError:
            continue
        if name == 'xray' or name.startswith('xray-linux-'):
            xray_active = True
            break
    current_xui_version = xui_version() if xui_present else None
    if xui_present and current_xui_version is None:
        errors.append('x-ui is present but its native binary/version cannot be identified safely')
    if xui_present and shutil.which('x-ui') is None:
        errors.append('x-ui native binary exists but the x-ui management command is missing')
    if xray_active and not xui_present:
        errors.append('a standalone Xray process exists without a recognized x-ui installation')
    if managed is not None and not xui_present:
        errors.append('managed state exists but x-ui installation is missing')
    if current_xui_version is not None:
        version_text = '.'.join(map(str, current_xui_version))
        if current_xui_version < MIN_XUI_VERSION:
            print(f'x-ui version: {version_text}; installer will upgrade to {MIN_XUI_VERSION[0]}.{MIN_XUI_VERSION[1]}.{MIN_XUI_VERSION[2]}')
        elif current_xui_version > MIN_XUI_VERSION:
            print(f'x-ui version: {version_text}; newer than required, installer will keep it')
        else:
            print(f'x-ui version: {version_text}; meets the required version')
    print(f'x-ui installed/active: {xui_present}/{xui_active}; managed exit state: {managed is not None}')

    nginx_text = MANAGED_NGINX.read_text(errors='ignore') if MANAGED_NGINX.is_file() else ''
    managed_nginx = ('listen 80 default_server;' in nginx_text and
                     '/var/lib/exit-vps/acme-webroot' in nginx_text and
                     ('127.0.0.1:8443' in nginx_text or
                      'location / { return 404; }' in nginx_text))
    nginx_active_result = run(['systemctl', 'is-active', '--quiet', 'nginx'])
    nginx_active = nginx_active_result is not None and nginx_active_result.returncode == 0
    if shutil.which('nginx') and not managed_nginx:
        enabled_sites = [p for p in Path('/etc/nginx/sites-enabled').glob('*') if p.exists() or p.is_symlink()]
        default_only = all(p.name == 'default' and p.is_symlink() and
                           os.path.realpath(p) == '/etc/nginx/sites-available/default'
                           for p in enabled_sites)
        other_conf = [p for p in Path('/etc/nginx/conf.d').glob('*.conf')
                      if p.name != 'exit-vps.conf']
        package_only = default_only and not other_conf
        partial_exit_vps = (managed_nginx and not enabled_sites and not other_conf)
        if (nginx_active and not partial_exit_vps) or not (package_only or partial_exit_vps):
            errors.append('an unmanaged Nginx service/configuration exists; refusing to replace it')
        else:
            print('Nginx: package default or recognized partial exit-vps config; safe to continue')

    sockets, socket_errors = listeners()
    errors.extend(socket_errors)
    for _proto, _port, _endpoint, line in sockets:
        print('LISTEN ' + line)
    containers, docker_errors = docker_ports()
    errors.extend(docker_errors)
    for name, mappings in containers:
        for port, mapping in mappings:
            print(f'DOCKER {name}: {mapping}')

    # TCP/443 belongs to the managed Xray inbound, TCP/80 is the ACME webroot,
    # and 127.0.0.1:8443 is the local placeholder TLS target.
    for required_port in {80, 8443}:
        current = [(proto, endpoint, line) for proto, port, endpoint, line in sockets
                   if proto == 'tcp' and port == required_port]
        docker_current = [(name, mapping) for name, ports in containers for port, mapping in ports
                          if port == required_port]
        if required_port == 80 and managed_nginx:
            current = [(proto, endpoint, line) for proto, endpoint, line in current
                       if 'nginx' not in line]
        elif required_port == 8443 and managed_nginx:
            current = [(proto, endpoint, line) for proto, endpoint, line in current
                       if not (endpoint.startswith('127.0.0.1:8443') and 'nginx' in line)]
        if current or docker_current:
            errors.append(f'TCP/{required_port} is occupied by an unmanaged listener/container')
    sub = [(proto, endpoint, line) for proto, port, endpoint, line in sockets
           if proto == 'tcp' and port == 2096]
    if any('x-ui' not in line or not endpoint.startswith('127.0.0.1:') for _p, endpoint, line in sub):
        errors.append('TCP/2096 is occupied by a non-loopback or unmanaged service')
    if args.port == 2096 or not 1 <= args.port <= 65535:
        errors.append('the Xray inbound port is invalid or reserved for subscriptions')
    selected = [(proto, endpoint, line) for proto, port, endpoint, line in sockets
                if proto == 'tcp' and port == args.port]
    docker_selected = [(name, mapping) for name, ports in containers for port, mapping in ports
                       if port == args.port]
    if docker_selected:
        errors.append(f'TCP/{args.port} is published by a Docker container; refusing to take the port')
    if selected and not (xui_present and xui_active and
                         all('xray' in line.lower() for _proto, _endpoint, line in selected)):
        errors.append(f'TCP/{args.port} is not owned only by the managed Xray inbound')

    if shutil.which('certbot') and not managed_path.exists():
        errors.append('Certbot is already installed without exit-vps state; refusing to alter its renewal setup')
    if shutil.which('ufw'):
        firewall = run(['ufw', 'status'])
        print('UFW: ' + (firewall.stdout.strip().splitlines()[0] if firewall and firewall.stdout.strip() else 'unavailable'))
    print('Provider firewall: inbound TCP/80 (3x-ui IP certificate validation) and TCP/443 (VLESS/REALITY) must be allowed.')

    if errors:
        print('Preflight failed; no packages, files, firewall rules or services were changed:', file=sys.stderr)
        for error in errors:
            print('  - ' + error, file=sys.stderr)
        return 1
    print('Preflight passed; unrelated containers and services will not be stopped or restarted.')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
