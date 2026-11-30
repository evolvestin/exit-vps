#!/usr/bin/env python3
"""Provision one VLESS/TCP/REALITY egress inbound through local 3x-ui."""
import argparse
import http.cookiejar
import json
import os
from pathlib import Path
import secrets
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

STATE = Path("/etc/exit-vps")
ENV_FILE = Path("/etc/x-ui/install-result.env")


def private_json(path, value):
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(STATE, 0o700)
    temp = path.with_suffix(path.suffix + ".tmp")
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(value, stream, indent=2)
        stream.write("\n")
    os.replace(temp, path)
    os.chmod(path, 0o600)


def settings():
    if not ENV_FILE.is_file():
        raise RuntimeError("3x-ui installer result is missing")
    code = 'set -a; . "$1"; printf "%s\\0%s\\0%s\\0%s\\0%s" "${XUI_USERNAME:-}" "${XUI_PASSWORD:-}" "${XUI_PANEL_PORT:-}" "${XUI_WEB_BASE_PATH:-}" "${XUI_EXIT_VPS_API_TOKEN:-${XUI_API_TOKEN:-}}"'
    raw = subprocess.run(["bash", "-c", code, "exit-vps", str(ENV_FILE)],
                         check=True, capture_output=True).stdout.split(b"\0")
    if len(raw) != 5:
        raise RuntimeError("Could not read private 3x-ui settings")
    username, password, port, path, token = (v.decode() for v in raw)
    if not port.isdigit() or not (token or (username and password)):
        raise RuntimeError("3x-ui settings are incomplete")
    return username, password, int(port), path.strip("/"), token


def run(args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def reality_keys():
    bins = list(Path("/usr/local/x-ui/bin").glob("xray-linux-*"))
    if len(bins) != 1:
        raise RuntimeError("Could not identify the installed Xray binary")
    values = {}
    for line in run([str(bins[0]), "x25519"]).splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            values[k.lower()] = v.strip()
    private = next((v for k, v in values.items() if "private" in k), None)
    public = next((v for k, v in values.items() if "public" in k or "password" in k), None)
    if not private or not public:
        raise RuntimeError("Xray did not return a REALITY keypair")
    return {"private": private, "public": public}


class Panel:
    def __init__(self, port, path, username, password, token):
        self.base = f"http://127.0.0.1:{port}/" + (path + "/" if path else "")
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
        self.token = token
        self.csrf = ""
        if not self.token:
            for attempt in range(30):
                try:
                    self.csrf = self.request("csrf-token")
                    break
                except urllib.error.URLError:
                    if attempt == 29:
                        raise
                    time.sleep(1)
            self.request("login", {"username": username, "password": password}, form=True)
            self.csrf = self.request("csrf-token")

    def request(self, endpoint, data=None, form=False):
        body = None
        if data is not None:
            body = urllib.parse.urlencode(data).encode() if form else json.dumps(data).encode()
        headers = {
            "Content-Type": "application/x-www-form-urlencoded" if form else "application/json",
            "X-CSRF-Token": self.csrf, "Origin": self.base.rstrip("/"), "Referer": self.base}
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        req = urllib.request.Request(self.base + endpoint, data=body, headers=headers)
        with self.opener.open(req, timeout=20) as response:
            result = json.load(response)
        if not result.get("success"):
            raise RuntimeError("3x-ui API rejected a managed request")
        return result.get("obj")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--address", required=True)
    p.add_argument("--server-name", required=True)
    p.add_argument("--reality-target", required=True)
    p.add_argument("--port", type=int, default=443)
    p.add_argument("--enable-browser-fallback", action="store_true")
    args = p.parse_args()
    if not 1 <= args.port <= 65535:
        p.error("port must be in range 1..65535")
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(STATE, 0o700)
    meta_path, key_path = STATE / "provision.json", STATE / "keys.json"
    meta = {"address": args.address, "server_name": args.address,
            "reality_target": "127.0.0.1:8443", "port": args.port,
            "protocol": "vless", "network": "tcp", "security": "reality"}
    if meta_path.exists():
        old_meta = json.loads(meta_path.read_text())
        if old_meta != meta:
            allowed_migration = (args.enable_browser_fallback and
                old_meta.get("address") == args.address and old_meta.get("port") == args.port and
                old_meta.get("protocol") == "vless" and old_meta.get("network") == "tcp" and
                old_meta.get("security") == "reality")
            if not allowed_migration:
                raise RuntimeError("Managed endpoint differs; refusing implicit identity changes")
            private_json(meta_path, meta)
    keys = json.loads(key_path.read_text()) if key_path.exists() else {
        "uuid": str(uuid.uuid4()), "short_id": secrets.token_hex(8),
        "reality": reality_keys()}
    if not key_path.exists():
        private_json(key_path, keys)
    if not meta_path.exists():
        private_json(meta_path, meta)

    username, password, panel_port, path, token = settings()
    panel = Panel(panel_port, path, username, password, token)
    rows = panel.request("panel/api/inbounds/list")
    owner = next((r for r in rows if int(r.get("port", 0)) == args.port), None)
    managed = next((r for r in rows if r.get("remark") == "Exit VPS"), None)
    if owner and owner.get("remark") != "Exit VPS":
        raise RuntimeError("Requested port is owned by another inbound")
    if managed and owner and str(managed["id"]) != str(owner["id"]):
        raise RuntimeError("Managed inbound port ownership is inconsistent")

    client = {"id": keys["uuid"], "flow": "", "email": "exit-vps", "enable": True}
    stream = {"network": "tcp", "security": "reality", "realitySettings": {
        "show": False, "dest": "127.0.0.1:8443", "xver": 1,
        "serverNames": [""], "privateKey": keys["reality"]["private"],
        "shortIds": [keys["short_id"]], "settings": {
            "publicKey": keys["reality"]["public"], "fingerprint": "chrome",
            "serverName": args.address, "spiderX": "/"}}}
    inbound = {"enable": True, "remark": "Exit VPS", "port": args.port,
        "protocol": "vless", "settings": json.dumps(
            {"clients": [client], "decryption": "none", "fallbacks": []}),
        "streamSettings": json.dumps(stream),
        "sniffing": json.dumps({"enabled": True, "destOverride": ["http", "tls"]}),
        "allocate": json.dumps({"strategy": "always", "refresh": 5, "concurrency": 3})}
    if managed:
        old = managed.get("settings", "{}")
        old = json.loads(old) if isinstance(old, str) else old
        if keys["uuid"] not in {c.get("id") for c in old.get("clients", [])}:
            raise RuntimeError("Managed inbound identity differs from root-only state")
        inbound["settings"] = managed.get("settings") or json.dumps(old)
        panel.request("panel/api/inbounds/update/" + str(managed["id"]),
                      inbound | {"id": managed["id"]})
    else:
        panel.request("panel/api/inbounds/add", inbound)

    xray = next(Path("/usr/local/x-ui/bin").glob("xray-linux-*"))
    run([str(xray), "run", "-test", "-config", "/usr/local/x-ui/bin/config.json"])
    panel.request("panel/api/server/restartXrayService", {})
    profile = {"tag": "exit-vps", "protocol": "vless",
        "settings": {"address": args.address, "port": args.port, "id": keys["uuid"],
                     "encryption": "none", "flow": ""},
        "streamSettings": {"network": "tcp", "security": "reality",
            "realitySettings": {"serverName": args.address, "fingerprint": "chrome",
                                "publicKey": keys["reality"]["public"],
                                "shortId": keys["short_id"]}}}
    private_json(STATE / "outbound.json", profile)
    for _ in range(20):
        if subprocess.run(["systemctl", "is-active", "--quiet", "x-ui"]).returncode == 0:
            print("Provisioned; private client profile saved to /etc/exit-vps/outbound.json")
            return
        time.sleep(1)
    raise RuntimeError("x-ui did not remain active after provisioning")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        raise SystemExit("Provisioning failed: " + type(exc).__name__ + "; sensitive details suppressed")
