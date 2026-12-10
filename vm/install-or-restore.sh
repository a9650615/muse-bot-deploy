#!/usr/bin/env bash
# install-or-restore — tailcat 伺服器一鍵安裝 / 還原 / 重啟（idempotent）
#
# 依序還原：
#   1. tailcat binary（缺失或壞掉才下載；下載後 SHA256 校驗）
#   2. 伺服器金鑰 orca/ssh（缺了才 genkey；注意：重生金鑰會改變 tailcat 位址）
#   3. /etc/systemd/system/tailcat-{orca,ssh}.service（來源是本目錄 canonical 副本）
#   4. enable + restart（除非 --no-start），最後 ping 驗證
#
# 設定來自同目錄 vm-deploy.env（install-vm.sh 產生）：區域、proxy、版本、校驗值。
# 路徑一律由腳本位置推導，不寫死家目錄。
# 用法：install-or-restore.sh [--no-start]；日誌：restore.log（同目錄）
set -u

TC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM_HOME_DIR="$(dirname "$TC_DIR")"
BIN="$TC_DIR/tailcat"
LOG="$TC_DIR/restore.log"
KEYS_DIR="$VM_HOME_DIR/.config/tailcat/keys"

load_sidecar() {
  local f="$TC_DIR/vm-deploy.env" line key val
  [ -f "$f" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      VM_TAILCAT_REGION|VM_EGRESS_PROXY|VM_ORCA_PORT|VM_TAILCAT_SSH_MODE|TAILCAT_VERSION|TAILCAT_TARBALL_SHA256|TAILCAT_API_ASSET_TARBALL|TAILCAT_API_ASSET_CHECKSUMS) ;;
      *) continue ;;
    esac
    printf -v "$key" '%s' "$val"
  done < "$f"
}
load_sidecar
: "${TAILCAT_VERSION:=0.8.0}"
: "${TAILCAT_TARBALL_SHA256:=}"
TARBALL="tailcat_${TAILCAT_VERSION}_linux_amd64.tar.gz"

log() { echo "[$(date -Is)] $*" | tee -a "$LOG"; }
mkdir -p "$TC_DIR" "$KEYS_DIR"

DO_START=1
for a in "$@"; do
  case "$a" in --no-start) DO_START=0 ;; esac
done

# egress proxy（從 vm-deploy.env 的無認證形式；沒有就靠環境既有值）
if [ -n "${VM_EGRESS_PROXY:-}" ]; then
  export HTTP_PROXY="${VM_EGRESS_PROXY}"
  export HTTPS_PROXY="${VM_EGRESS_PROXY}"
  export ALL_PROXY="${VM_EGRESS_PROXY}"
  export http_proxy="${VM_EGRESS_PROXY}"
  export https_proxy="${VM_EGRESS_PROXY}"
  export all_proxy="${VM_EGRESS_PROXY}"
  export NO_PROXY="${NO_PROXY:-localhost,127.0.0.1,::1}"
  export no_proxy="${no_proxy:-localhost,127.0.0.1,::1}"
fi
export HOME="$VM_HOME_DIR"

# 1. Binary ------------------------------------------------------------------
if [ ! -x "$BIN" ] || ! "$BIN" --version >/dev/null 2>&1; then
  log "tailcat binary missing/broken, downloading v$TAILCAT_VERSION"
  cd "$TC_DIR" || exit 1
  DL_OK=0
  if [ -n "${TAILCAT_API_ASSET_TARBALL:-}" ]; then
    if curl -fL --retry 2 --max-time 180 -H "Accept: application/octet-stream" \
        -o "$TARBALL" "https://api.github.com/repos/tailscale/tailcat/releases/assets/$TAILCAT_API_ASSET_TARBALL" >>"$LOG" 2>&1; then
      DL_OK=1
    else
      log "API asset download failed, trying direct releases URL"
    fi
  fi
  if [ "$DL_OK" != "1" ]; then
    if curl -fL --retry 2 --max-time 180 \
        -o "$TARBALL" "https://github.com/tailscale/tailcat/releases/download/v$TAILCAT_VERSION/$TARBALL" >>"$LOG" 2>&1; then
      DL_OK=1
    fi
  fi
  [ "$DL_OK" = "1" ] || { log "ERROR: download failed"; exit 1; }
  if [ -n "$TAILCAT_TARBALL_SHA256" ]; then
    echo "$TAILCAT_TARBALL_SHA256  $TARBALL" | sha256sum -c - >>"$LOG" 2>&1 \
      || { log "ERROR: checksum mismatch"; exit 1; }
  else
    log "NOTE: no TAILCAT_TARBALL_SHA256 configured, skipping checksum verification"
  fi
  tar -xzf "$TARBALL" >>"$LOG" 2>&1 || { log "ERROR: extract failed"; exit 1; }
  chmod +x "$BIN"
  log "binary restored: $($BIN --version 2>/dev/null)"
else
  log "binary OK: $($BIN --version 2>/dev/null)"
fi

# 2. Keys ---------------------------------------------------------------------
for k in orca ssh; do
  if [ ! -f "$KEYS_DIR/$k.private.json" ]; then
    log "key '$k' missing, regenerating (ADDRESS WILL CHANGE)"
    if [ -n "${VM_TAILCAT_REGION:-}" ]; then
      (cd "$TC_DIR" && ./tailcat genkey --key="$k" --region="$VM_TAILCAT_REGION" >>"$LOG" 2>&1) \
        || { log "ERROR: genkey $k failed"; exit 1; }
    else
      (cd "$TC_DIR" && ./tailcat genkey --key="$k" >>"$LOG" 2>&1) \
        || { log "ERROR: genkey $k failed"; exit 1; }
    fi
  fi
done
log "keys OK: $($BIN genkey --list 2>/dev/null | tr '\n' ' ')"

# 3. Systemd units --------------------------------------------------------------
for s in orca ssh; do
  if [ -f "$TC_DIR/tailcat-$s.service" ]; then
    cp "$TC_DIR/tailcat-$s.service" "/etc/systemd/system/tailcat-$s.service"
  else
    log "WARNING: $TC_DIR/tailcat-$s.service missing, cannot install systemd unit"
  fi
done
systemctl daemon-reload >>"$LOG" 2>&1 || log "NOTE: daemon-reload failed"

# 4. Start / verify ---------------------------------------------------------------
if [ "$DO_START" = "1" ]; then
  for s in orca ssh; do
    systemctl enable "tailcat-$s.service" >>"$LOG" 2>&1 || log "NOTE: enable tailcat-$s failed"
    systemctl restart "tailcat-$s.service" >>"$LOG" 2>&1 || log "NOTE: restart tailcat-$s failed"
  done
  sleep 5
  for s in orca ssh; do
    log "tailcat-$s.service: $(systemctl is-active "tailcat-$s.service" 2>/dev/null || echo unknown)"
  done
  for s in orca ssh; do
    if [ -s "$TC_DIR/$s.addr" ]; then
      if timeout 30 "$BIN" ping "$(cat "$TC_DIR/$s.addr")" >>"$LOG" 2>&1; then
        log "health check OK: tailcat ping to $s address succeeded"
      else
        log "WARNING: tailcat ping to $s address failed (see log)"
      fi
    fi
  done
fi
log "install-or-restore done"
exit 0
