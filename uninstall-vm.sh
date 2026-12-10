#!/usr/bin/env bash
# muse-bot-deploy — VM 端解除安裝 / 還原
#
# 預設還原：移除本包的 runtime hook 自檢（定義與腳本；定義移除前先備份）、
# 停用並移除 tailcat 服務與 /etc units、daemon-reload。家目錄裡的 binary、
# 金鑰、位址檔、canonical 副本與日誌都保留（重跑 install-vm.sh 就能回來，
# 金鑰保留代表位址不變）。hook 的排程與執行紀錄由 runtime 擁有，不刪。
#
# --purge：額外刪除本部署在 tailcat/ 下新增的檔案（vm-deploy.env、run-orca.sh、
# run-ssh.sh），但保留 binary、金鑰、*.addr、備份檔與既有的 install-or-restore.sh。
#
# 安全性：沒有 --yes 也沒有 --dry-run 時只印計畫並以 exit 2 結束。
# 需要 root；--dry-run 時非 root 也可預覽。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

CONFIG_FILE="${MUSE_BOT_DEPLOY_CONFIG:-$SCRIPT_DIR/config.env}"
DRY_RUN=0
ASSUME_YES=0
PURGE=0
FAILURES=0

usage() {
  cat <<'EOF'
Usage: sudo uninstall-vm.sh [options]
  --config FILE   設定檔（預設 ./config.env）
  --dry-run       只印出會執行的指令，不改東西
  --yes           確認執行還原（沒有 --yes 也沒有 --dry-run 時只印計畫）
  --purge         額外刪除 tailcat/ 下本部署新增的檔案（保留 binary/金鑰/位址檔/hook 紀錄）
  -h, --help      這段說明
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --purge) PURGE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) mb_die "未知參數：$1（--help 看用法）" ;;
  esac
done

PLAN_ONLY=0
if [ "$ASSUME_YES" != "1" ] && [ "$DRY_RUN" != "1" ]; then
  PLAN_ONLY=1
  DRY_RUN=1
  mb_warn "未加 --yes：只印還原計畫，不實際執行"
fi
export DRY_RUN

mb_load_config "$CONFIG_FILE"
mb_apply_defaults

[ -n "${VM_HOME:-}" ] || mb_die "VM_HOME 未設定：請在 config.env 填 VM 家目錄（或 VM_USER 讓腳本推導 /home/<user>）"
TC_DIR="$VM_HOME/tailcat"
HOOK_DEF="$VM_HOME/hooks/definitions/tailcat-health.json"
HOOK_SCRIPT="$VM_HOME/hooks/scripts/tailcat-health.sh"
# shellcheck disable=SC2088 # runtime script_path 的字面值，刻意不展開
HOOK_SCRIPT_PATH="~/hooks/scripts/tailcat-health.sh"

if [ "$(id -u)" != "0" ] && [ "$PLAN_ONLY" != "1" ]; then
  mb_die "需要 root，請以 sudo ./uninstall-vm.sh 執行（--dry-run 可非 root 預覽）"
fi

note_fail() { FAILURES=$((FAILURES + 1)); mb_warn "還原步驟失敗（繼續其餘步驟）：$*"; }

remove_hook() {
  if ! command -v python3 >/dev/null 2>&1; then
    mb_warn "找不到 python3，略過 hook 定義移除（定義與腳本保留）"
    return 0
  fi
  local rc=0
  python3 "$SCRIPT_DIR/lib/hook_patch.py" --file "$HOOK_DEF" --script-path "$HOOK_SCRIPT_PATH" --remove --check || rc=$?
  if [ "$rc" = "1" ]; then
    mb_warn "hook 定義不符合本包預期（id/script_path 不符），保留不刪"
    return 0
  fi
  if [ "$rc" = "0" ]; then
    mb_log "hook 定義不存在，略過"
  elif [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] 備份後移除 hook 定義 %s\n' "$HOOK_DEF"
  else
    cp -a "$HOOK_DEF" "$HOOK_DEF.bak-$(date +%Y%m%d%H%M%S)-muse-bot-deploy" 2>/dev/null || true
    python3 "$SCRIPT_DIR/lib/hook_patch.py" --file "$HOOK_DEF" --script-path "$HOOK_SCRIPT_PATH" --remove >/dev/null \
      || note_fail "移除 hook 定義"
  fi
  if [ -f "$HOOK_SCRIPT" ]; then
    if cmp -s "$SCRIPT_DIR/vm/tailcat-health.sh" "$HOOK_SCRIPT"; then
      mb_run rm -f "$HOOK_SCRIPT" || note_fail "移除 hook 腳本"
    else
      mb_warn "hook 腳本內容與本包不同（可能被修改過），保留不刪：$HOOK_SCRIPT"
    fi
  fi
}

main() {
  mb_log "VM 端還原開始（VM_HOME：$VM_HOME，dry-run：$DRY_RUN，purge：$PURGE）"
  remove_hook
  mb_run systemctl disable --now tailcat-hook-guard.timer || true
  mb_run systemctl disable --now tailcat-orca.service tailcat-ssh.service || note_fail "停用 tailcat 服務"
  local name
  for name in tailcat-orca.service tailcat-ssh.service tailcat-hook-guard.service tailcat-hook-guard.timer; do
    mb_run rm -f "/etc/systemd/system/$name"
  done
  mb_run systemctl daemon-reload || note_fail "daemon-reload"
  mb_run systemctl reset-failed tailcat-orca.service tailcat-ssh.service tailcat-hook-guard.service tailcat-hook-guard.timer || true

  if [ "$PURGE" = "1" ]; then
    for name in vm-deploy.env run-orca.sh run-ssh.sh hook-guard.sh tailcat-hook-guard.service tailcat-hook-guard.timer; do
      if [ "$DRY_RUN" = "1" ]; then
        printf '[dry-run] rm -f %s/%s\n' "$TC_DIR" "$name"
      elif [ -e "$TC_DIR/$name" ]; then
        rm -f "$TC_DIR/$name"
      fi
    done
    mb_log "purge 完成：保留 binary、金鑰、*.addr、install-or-restore.sh 與備份檔"
  else
    mb_log "未加 --purge：$TC_DIR 下的檔案全部保留（重跑 install-vm.sh 可回復）"
  fi

  if [ "$PLAN_ONLY" = "1" ]; then
    mb_warn "這是還原計畫，尚未執行。確認無誤後加 --yes 重跑"
    exit 2
  fi
  if [ "$FAILURES" -gt 0 ]; then
    mb_err "還原完成但有 $FAILURES 個步驟失敗，見上方 WARN"
    exit 1
  fi
  mb_ok "VM 端還原完成"
}

main "$@"
