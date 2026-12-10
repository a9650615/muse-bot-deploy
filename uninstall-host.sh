#!/usr/bin/env bash
# muse-bot-deploy — host（本機）端解除安裝 / 還原
#
# 預設還原：停用並移除 forward 服務、移除 Orca 遠端環境、把
# Tailscale OperatorUser 從服務帳號還原給 OWNER_USER。
# 預設「不」刪：服務帳號、Maus bot、token、憑證檔（那些要額外旗標，
# 避免一次還原範圍比預期大）。
#
# 額外旗標：
#   --with-maus     同步移除 team.yaml 的 bot 與房間成員、撤銷專屬 token、
#                   刪除 bot、刪掉服務帳號底下的 token 檔
#   --with-user     額外刪除服務帳號（含家目錄）——通常不用，除非確定要清乾淨
#   --purge-creds  額外刪除本機憑證副本（orca.addr/ssh.addr/pairing-code/狀態檔）
#
# 安全性：沒有 --yes 也沒有 --dry-run 時只印還原計畫並以 exit 2 結束，不改東西。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

CONFIG_FILE="${MUSE_BOT_DEPLOY_CONFIG:-$SCRIPT_DIR/config.env}"
DRY_RUN=0
ASSUME_YES=0
WITH_MAUS=0
WITH_USER=0
PURGE_CREDS=0
FAILURES=0

usage() {
  cat <<'EOF'
Usage: uninstall-host.sh [options]
  --config FILE   設定檔（預設 ./config.env）
  --dry-run       只印出會執行的指令，不改東西
  --yes           確認執行還原（沒有 --yes 也沒有 --dry-run 時只印計畫）
  --with-maus     一併移除 Maus bot 與專屬 token
  --with-user     一併刪除低權限服務帳號（含家目錄）
  --purge-creds   一併刪除本機憑證副本檔
  -h, --help      這段說明
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --with-maus) WITH_MAUS=1; shift ;;
    --with-user) WITH_USER=1; shift ;;
    --purge-creds) PURGE_CREDS=1; shift ;;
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
mb_detect_sudo || true

MAUS_CANDIDATES=()
for _c in "$HOME"/.local/share/openmausbot*/node_modules/.bin/openmausbot; do
  [ -x "$_c" ] && MAUS_CANDIDATES+=("$_c")
done
mb_resolve_bin MAUS_BIN openmausbot "${MAUS_CANDIDATES[@]}" || true
mb_resolve_bin TAILSCALE_BIN tailscale || true
mb_resolve_bin ORCA_BIN orca "$HOME/.config/orca/cli/bin/orca" || true

SERVICE_UNIT_FILE="$SYSTEMD_USER_DIR/$FORWARD_SERVICE.service"
PAIRING_FILE="$CREDS_DIR/pairing-code"
ORCA_ADDR_FILE="$CREDS_DIR/orca.addr"
SSH_ADDR_FILE="$CREDS_DIR/ssh.addr"
PORT_STATE_FILE="$CREDS_DIR/forward-port"

note_fail() { FAILURES=$((FAILURES + 1)); mb_warn "還原步驟失敗（繼續其餘步驟）：$*"; }

remove_forward() {
  if systemctl --user cat "$FORWARD_SERVICE" >/dev/null 2>&1 || [ -f "$SERVICE_UNIT_FILE" ]; then
    mb_run systemctl --user disable --now "$FORWARD_SERVICE" || note_fail "停用 $FORWARD_SERVICE"
    mb_run rm -f "$SERVICE_UNIT_FILE"
    mb_run systemctl --user daemon-reload || true
    mb_ok "forward 服務已移除"
  else
    mb_log "forward 服務不存在，略過"
  fi
}

remove_watchdog() {
  local wd_service="${FORWARD_SERVICE}-watchdog"
  mb_run systemctl --user disable --now "$wd_service.timer" || true
  mb_run rm -f "$SYSTEMD_USER_DIR/$wd_service.service" "$SYSTEMD_USER_DIR/$wd_service.timer"
  mb_run rm -f "$CREDS_DIR/forward-watchdog.sh" "$CREDS_DIR/forward-watchdog.list"
  mb_run systemctl --user daemon-reload || true
  mb_ok "forward watchdog 已移除"
  if [ -n "${FORWARD_TAILNET_PORT:-}" ]; then
    local tn_service="${FORWARD_TAILNET_SERVICE:-${FORWARD_SERVICE}-tailnet}"
    if systemctl --user cat "$tn_service" >/dev/null 2>&1 || [ -f "$SYSTEMD_USER_DIR/$tn_service.service" ]; then
      mb_run systemctl --user disable --now "$tn_service" || note_fail "停用 $tn_service"
      mb_run rm -f "$SYSTEMD_USER_DIR/$tn_service.service"
      mb_run systemctl --user daemon-reload || true
      mb_ok "tailnet forward 服務已移除"
    fi
  fi
}

remove_orca_env() {
  if [ "$ENABLE_ORCA" != "true" ]; then
    mb_log "ENABLE_ORCA 未開啟：略過 Orca 環境移除（既有環境保留不動）"
    return 0
  fi
  [ -n "$ORCA_BIN" ] || { mb_warn "找不到 orca，略過環境移除（也可手動 orca environment rm $VM_NAME）"; return 0; }
  local list_out existing=""
  list_out="$("$ORCA_BIN" environment list 2>/dev/null || true)"
  existing="$(printf '%s\n' "$list_out" | awk -v n="$VM_NAME" '$2 == n {print $3; exit}')"
  if [ -n "$existing" ]; then
    mb_run "$ORCA_BIN" environment rm "$VM_NAME" || note_fail "移除 Orca 環境 $VM_NAME"
  else
    mb_log "Orca 環境 '$VM_NAME' 不存在，略過"
  fi
}

restore_operator() {
  [ -n "${TAILSCALE_BIN:-}" ] || { mb_log "找不到 tailscale，略過 OperatorUser 還原"; return 0; }
  local prefs operator=""
  prefs="$("$TAILSCALE_BIN" debug prefs 2>/dev/null || true)"
  [ -n "$prefs" ] || { mb_log "tailscale debug prefs 無輸出，略過"; return 0; }
  operator="$(printf '%s' "$prefs" | python3 -c 'import sys,json; print((json.load(sys.stdin).get("OperatorUser") or ""))' 2>/dev/null || true)"
  if [ "$operator" = "$SERVICE_USER" ]; then
    if [ -n "$OWNER_USER" ] && [ "$OWNER_USER" != "$SERVICE_USER" ]; then
      if [ "$DRY_RUN" != "1" ]; then mb_require_sudo; fi
      mb_run "${SUDO_CMD[@]}" "$TAILSCALE_BIN" set --operator="$OWNER_USER" || note_fail "還原 OperatorUser"
    else
      mb_warn "OperatorUser 是服務帳號但 OWNER_USER 未設定，無法自動還原；請手動 tailscale set --operator=<你的帳號>"
    fi
  else
    mb_log "OperatorUser 不是服務帳號，不需要還原"
  fi
}

remove_maus() {
  [ -n "$MAUS_BIN" ] || { mb_warn "找不到 openmausbot，--with-maus 略過（bot/token 需人工處理）"; return 0; }
  local home token_path
  home="$(mb_user_home "$SERVICE_USER" || true)"
  [ -n "$home" ] || home="/home/$SERVICE_USER"
  token_path="$home/.config/openmausbot/token"
  if [ -n "${MAUS_TEAM_FILE:-}" ] && [ -f "$MAUS_TEAM_FILE" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      printf '[dry-run] 從 %s 移除 bot %q 與房間成員（先備份）並 team apply\n' "$MAUS_TEAM_FILE" "$MAUS_BOT_NAME"
    else
      local bak
      bak="$MAUS_TEAM_FILE.bak-$(date +%Y%m%d%H%M%S)-muse-bot-deploy-uninstall"
      cp -a "$MAUS_TEAM_FILE" "$bak"
      if python3 "$SCRIPT_DIR/lib/team_edit.py" --file "$MAUS_TEAM_FILE" --bot-name "$MAUS_BOT_NAME" --remove; then
        "$MAUS_BIN" team apply "$MAUS_TEAM_FILE" >/dev/null 2>&1 || note_fail "team apply 套用移除結果（備份：$bak）"
      else
        note_fail "team.yaml 移除 bot（備份：$bak）"
      fi
    fi
  else
    mb_warn "團隊設定檔不存在，略過 team.yaml 還原"
  fi
  local token_id=""
  token_id="$("$MAUS_BIN" token list 2>/dev/null | awk -v want="$MAUS_TOKEN_LABEL" '$1 == want {print $NF; exit}')"
  case "$token_id" in
    *[!0-9a-f-]*|"") token_id="" ;;
  esac
  if [ -n "$token_id" ]; then
    mb_run "$MAUS_BIN" token revoke "$token_id" || note_fail "撤銷 token $MAUS_TOKEN_LABEL"
  else
    mb_log "token $MAUS_TOKEN_LABEL 不在清單上，略過撤銷"
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] 刪除服務帳號底下的 token 檔（sudo rm）\n'
  else
    if sudo -n test -e "$token_path" 2>/dev/null || [ -e "$token_path" ]; then
      mb_detect_sudo || true
      if [ "${#SUDO_CMD[@]}" -gt 0 ]; then
        "${SUDO_CMD[@]}" rm -f "$token_path" || note_fail "刪除 token 檔"
      else
        rm -f "$token_path" || note_fail "刪除 token 檔"
      fi
    fi
  fi
  if "$MAUS_BIN" bots 2>/dev/null | awk -v want="$MAUS_BOT_NAME" '$1 == want {found=1} END {exit !found}'; then
    mb_run "$MAUS_BIN" bots delete "$MAUS_BOT_NAME" --yes || note_fail "刪除 bot $MAUS_BOT_NAME"
  else
    mb_log "bot $MAUS_BOT_NAME 不存在，略過刪除"
  fi
}

remove_user() {
  if id "$SERVICE_USER" >/dev/null 2>&1; then
    if [ "$DRY_RUN" != "1" ]; then mb_require_sudo; fi
    mb_run "${SUDO_CMD[@]}" userdel -r "$SERVICE_USER" || note_fail "刪除帳號 $SERVICE_USER"
  else
    mb_log "服務帳號 $SERVICE_USER 不存在，略過"
  fi
}

purge_creds() {
  local f
  for f in "$PAIRING_FILE" "$ORCA_ADDR_FILE" "$SSH_ADDR_FILE" "$PORT_STATE_FILE"; do
    if [ -e "$f" ]; then
      mb_run rm -f "$f"
    fi
  done
  mb_ok "憑證副本已清除（$CREDS_DIR 內指定檔案）"
}

main() {
  mb_log "host 端還原開始（dry-run：$DRY_RUN）"
  remove_watchdog
  remove_forward
  remove_orca_env
  restore_operator
  if [ "$WITH_MAUS" = "1" ]; then remove_maus; else mb_log "未加 --with-maus：Maus bot 與 token 保留"; fi
  if [ "$PURGE_CREDS" = "1" ]; then purge_creds; else mb_log "未加 --purge-creds：憑證檔保留在 $CREDS_DIR"; fi
  if [ "$WITH_USER" = "1" ]; then remove_user; else mb_log "未加 --with-user：服務帳號 $SERVICE_USER 保留"; fi
  if [ "$PLAN_ONLY" = "1" ]; then
    mb_warn "這是還原計畫，尚未執行。確認無誤後加 --yes 重跑"
    exit 2
  fi
  if [ "$FAILURES" -gt 0 ]; then
    mb_err "還原完成但有 $FAILURES 個步驟失敗，見上方 WARN"
    exit 1
  fi
  mb_ok "host 端還原完成"
}

main "$@"
