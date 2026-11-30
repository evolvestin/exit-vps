#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

VERSION="v3.10.2"
CHECK=0
ADDRESS=""
PORT=443
while (($#)); do
  case "$1" in
    --check) CHECK=1; shift ;;
    --address) ADDRESS="${2:-}"; shift 2 ;;
    --port) PORT="${2:-}"; shift 2 ;;
    -h|--help) echo "usage: $0 [--check] --address PUBLIC_IPV4 [--port PORT]"; exit 0 ;;
    *) echo "ERROR: unknown argument $1" >&2; exit 2 ;;
  esac
done
[[ $EUID -eq 0 ]] || { echo "ERROR: run as root" >&2; exit 1; }
[[ -n "$ADDRESS" ]] || { echo "ERROR: --address is required" >&2; exit 2; }
[[ "$PORT" =~ ^[0-9]+$ ]] && ((PORT >= 1 && PORT <= 65535)) || { echo "ERROR: invalid port" >&2; exit 1; }
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
PROVISIONER="$SCRIPT_DIR/provision.py"
PREFLIGHT="$SCRIPT_DIR/preflight.py"
PAGE="$SCRIPT_DIR/placeholder.html"
NODE_NAME_FILE="$SCRIPT_DIR/../../node-name.txt"
for required in "$PROVISIONER" "$PREFLIGHT" "$PAGE" "$NODE_NAME_FILE"; do
  [[ -f "$required" ]] || { echo "ERROR: required installer file missing: $required" >&2; exit 1; }
done
python3 "$PREFLIGHT" --address "$ADDRESS" --port "$PORT"
if [[ $CHECK -eq 1 ]]; then
  echo "Read-only preflight complete; installation will issue a short-lived IP certificate and configure the local placeholder fallback."
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
if ! command -v nginx >/dev/null 2>&1; then
  systemctl mask --runtime nginx.service >/dev/null 2>&1 || true
  apt-get install -y -qq ca-certificates curl openssl python3 nginx
  systemctl unmask --runtime nginx.service >/dev/null 2>&1 || true
else
  apt-get install -y -qq ca-certificates curl openssl python3
fi

ensure_xui() {
  if ! command -v x-ui >/dev/null 2>&1; then
    work=/run/exit-vps-installer
    install -d -m 700 "$work"
    installer="$work/install.sh"
    log="$work/install.log"
    curl --fail --silent --show-error --location \
      "https://raw.githubusercontent.com/MHSanaei/3x-ui/$VERSION/install.sh" -o "$installer"
    chmod 700 "$installer"
    python3 - "$installer" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = 'bind_local="n"'
if text.count(old) != 1:
    raise SystemExit('Pinned installer changed; refusing an unsafe panel bind')
path.write_text(text.replace(old, 'bind_local="y"', 1))
PY
    if ! XUI_SSL_MODE=none XUI_NONINTERACTIVE=1 bash "$installer" "$VERSION" >"$log" 2>&1; then
      rm -f "$installer" "$log"; rmdir "$work"
      echo "ERROR: official 3x-ui installer failed; sensitive output was discarded" >&2
      exit 1
    fi
    rm -f "$installer" "$log"; rmdir "$work"
  fi
  systemctl enable x-ui >/dev/null
  if ! systemctl is-active --quiet x-ui; then systemctl start x-ui; fi
}

node_name="$(tr -d '\r\n' < "$NODE_NAME_FILE")"
[[ -n "$node_name" && "$node_name" =~ ^[A-Za-z0-9._[:space:]-]+$ ]] ||
  { echo "ERROR: node-name.txt must contain a short plain-text name" >&2; exit 1; }
state=/etc/exit-vps
webroot=/var/lib/exit-vps/acme-webroot
web=/var/www/exit-vps
install -d -m 700 "$state"
install -d -m 755 "$webroot/.well-known/acme-challenge" "$web"
if [[ ! -s "$state/location.txt" ]]; then
  country=""
  if country="$(curl --fail --silent --location --max-time 10 \
    "https://ipapi.co/${ADDRESS}/country_name/" | tr -d '\r\n')"; then :; fi
  if [[ -z "$country" ]]; then
    if ! country="$(curl --fail --silent --location --max-time 10 \
      "https://ipwho.is/${ADDRESS}?fields=success,country" |
      python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("country", "") if d.get("success") else "")' |
      tr -d '\r\n')"; then country=""; fi
  fi
  [[ -n "$country" ]] || { echo "ERROR: could not determine server country from its IP" >&2; exit 1; }
  [[ -n "$country" && "$country" =~ ^[[:alpha:]][[:alpha:][:space:]-]{1,48}$ ]] ||
    { echo "ERROR: IP country lookup returned an invalid country" >&2; exit 1; }
  printf '%s\n' "$country" > "$state/location.txt"
  chmod 600 "$state/location.txt"
fi
country="$(tr -d '\r\n' < "$state/location.txt")"
[[ -n "$country" && "$country" =~ ^[[:alpha:]][[:alpha:][:space:]-]{1,48}$ ]] ||
  { echo "ERROR: saved server country is invalid" >&2; exit 1; }
python3 - "$PAGE" "$web/index.html" "$country" <<'PY'
from pathlib import Path
import sys
source, target, country = sys.argv[1:]
text = Path(source).read_text(encoding='utf-8')
text = text.replace('@@COUNTRY@@', country)
if '@@' in text:
    raise SystemExit('ERROR: placeholder template has unexpanded fields')
Path(target).write_text(text, encoding='utf-8')
PY
chmod 644 "$web/index.html"
ensure_xui

if [[ -L /etc/nginx/sites-enabled/default ]] &&
   [[ "$(readlink -f /etc/nginx/sites-enabled/default)" == "/etc/nginx/sites-available/default" ]]; then
  rm -- /etc/nginx/sites-enabled/default
fi
if [[ -e /etc/nginx/sites-enabled/default ]]; then
  echo "ERROR: unexpected Nginx default site; refusing to replace it" >&2
  exit 1
fi
nginx_conf=/etc/nginx/conf.d/exit-vps.conf
cat > "$nginx_conf" <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    location ^~ /.well-known/acme-challenge/ {
        root /var/lib/exit-vps/acme-webroot;
        default_type text/plain;
        try_files $uri =404;
    }
    location / { return 404; }
}
NGINX
chmod 644 "$nginx_conf"
nginx -t
systemctl enable --now nginx
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow 80/tcp comment "Exit VPS ACME validation" >/dev/null
  ufw allow "$PORT/tcp" comment "Exit VPS VLESS inbound" >/dev/null
fi

cert_dir=/root/cert/ip
certificate_is_valid() {
  [[ -s "$cert_dir/fullchain.pem" && -s "$cert_dir/privkey.pem" ]] || return 1
  openssl x509 -in "$cert_dir/fullchain.pem" -noout -checkip "$ADDRESS" >/dev/null 2>&1 || return 1
  openssl x509 -in "$cert_dir/fullchain.pem" -noout -checkend 86400 >/dev/null 2>&1 || return 1
  local certificate_key private_key
  certificate_key="$(openssl x509 -in "$cert_dir/fullchain.pem" -pubkey -noout |
    openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')"
  private_key="$(openssl pkey -in "$cert_dir/privkey.pem" -pubout -outform DER 2>/dev/null |
    sha256sum | awk '{print $1}')"
  [[ -n "$certificate_key" && "$certificate_key" == "$private_key" ]]
}
if ! certificate_is_valid; then
  nginx_stopped=0
  resume_nginx() {
    if [[ "$nginx_stopped" == 1 ]]; then systemctl start nginx >/dev/null 2>&1 || true; fi
  }
  trap resume_nginx EXIT
  systemctl stop nginx
  nginx_stopped=1
  install -d -m 700 /run/exit-vps-installer
  cert_log=/run/exit-vps-installer/x-ui-ip-certificate.log
  printf '20\n6\ny\ny\n\n\n0\n0\n' | x-ui >"$cert_log" 2>&1 || {
    tail -40 "$cert_log" >&2
    echo "ERROR: 3x-ui built-in IP certificate request failed" >&2
    exit 1
  }
  certificate_is_valid || {
    tail -40 "$cert_log" >&2
    echo "ERROR: 3x-ui did not install a valid certificate and matching private key" >&2
    exit 1
  }
  grep -qF "Certificate issued successfully for IP: $ADDRESS" "$cert_log" ||
    { echo "ERROR: 3x-ui menu did not confirm certificate issuance" >&2; exit 1; }
  systemctl start nginx
  nginx_stopped=0
  trap - EXIT
fi
~/.acme.sh/acme.sh --install-cronjob >/dev/null 2>&1
crontab -l 2>/dev/null | grep -Eq 'acme[.]sh.*--cron' ||
  { echo "ERROR: acme.sh automatic renewal cron job is missing" >&2; exit 1; }

cat > "$nginx_conf" <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    location ^~ /.well-known/acme-challenge/ {
        root /var/lib/exit-vps/acme-webroot;
        default_type text/plain;
        try_files $uri =404;
    }
    location / { return 301 https://$host$request_uri; }
}
server {
    listen 127.0.0.1:8443 ssl proxy_protocol default_server;
    server_name _;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    ssl_certificate /root/cert/ip/fullchain.pem;
    ssl_certificate_key /root/cert/ip/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    root /var/www/exit-vps;
    error_page 500 /index.html;
    location = /client-ip {
        default_type application/json;
        add_header Cache-Control "no-store" always;
        return 200 '{"ip":"$proxy_protocol_addr"}';
    }
    location = /index.html { internal; }
    location / { return 500; }
}
NGINX
sed -i "s/@@ADDRESS@@/$ADDRESS/g" "$nginx_conf"
nginx -t
systemctl reload nginx
systemctl enable --now nginx
systemctl is-active --quiet nginx || { echo "ERROR: Nginx is not active" >&2; exit 1; }
local_page="$(curl --haproxy-protocol --silent --show-error --max-time 8 --resolve "$ADDRESS:8443:127.0.0.1" "https://$ADDRESS:8443/")"
local_status="$(curl --haproxy-protocol --silent --show-error --output /dev/null --write-out '%{http_code}' --max-time 8 --resolve "$ADDRESS:8443:127.0.0.1" "https://$ADDRESS:8443/")"
[[ "$local_status" == 500 ]] || { echo "ERROR: placeholder must return the Moscow HTTP 500 status" >&2; exit 1; }
grep -qF "$country" <<<"$local_page" || { echo "ERROR: local fallback page misses the detected country" >&2; exit 1; }
grep -qF "fetch('/client-ip'" <<<"$local_page" ||
  { echo "ERROR: placeholder visitor-IP endpoint is missing" >&2; exit 1; }
local_ip="$(curl --haproxy-protocol --silent --show-error --fail --max-time 8 --resolve "$ADDRESS:8443:127.0.0.1" "https://$ADDRESS:8443/client-ip")"
python3 -c 'import ipaddress,json,sys; ipaddress.ip_address(json.load(sys.stdin)["ip"])' <<<"$local_ip" ||
  { echo "ERROR: Nginx visitor-IP endpoint did not return a valid address" >&2; exit 1; }

cat > /usr/local/sbin/exit-vps-cert-deploy <<'HOOK'
#!/bin/sh
set -eu
/usr/sbin/nginx -t
/usr/bin/systemctl reload nginx
HOOK
chmod 755 /usr/local/sbin/exit-vps-cert-deploy
install -d -m 700 /run/exit-vps-installer
~/.acme.sh/acme.sh --install-cert --force -d "$ADDRESS" \
  --key-file "$cert_dir/privkey.pem" --fullchain-file "$cert_dir/fullchain.pem" \
  --reloadcmd /usr/local/sbin/exit-vps-cert-deploy \
  >/run/exit-vps-installer/acme-install.log 2>&1 || {
    tail -20 /run/exit-vps-installer/acme-install.log >&2
    echo "ERROR: could not configure Nginx certificate renewal hook" >&2
    exit 1
  }
grep -qF 'Running reload cmd: /usr/local/sbin/exit-vps-cert-deploy' /run/exit-vps-installer/acme-install.log &&
  grep -qF 'Reload successful' /run/exit-vps-installer/acme-install.log ||
  { echo "ERROR: acme.sh did not verify the Nginx certificate deployment hook" >&2; exit 1; }

[[ -x /usr/local/x-ui/x-ui ]] || { echo "ERROR: pinned 3x-ui binary is missing" >&2; exit 1; }
[[ -s /etc/x-ui/install-result.env ]] || { echo "ERROR: 3x-ui private install settings are missing" >&2; exit 1; }
chmod 600 /etc/x-ui/install-result.env
xui="$(command -v x-ui)"
. /etc/x-ui/install-result.env
[[ "${XUI_PANEL_PORT:-}" =~ ^[0-9]+$ ]] || { echo "ERROR: 3x-ui panel port is missing" >&2; exit 1; }
"$xui" setting -listenIP 127.0.0.1 >/dev/null 2>&1
python3 - <<'PYTHON'
import sqlite3
from pathlib import Path
path = Path('/etc/x-ui/x-ui.db')
if not path.is_file():
    raise SystemExit('ERROR: 3x-ui database missing; refusing to start public subscription listener')
with sqlite3.connect(path) as db:
    row = db.execute("SELECT 1 FROM settings WHERE key = 'subListen' LIMIT 1").fetchone()
    if row:
        db.execute("UPDATE settings SET value = '127.0.0.1' WHERE key = 'subListen'")
    else:
        db.execute("INSERT INTO settings (key, value) VALUES ('subListen', '127.0.0.1')")
    value = db.execute("SELECT value FROM settings WHERE key = 'subListen' LIMIT 1").fetchone()
    if not value or value[0] != '127.0.0.1':
        raise SystemExit('ERROR: could not bind subscription listener to loopback')
PYTHON
systemctl enable x-ui >/dev/null
if ! systemctl is-active --quiet x-ui; then systemctl start x-ui; fi
python3 "$PROVISIONER" --address "$ADDRESS" --server-name "$ADDRESS" \
  --reality-target 127.0.0.1:8443 --port "$PORT" --enable-browser-fallback
systemctl show x-ui -p Restart --value | grep -qx on-failure || { echo "ERROR: unexpected x-ui restart policy" >&2; exit 1; }
systemctl is-enabled --quiet x-ui && systemctl is-active --quiet x-ui || { echo "ERROR: x-ui is not enabled and active" >&2; exit 1; }
ss -H -ltn "sport = :$PORT" | grep -q . || { echo "ERROR: Xray TCP/$PORT listener is not active" >&2; exit 1; }
panel_listener="$(ss -H -ltn "sport = :${XUI_PANEL_PORT}")"
[[ -n "$panel_listener" ]] || { echo "ERROR: 3x-ui panel listener is missing" >&2; exit 1; }
if ! awk '$4 ~ /^127[.]0[.]0[.]1:/ { next } { bad=1 } END { exit bad }' <<<"$panel_listener"; then
  echo "ERROR: 3x-ui panel is not bound only to loopback" >&2; exit 1
fi
sub_listener="$(ss -H -ltn sport = :2096)"
if [[ -n "$sub_listener" ]] && ! awk '$4 ~ /^127[.]0[.]0[.]1:/ || $4 ~ /^\[::1\]:/ { next } { bad=1 } END { exit bad }' <<<"$sub_listener"; then
  echo "ERROR: subscription listener is not loopback-only" >&2; exit 1
fi
echo "Provisioning complete: $node_name ($country); 3x-ui IP certificate and visitor-IP placeholder are active."
echo "Private cascade profile: /etc/exit-vps/outbound.json (root-only, mode 0600)."
echo "Existing Docker containers and unrelated services were not restarted."
