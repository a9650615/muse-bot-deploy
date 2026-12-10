#!/usr/bin/env bash
# tailcat-health — runtime 托管 hook 的檢查腳本（每 15 分鐘由 runtime 觸發）
#
# 契約（與 runtime 的一致）：健康或修好 → silent()；嘗試還原一次後仍不健康 → wake()
# 通知，payload 只含服務狀態與 restore.log 尾巴。tailcat 位址只在執行時讀取、
# 永遠不印出（SSH 位址即 root 憑證）。位址/埠由本腳本位置與同目錄群的
# vm-deploy.env 推導，不寫死家目錄；VM_ORCA_PORT 缺省 6768。
#
# 安裝位置：~/hooks/scripts/tailcat-health.sh（定義檔見 ~/hooks/definitions/）。
# 手動執行時若沒有 HATCH_HOOK_RUNTIME，silent/log/wake 退回印到 stdout 的簡易版。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM_HOME_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
TAILCAT_DIR="$VM_HOME_DIR/tailcat"
RESTORE_SH="$TAILCAT_DIR/install-or-restore.sh"
LOG_FILE="$TAILCAT_DIR/restore.log"
TAILCAT_BIN="$TAILCAT_DIR/tailcat"
ORCA_ADDR_FILE="$TAILCAT_DIR/orca.addr"

load_sidecar() {
  local f="$TAILCAT_DIR/vm-deploy.env" line key val
  [ -f "$f" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      ''|'#'*) continue ;;
    esac
    key="${line%%=*}"
    val="${line#*=}"
    case "$key" in
      VM_ORCA_PORT) ;;
      *) continue ;;
    esac
    printf -v "$key" '%s' "$val"
  done < "$f"
}
load_sidecar
: "${VM_ORCA_PORT:=6768}"

if [ -n "${HATCH_HOOK_RUNTIME:-}" ] && [ -f "${HATCH_HOOK_RUNTIME:-}" ]; then
  # shellcheck disable=SC1090,SC1091 # runtime 注入的路徑，無法靜態追蹤
  source "$HATCH_HOOK_RUNTIME"
else
  silent() { printf 'silent: %s\n' "$1"; }
  log() { printf 'log: %s %s\n' "$1" "${2:-}"; }
  wake() { printf 'wake: %s\n%s\n' "$1" "$2"; }
fi

check_tailcat() {
  systemctl is-active --quiet tailcat-orca.service 2>/dev/null || return 1
  systemctl is-active --quiet tailcat-ssh.service 2>/dev/null || return 1
  curl -fs -m 10 -o /dev/null "http://127.0.0.1:$VM_ORCA_PORT/" 2>/dev/null || return 1
  # DERP ping：位址執行時讀、絕不印出；慢 ping 不能誤報（放寬到 60 秒）。
  local addr
  addr="$(cat "$ORCA_ADDR_FILE" 2>/dev/null || true)"
  [ -n "$addr" ] || return 1
  timeout 60 "$TAILCAT_BIN" ping "$addr" >/dev/null 2>&1 || return 1
  return 0
}

if check_tailcat; then
  silent "tailcat healthy" '{"orca_service":"active","ssh_service":"active","http":200,"ping":"ok"}'
fi

# 以下是第一次檢查不健康。
if [ "${HATCH_HOOK_DRY_RUN:-0}" = "1" ]; then
  log "dry-run: tailcat unhealthy, would run restore then recheck" '{"dry_run":true}'
  silent "dry-run tailcat unhealthy, restore skipped" '{"dry_run":true}'
fi

log "tailcat unhealthy, attempting restore" '{"unhealthy":true}'
restore_ok=0
if timeout 540 "$RESTORE_SH" >>"$LOG_FILE" 2>&1; then
  restore_ok=1
else
  log "tailcat restore script exited non-zero" '{"restore_ok":false}'
fi

if check_tailcat; then
  log "tailcat restored" '{"restore_ok":true}'
  silent "tailcat restored by hook" '{"restored":true}'
fi

# 嘗試還原一次後仍不健康：wake（payload 只含服務狀態與 log 尾巴，無位址）。
orca_svc="$(systemctl is-active tailcat-orca.service 2>&1 || true)"
ssh_svc="$(systemctl is-active tailcat-ssh.service 2>&1 || true)"
log_tail="$(tail -n 20 "$LOG_FILE" 2>/dev/null || true)"
payload="$(python3 -c 'import json,sys; print(json.dumps({"orca_service": sys.argv[1], "ssh_service": sys.argv[2], "restore_ok": sys.argv[3], "log_tail": sys.argv[4]}))' "$orca_svc" "$ssh_svc" "$restore_ok" "$log_tail")"
wake "tailcat unhealthy after restore attempt" "$payload"
