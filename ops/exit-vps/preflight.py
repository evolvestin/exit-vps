#!/usr/bin/env python3
"""Read-only host audit for the exit VPS installer."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
from urllib.parse import urlsplit

STATE = Path('/etc/exit-vps')


def run(args, timeout=10):
    try:
        return subprocess.run(args, check=False, capture_output=True, text=True,
                              timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None


def is_active(unit):
    result = run(['systemctl', 'is-active', '--quiet', unit])
    return result is not None and result.returncode == 0


def local_port(endpoint):
    try:
        return int(endpoint.rsplit(':', 1)[1])
    except (IndexError, ValueError):
        return None


def listener_report():
    result = run(['ss', '-H', '-lntup'])
    if result is None or result.returncode:
        return [], ['ss is unavailable; cannot audit listeners']
    listeners = []
    errors = []
    for line in result.stdout.splitlines():
        fields = line.split()
        if len(fields) < 5:
            continue
        listeners.append((fields[0], local_port(fields[4]), line.strip()))
    return listeners, errors


def docker_report():
    if not shutil.which('docker'):
        return [], []
    result = run(['docker', 'ps', '-q'], timeout=15)
    if result is None or result.returncode:
        return [], ['Docker is installed but its daemon could not be queried']
    containers, errors = [], []
    for ident in filter(None, result.stdout.splitlines()):
        inspected = run(['docker', 'inspect', ident], timeout=15)
        if inspected is None or inspected.returncode:
            errors.append('Could not inspect a running Docker container')
            continue
        try:
            row = json.loads(inspected.stdout)[0]
        except (ValueError, IndexError, TypeError):
            errors.append('Docker returned unreadable container metadata')
            continue
        ports = []
        for container_port, bindings in (row.get('NetworkSettings', {}).get('Ports') or {}).items():
            for binding in bindings or []:
                host_port = int(binding.get('HostPort', 0) or 0)
                if host_port:
                    ports.append((host_port, f"{binding.get('HostIp', '*')}:{host_port}->{container_port}"))
        containers.append((row.get('Name', ident).lstrip('/'), ports))
    return containers, errors


def target_tls_ok(target, server_name):
    try:
        parsed = urlsplit('//' + target)
        host, port = parsed.hostname, parsed.port
        if not host or not port or parsed.path or parsed.query or parsed.fragment:
            return False, 'REALITY target must be HOST:PORT'
        addresses = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
        last_error = 'no usable address'
        for family, socktype, proto, _canon, addr in addresses:
            try:
                with socket.socket(family, socktype, proto) as raw:
                    raw.settimeout(5)
                    raw.connect(addr)
                    with ssl.create_default_context().wrap_socket(raw, server_hostname=server_name):
                        return True, f'TLS to {host}:{port} with SNI {server_name} succeeded'
            except (OSError, ssl.SSLError) as exc:
                last_error = type(exc).__name__
        return False, f'TLS target is unreachable or certificate validation failed ({last_error})'
    except (OSError, ValueError) as exc:
        return False, f'TLS target validation failed ({type(exc).__name__})'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--address', required=True)
    parser.add_argument('--server-name', required=True)
    parser.add_argument('--reality-target', required=True)
    parser.add_argument('--port', type=int, required=True)
    args = parser.parse_args()
    errors = []

    os_release = {}
    try:
        for line in Path('/etc/os-release').read_text().splitlines():
            if '=' in line:
                key, value = line.split('=', 1)
                os_release[key] = value.strip('"')
    except OSError:
        errors.append('/etc/os-release is missing')
    os_id, version = os_release.get('ID', ''), os_release.get('VERSION_ID', '')
    supported_os = {'ubuntu': {'24.04', '26.04'}, 'debian': {'12', '13'}}
    if version not in supported_os.get(os_id, set()):
        errors.append(f'unsupported OS: {os_id or "unknown"} {version}')
    print(f'OS: {os_release.get("PRETTY_NAME", "unknown")}')

    arch = os.uname().machine
    if arch not in {'x86_64', 'aarch64', 'arm64'}:
        errors.append(f'unsupported architecture: {arch}')
    print(f'Architecture: {arch}')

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
    print(f'Resources: {disk_free // 1024**2} MiB free disk, {mem_kib // 1024} MiB RAM')

    if not shutil.which('systemctl'):
        errors.append('systemd/systemctl is required')
    else:
        services = run(['systemctl', 'list-units', '--type=service', '--state=running',
                        '--no-legend', '--no-pager'])
        if services is None or services.returncode:
            errors.append('could not enumerate active systemd services')
            names = []
        else:
            names = [line.split()[0] for line in services.stdout.splitlines() if line.split()]
        print('Active systemd services: ' + (', '.join(names) if names else 'none reported'))

    listeners, listener_errors = listener_report()
    errors.extend(listener_errors)
    print('Listening sockets:')
    for _proto, _port, line in listeners:
        print('  ' + line)
    if not listeners:
        print('  none')

    containers, docker_errors = docker_report()
    errors.extend(docker_errors)
    if shutil.which('docker'):
        print('Running Docker containers:')
        for name, ports in containers:
            maps = ', '.join(text for _port, text in ports) or 'no published ports'
            print(f'  {name}: {maps}')
        if not containers:
            print('  none')

    managed_path = STATE / 'provision.json'
    managed = None
    if managed_path.exists():
        try:
            managed = json.loads(managed_path.read_text())
        except (OSError, ValueError):
            errors.append('managed state is unreadable; refusing to change the host')
    xui_running = is_active('x-ui')
    xray_running = False
    try:
        for proc in Path('/proc').iterdir():
            if not proc.name.isdigit():
                continue
            try:
                comm = (proc / 'comm').read_text().strip()
            except OSError:
                continue
            if comm == 'xray' or comm.startswith('xray-linux-'):
                xray_running = True
                break
    except OSError:
        errors.append('could not inspect process table for existing Xray')
    xui_present = (shutil.which('x-ui') is not None or Path('/etc/x-ui/x-ui.db').exists()
                   or Path('/usr/local/x-ui/bin/config.json').exists())
    if (xui_running or xray_running or xui_present) and managed is None:
        errors.append('existing unmanaged x-ui/Xray installation detected; no changes are safe')
    if managed is not None and not xui_present:
        errors.append('managed state exists but x-ui installation is missing; refusing implicit recovery')
    requested = {'address': args.address, 'server_name': args.server_name,
                 'reality_target': args.reality_target, 'port': args.port,
                 'protocol': 'vless', 'network': 'tcp', 'security': 'reality'}
    if managed is not None and managed != requested:
        errors.append('requested endpoint differs from managed state; refusing implicit identity changes')
    print(f'x-ui active: {xui_running}; Xray process active: {xray_running}; managed state: {managed is not None}')

    subscription_port = 2096
    if args.port == subscription_port:
        errors.append(f'TCP/{subscription_port} is reserved for the local 3x-ui subscription listener')
    subscription_docker_conflicts = [(name, text) for name, ports in containers for port, text in ports
                                     if port == subscription_port]
    subscription_listeners = [line for proto, port, line in listeners
                              if proto == 'tcp' and port == subscription_port]
    managed_subscription_listener = (managed is not None and xui_present and
                                     all('users:(("x-ui"' in line for line in subscription_listeners))
    if subscription_docker_conflicts or (subscription_listeners and not managed_subscription_listener):
        errors.append(f'TCP/{subscription_port} is occupied; cannot safely bind the local subscription listener')
    docker_conflicts = [(name, text) for name, ports in containers for port, text in ports
                        if port == args.port]
    listener_conflicts = [line for proto, port, line in listeners if proto == 'tcp' and port == args.port]
    if (listener_conflicts or docker_conflicts) and managed is None:
        errors.append(f'TCP/{args.port} is already occupied')
    if listener_conflicts:
        print(f'TCP/{args.port} listeners: ' + ' | '.join(listener_conflicts))
    if docker_conflicts:
        print(f'TCP/{args.port} Docker bindings: ' + ' | '.join(text for _name, text in docker_conflicts))

    try:
        ipaddress.ip_address(args.address)
    except ValueError:
        host = args.address.rstrip('.')
        labels = host.split('.')
        valid_hostname = (len(host) <= 253 and all(
            0 < len(label) <= 63 and label[0].isalnum() and label[-1].isalnum()
            and all(ch.isalnum() or ch == '-' for ch in label) for label in labels))
        if not valid_hostname:
            errors.append('server address must be an IP address or DNS name')
    if not args.server_name or any(ch.isspace() for ch in args.server_name):
        errors.append('invalid SNI server name')
    tls_ok, tls_detail = target_tls_ok(args.reality_target, args.server_name)
    print('REALITY target: ' + tls_detail)
    if not tls_ok:
        errors.append(tls_detail)

    if shutil.which('ufw'):
        firewall = run(['ufw', 'status'])
        print('UFW: ' + (firewall.stdout.strip().splitlines()[0] if firewall and firewall.stdout.strip() else 'status unavailable'))
    else:
        print('UFW: not installed')
    print(f'Provider firewall: cannot be inspected from this VPS; TCP/{args.port} must be allowed there.')

    if errors:
        print('Preflight failed; no packages, firewall rules, files, or services were changed:', file=sys.stderr)
        for error in errors:
            print('  - ' + error, file=sys.stderr)
        return 1
    print('Preflight passed; no existing service was stopped or restarted.')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
