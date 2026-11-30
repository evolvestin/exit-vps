#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

VERSION="v3.10.2"
CHECK=0
ADDRESS=""
SERVER_NAME=""
TARGET=""
PORT=443
while (($#)); do
  case "$1" in
    --check) CHECK=1; shift ;;
    --address) ADDRESS="${2:-}"; shift 2 ;;
    --server-name) SERVER_NAME="${2:-}"; shift 2 ;;
    --reality-target) TARGET="${2:-}"; shift 2 ;;
    --port) PORT="${2:-}"; shift 2 ;;
    -h|--help)
      echo "usage: $0 [--check] --address HOST --server-name SNI --reality-target HOST:PORT [--port PORT]"
      exit 0 ;;
    *) echo "ERROR: unknown argument $1" >&2; exit 2 ;;
  esac
done
[[ $EUID -eq 0 ]] || { echo "ERROR: run as root" >&2; exit 1; }
[[ -n "$ADDRESS" && -n "$SERVER_NAME" && -n "$TARGET" ]] || { echo "ERROR: address, server-name and reality-target are required" >&2; exit 2; }
[[ "$PORT" =~ ^[0-9]+$ ]] && ((PORT >= 1 && PORT <= 65535)) || { echo "ERROR: invalid port" >&2; exit 1; }
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
PROVISIONER="$SCRIPT_DIR/provision.py"
PREFLIGHT="$SCRIPT_DIR/preflight.py"
[[ -f "$PROVISIONER" ]] || { echo "ERROR: provision.py is missing" >&2; exit 1; }
[[ -f "$PREFLIGHT" ]] || { echo "ERROR: preflight.py is missing" >&2; exit 1; }
preflight_args=(--address "$ADDRESS" --server-name "$SERVER_NAME" --reality-target "$TARGET" --port "$PORT")
python3 "$PREFLIGHT" "${preflight_args[@]}"
if [[ $CHECK -eq 1 ]]; then
  echo "Preflight mode complete; no packages, firewall, files, or services were changed."
  exit 0
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl openssl python3
if ! command -v x-ui >/dev/null 2>&1; then
  work=/run/exit-vps-installer
  install -d -m 700 "$work"
  installer="$work/install.sh"
  log="$work/install.log"
  curl --fail --silent --show-error --location \
    "https://raw.githubusercontent.com/MHSanaei/3x-ui/$VERSION/install.sh" -o "$installer"
  chmod 700 "$installer"
python3 - "$installer" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
old = 'bind_local="n"'
if text.count(old) != 1:
    raise SystemExit("Pinned installer changed; refusing an unsafe panel bind")
path.write_text(text.replace(old, 'bind_local="y"', 1))
PY

  if ! XUI_SSL_MODE=none XUI_NONINTERACTIVE=1 bash "$installer" "$VERSION" >"$log" 2>&1; then
    rm -f "$installer" "$log"; rmdir "$work"
    echo "ERROR: official installer failed; private output was discarded" >&2
    exit 1
  fi
  rm -f "$installer" "$log"; rmdir "$work"
fi
[[ -s /etc/x-ui/install-result.env ]] || { echo "ERROR: private 3x-ui install settings missing" >&2; exit 1; }
chmod 600 /etc/x-ui/install-result.env
xui="$(command -v x-ui)"
. /etc/x-ui/install-result.env
[[ "${XUI_PANEL_PORT:-}" =~ ^[0-9]+$ ]] || { echo "ERROR: 3x-ui panel port missing" >&2; exit 1; }
"$xui" setting -listenIP 127.0.0.1 >/dev/null 2>&1
python3 - <<'PYTHON'
import sqlite3
from pathlib import Path
path = Path("/etc/x-ui/x-ui.db")
if not path.is_file():
    raise SystemExit("ERROR: 3x-ui database missing; refusing to start public subscription listener")
with sqlite3.connect(path) as db:
    exists = db.execute("SELECT 1 FROM settings WHERE key = 'subListen' LIMIT 1").fetchone()
    if exists:
        db.execute("UPDATE settings SET value = '127.0.0.1' WHERE key = 'subListen'")
    else:
        db.execute("INSERT INTO settings (key, value) VALUES ('subListen', '127.0.0.1')")
    value = db.execute("SELECT value FROM settings WHERE key = 'subListen' LIMIT 1").fetchone()
    if not value or value[0] != '127.0.0.1':
        raise SystemExit("ERROR: could not set subscription listener to loopback")
PYTHON
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow "$PORT/tcp" comment "Exit VPS inbound" >/dev/null
fi
systemctl stop x-ui >/dev/null 2>&1 || true
systemctl enable --now x-ui >/dev/null
systemctl is-enabled --quiet x-ui || { echo "ERROR: x-ui is not enabled" >&2; exit 1; }
systemctl is-active --quiet x-ui || { echo "ERROR: x-ui did not start" >&2; exit 1; }
python3 "$PROVISIONER" --address "$ADDRESS" --server-name "$SERVER_NAME" --reality-target "$TARGET" --port "$PORT"
systemctl show x-ui -p Restart --value | grep -qx on-failure ||
  { echo "ERROR: unexpected x-ui restart policy" >&2; exit 1; }
ss -H -ltn "sport = :$PORT" | grep -q . ||
  { echo "ERROR: Xray listener TCP/$PORT is not active" >&2; exit 1; }
panel_listener="$(ss -H -ltn "sport = :${XUI_PANEL_PORT}")"
[[ -n "$panel_listener" ]] || { echo "ERROR: panel listener was not found" >&2; exit 1; }
if ! awk '$4 ~ /^127[.]0[.]0[.]1:/ { next } { bad=1 } END { exit bad }' <<<"$panel_listener"; then
  echo "ERROR: panel is not listening only on loopback" >&2
  exit 1
fi
sub_listener="$(ss -H -ltn "sport = :2096")"
if [[ -n "$sub_listener" ]] && ! awk '$4 ~ /^127[.]0[.]0[.]1:/ || $4 ~ /^\[::1\]:/ { next } { bad=1 } END { exit bad }' <<<"$sub_listener"; then
  echo "ERROR: subscription listener is not loopback-only" >&2
  exit 1
fi
echo "Provisioning complete; x-ui is enabled/active and managed listeners are up."
echo "Private client profile: /etc/exit-vps/outbound.json (root-only)."
if ! command -v ufw >/dev/null 2>&1 || ! ufw status 2>/dev/null | grep -q '^Status: active'; then
  echo "Host UFW is inactive; verify provider firewall allows TCP/$PORT and SSH."
fi
echo "Admin panel is loopback-only; use an SSH tunnel."
