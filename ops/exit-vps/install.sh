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

WORK_DIR=/run/exit-vps-installer
STATE_DIR=/etc/exit-vps
nginx_stopped=0
xui_install_started=0
xui_install_pid=""
xui_temp_pid=""
case "$(uname -m)" in
  x86_64|x64|amd64) XUI_ARCH=amd64 ;;
  armv8*|armv8|arm64|aarch64) XUI_ARCH=arm64 ;;
  *) XUI_ARCH="" ;;
esac
cleanup_install() {
  local status=$?
  trap - EXIT INT TERM
  if [[ "$xui_install_pid" =~ ^[0-9]+$ ]] && kill -0 "$xui_install_pid" 2>/dev/null; then
    kill -TERM "$xui_install_pid" 2>/dev/null || true
    wait "$xui_install_pid" 2>/dev/null || true
  fi
  if [[ "$nginx_stopped" == 1 ]]; then
    systemctl start nginx >/dev/null 2>&1 || true
  fi
  if [[ -d "$WORK_DIR" && ! -L "$WORK_DIR" ]]; then
    rm -f -- "$WORK_DIR/install.sh" "$WORK_DIR/install.log" \
      "$WORK_DIR/x-ui-ip-certificate.log" "$WORK_DIR/acme-install.log"
    rmdir -- "$WORK_DIR" 2>/dev/null || true
  fi
  rm -f -- "$STATE_DIR/provision.json.tmp" "$STATE_DIR/keys.json.tmp" \
    "$STATE_DIR/outbound.json.tmp"
  if [[ "$xui_install_started" == 1 && -n "$XUI_ARCH" ]]; then
    rm -f -- "/usr/local/x-ui-linux-${XUI_ARCH}.tar.gz" \
      "/usr/local/x-ui-linux-${XUI_ARCH}.tar.gz.sha256"
    if [[ "$xui_temp_pid" =~ ^[0-9]+$ ]]; then
      rm -f -- "/usr/bin/x-ui-temp.${xui_temp_pid}"
    fi
  fi
  exit "$status"
}
trap cleanup_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
[[ ! -L "$WORK_DIR" ]] || { echo "ERROR: installer work path is a symlink" >&2; exit 1; }
install -d -o root -g root -m 700 "$WORK_DIR"
# Remove only known temporary artifacts left by an interrupted earlier run.
rm -f -- "$WORK_DIR/install.sh" "$WORK_DIR/install.log" \
  "$WORK_DIR/x-ui-ip-certificate.log" "$WORK_DIR/acme-install.log"
rm -f -- "$STATE_DIR/provision.json.tmp" "$STATE_DIR/keys.json.tmp" \
  "$STATE_DIR/outbound.json.tmp"
# A SIGKILL cannot run traps. Remove only 3x-ui wrapper artifacts whose PID
# no longer exists; leave any live updater and its shared archive untouched.
shopt -s nullglob
for candidate in /usr/bin/x-ui-temp.*; do
  candidate_pid="${candidate##*.}"
  if [[ "$candidate_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$candidate_pid" 2>/dev/null; then
    rm -f -- "$candidate"
    if [[ -n "$XUI_ARCH" ]]; then
      rm -f -- "/usr/local/x-ui-linux-${XUI_ARCH}.tar.gz" \
        "/usr/local/x-ui-linux-${XUI_ARCH}.tar.gz.sha256"
    fi
  fi
done
shopt -u nullglob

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
  installed_version() {
    /usr/local/x-ui/x-ui -v 2>/dev/null | python3 -c 'import re,sys; m=re.search(r"(?<![0-9])v?(\d+)\.(\d+)\.(\d+)(?![0-9])",sys.stdin.read()); print(".".join(m.groups()) if m else "")'
  }
  version_is_older() {
    python3 - "$1" "$2" <<'PY'
import sys
def version(value):
    return tuple(int(part) for part in value.split('.'))
raise SystemExit(0 if version(sys.argv[1]) < version(sys.argv[2]) else 1)
PY
  }
  install_or_upgrade_xui() {
    work="$WORK_DIR"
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
    xui_install_started=1
    XUI_SSL_MODE=none XUI_NONINTERACTIVE=1 bash "$installer" "$VERSION" >"$log" 2>&1 &
    xui_install_pid=$!
    xui_temp_pid="$xui_install_pid"
    if wait "$xui_install_pid"; then
      xui_install_pid=""
    else
      xui_install_pid=""
      echo "ERROR: official 3x-ui installer failed; sensitive output was discarded" >&2
      exit 1
    fi
    rm -f -- "$installer" "$log" "/usr/bin/x-ui-temp.${xui_temp_pid}"
  }
  if [[ ! -x /usr/local/x-ui/x-ui ]]; then
    install_or_upgrade_xui
  else
    current_version="$(installed_version)"
    [[ -n "$current_version" ]] || { echo "ERROR: could not identify the installed 3x-ui version" >&2; exit 1; }
    if version_is_older "$current_version" "${VERSION#v}"; then
      echo "Updating 3x-ui $current_version to $VERSION while preserving its database and settings."
      install_or_upgrade_xui
    else
      echo "Reusing installed 3x-ui $current_version (required: ${VERSION#v}); no panel update needed."
    fi
  fi
  current_version="$(installed_version)"
  [[ -n "$current_version" ]] && ! version_is_older "$current_version" "${VERSION#v}" || {
    echo "ERROR: 3x-ui is still older than the required $VERSION after installation/update" >&2; exit 1;
  }
  systemctl enable x-ui >/dev/null
  if ! systemctl is-active --quiet x-ui; then systemctl start x-ui; fi
}

ensure_xui_access_file() {
  local result_file=/etc/x-ui/install-result.env settings panel_port web_path token
  if [[ -s "$result_file" ]]; then
    chmod 600 "$result_file"
    chown root:root "$result_file"
    # The official unattended installer writes this private file. If it has
    # credentials, keep using them; older interactive installs may not have it.
    # shellcheck disable=SC1090
    . "$result_file"
    if [[ -n "${XUI_EXIT_VPS_API_TOKEN:-}" && "${XUI_PANEL_PORT:-}" =~ ^[0-9]+$ &&
          -n "${XUI_WEB_BASE_PATH+x}" ]]; then
      return 0
    fi
  fi

  settings="$(/usr/local/x-ui/x-ui setting -show true 2>/dev/null)" || {
    echo "ERROR: could not read current 3x-ui settings" >&2; exit 1;
  }
  panel_port="$(awk -F': ' '$1 == "port" { print $2; exit }' <<<"$settings")"
  web_path="$(awk -F': ' '$1 == "webBasePath" { print $2; exit }' <<<"$settings")"
  [[ "$panel_port" =~ ^[0-9]+$ ]] && ((panel_port >= 1 && panel_port <= 65535)) || {
    echo "ERROR: could not identify the existing 3x-ui panel port" >&2; exit 1;
  }
  [[ "$web_path" =~ ^/[A-Za-z0-9._/-]*/?$ ]] || {
    echo "ERROR: existing 3x-ui base path is missing or unsupported" >&2; exit 1;
  }
  token="${XUI_EXIT_VPS_API_TOKEN:-}"
  if [[ -z "$token" ]]; then
    token="$(/usr/local/x-ui/x-ui setting -getApiToken -tokenName exit-vps -tokenScope node-sync 2>/dev/null |
      awk -F': ' '$1 == "apiToken" { print $2; exit }')"
  fi
  [[ "$token" =~ ^[A-Za-z0-9_-]{32,}$ ]] || {
    echo "ERROR: 3x-ui did not return an API token" >&2; exit 1;
  }
  install -d -o root -g root -m 700 /etc/x-ui
  local previous_umask
  previous_umask="$(umask)"
  umask 077
  if [[ -s "$result_file" ]]; then
    [[ -n "${XUI_PANEL_PORT:-}" ]] || printf 'XUI_PANEL_PORT=%q\n' "$panel_port" >> "$result_file"
    [[ -n "${XUI_WEB_BASE_PATH:-}" ]] || printf 'XUI_WEB_BASE_PATH=%q\n' "$web_path" >> "$result_file"
    [[ -n "${XUI_EXIT_VPS_API_TOKEN:-}" ]] || printf 'XUI_EXIT_VPS_API_TOKEN=%q\n' "$token" >> "$result_file"
  else
    {
      printf 'XUI_PANEL_PORT=%q\n' "$panel_port"
      printf 'XUI_WEB_BASE_PATH=%q\n' "$web_path"
      printf 'XUI_EXIT_VPS_API_TOKEN=%q\n' "$token"
    } > "$result_file"
  fi
  chmod 600 "$result_file"
  chown root:root "$result_file"
  umask "$previous_umask"
}

node_name="$(tr -d '\r\n' < "$NODE_NAME_FILE")"
[[ -n "$node_name" && "$node_name" =~ ^[A-Za-z0-9._[:space:]-]+$ ]] ||
  { echo "ERROR: node-name.txt must contain a short plain-text name" >&2; exit 1; }
state="$STATE_DIR"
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
ensure_xui_access_file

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
  nginx_stopped=1
  systemctl stop nginx
  cert_log="$WORK_DIR/x-ui-ip-certificate.log"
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
~/.acme.sh/acme.sh --install-cert --force -d "$ADDRESS" \
  --key-file "$cert_dir/privkey.pem" --fullchain-file "$cert_dir/fullchain.pem" \
  --reloadcmd /usr/local/sbin/exit-vps-cert-deploy \
  >"$WORK_DIR/acme-install.log" 2>&1 || {
    tail -20 "$WORK_DIR/acme-install.log" >&2
    echo "ERROR: could not configure Nginx certificate renewal hook" >&2
    exit 1
  }
grep -qF 'Running reload cmd: /usr/local/sbin/exit-vps-cert-deploy' "$WORK_DIR/acme-install.log" &&
  grep -qF 'Reload successful' "$WORK_DIR/acme-install.log" ||
  { echo "ERROR: acme.sh did not verify the Nginx certificate deployment hook" >&2; exit 1; }

[[ -x /usr/local/x-ui/x-ui ]] || { echo "ERROR: pinned 3x-ui binary is missing" >&2; exit 1; }
[[ -s /etc/x-ui/install-result.env ]] || { echo "ERROR: 3x-ui private access settings are missing" >&2; exit 1; }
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
