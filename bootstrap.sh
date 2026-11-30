#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

[[ $EUID -eq 0 ]] || { echo "ERROR: run with sudo/root" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "ERROR: curl is required for bootstrap" >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { echo "ERROR: tar is required for bootstrap" >&2; exit 1; }
archive="https://codeload.github.com/evolvestin/exit-vps/tar.gz/refs/heads/main?cache=$(date +%s)"
work="$(mktemp -d /run/exit-vps-bootstrap.XXXXXX)"
cleanup_bootstrap() {
  local status=$?
  trap - EXIT INT TERM
  case "$work" in
    /run/exit-vps-bootstrap.*) rm -rf -- "$work" ;;
    *) echo "ERROR: refusing to remove unexpected bootstrap temp path" >&2 ;;
  esac
  exit "$status"
}
trap cleanup_bootstrap EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
curl --fail --silent --show-error --location --connect-timeout 10 --max-time 120 \
  "$archive" -o "$work/source.tar.gz"
tar -xzf "$work/source.tar.gz" --strip-components=1 -C "$work"
bash "$work/ops/exit-vps/install.sh" "$@"
