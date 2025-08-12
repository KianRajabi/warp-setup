#!/usr/bin/env bash
# WireGuard WARP setup via wgcf (GitHub-ready)
# - English-only output
# - Robust logging
# - Clean tmp folder on exit
# - Clear errors, idempotent where possible

set -Eeuo pipefail

############################
# Config
############################
WGCF_VERSION="2.2.22"
WGCF_URL="https://github.com/ViRb3/wgcf/releases/download/v${WGCF_VERSION}/wgcf_${WGCF_VERSION}_linux_amd64"
WGCF_BIN="/usr/bin/wgcf"
WG_DIR="/etc/wireguard"
WG_PROFILE_DEST="${WG_DIR}/warp.conf"

############################
# Logging setup
############################
LOGDIR_DEFAULT="/var/log"
TS="$(date +%Y%m%d-%H%M%S)"
LOGFILE="${LOGDIR_DEFAULT}/warp-setup-${TS}.log"

# If /var/log is not writable (edge cases), fallback to /tmp
{ touch "$LOGFILE" 2>/dev/null || LOGFILE="/tmp/warp-setup-${TS}.log"; } >/dev/null

exec > >(tee -a "$LOGFILE") 2>&1

############################
# Temp workspace + cleanup
############################
WORKDIR="$(mktemp -d /tmp/wgcf-XXXXXX)"
cleanup() {
  # Remove temp workspace
  if [[ -d "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
}
trap cleanup EXIT

error_handler() {
  local exit_code=$?
  echo "ERROR: Script failed (exit code: ${exit_code})."
  echo "Check the log file for details: ${LOGFILE}"
  exit "$exit_code"
}
trap error_handler ERR

############################
# Helpers
############################
require_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Please run this script as root or with sudo."
    exit 1
  fi
}

require_cmd() {
  local cmd="$1"
  local pkg="$2"   # suggested deb package to install if missing
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Command '$cmd' not found. Attempting to install '$pkg'..."
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg"
  fi
}

systemd_available() {
  command -v systemctl >/dev/null 2>&1
}

############################
# Main
############################
main() {
  echo "=== WireGuard WARP setup started @ ${TS} ==="
  echo "Log file: ${LOGFILE}"
  require_root

  echo "[1/9] Ensuring base tools (curl, awk, sed, grep) are available..."
  require_cmd curl curl
  require_cmd awk gawk || true
  require_cmd sed sed || true
  require_cmd grep grep || true

  echo "[2/9] Downloading wgcf ${WGCF_VERSION}..."
  curl -fsSL "$WGCF_URL" -o "${WORKDIR}/wgcf"
  install -m 0755 "${WORKDIR}/wgcf" "${WGCF_BIN}"
  echo "Installed wgcf to ${WGCF_BIN}"

  echo "[3/9] Registering wgcf (accepting ToS)..."
  # Be idempotent: if account.json already exists, wgcf register exits with error; ignore that.
  (cd "$WORKDIR" && "${WGCF_BIN}" register --accept-tos) || echo "Note: wgcf account may already be registered. Continuing."

  echo "[4/9] Generating wgcf configuration..."
  pushd "$WORKDIR" >/dev/null
  "${WGCF_BIN}" generate
  if [[ ! -f "wgcf-profile.conf" ]]; then
    echo "Error: wgcf-profile.conf not found after generation."
    exit 1
  fi

  echo "[5/9] Injecting 'Table = off' into [Interface] (only once)..."
  if ! grep -qE '^[[:space:]]*Table[[:space:]]*=[[:space:]]*off[[:space:]]*$' wgcf-profile.conf; then
    awk '
      BEGIN{added=0}
      /^\[Interface\]/{inif=1}
      inif==1 && /^MTU[[:space:]]*=/ && added==0 {
        print $0 RS "Table = off"
        added=1
        next
      }
      /^\[Peer\]/{inif=0}
      {print}
    ' wgcf-profile.conf > wgcf-profile.conf.tmp
    mv wgcf-profile.conf.tmp wgcf-profile.conf
  else
    echo "Table = off already present. No change."
  fi
  popd >/dev/null

  echo "[6/9] Installing dependencies (wireguard-dkms, wireguard-tools, resolvconf)..."
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y wireguard-dkms wireguard-tools resolvconf

  echo "[7/9] Placing configuration at ${WG_PROFILE_DEST} (with backup if exists)..."
  mkdir -p "$WG_DIR"
  if [[ -f "$WG_PROFILE_DEST" ]]; then
    local_bak="${WG_PROFILE_DEST}.bak.$(date +%s)"
    cp -a "$WG_PROFILE_DEST" "$local_bak"
    echo "Backup created: $local_bak"
  fi
  mv "${WORKDIR}/wgcf-profile.conf" "$WG_PROFILE_DEST"
  chown root:root "$WG_PROFILE_DEST"
  chmod 600 "$WG_PROFILE_DEST"

  echo "[8/9] Enabling and starting wg-quick@warp..."
  if systemd_available; then
    systemctl enable --now wg-quick@warp
    systemctl is-active --quiet wg-quick@warp && echo "Service wg-quick@warp is active." || {
      echo "Warning: wg-quick@warp not active. Check: systemctl status wg-quick@warp"
    }
  else
    echo "Systemd not available. You can bring it up manually with:"
    echo "  wg-quick up ${WG_PROFILE_DEST%.*}"
  fi

  echo "[9/9] Verifying interface state (best-effort)..."
  if command -v wg >/dev/null 2>&1; then
    wg show || echo "Note: 'wg show' failed (non-fatal)."
  fi
  if command -v ip >/dev/null 2>&1; then
    ip addr show || true
  fi

  echo "=== Setup complete ==="
  echo "- Config: ${WG_PROFILE_DEST}"
  echo "- Status: systemctl status wg-quick@warp"
  echo "- Stop/Start: systemctl stop/start wg-quick@warp"
  echo "- Log file: ${LOGFILE}"
}

main "$@"
