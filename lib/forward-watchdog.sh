#!/usr/bin/env bash
# forward watchdog：本機 tailcat forward 的連線存活檢查（systemd timer 觸發）。
#
#為什麼需要它：tailcat forward 行程在遠端連線死掉（VM 重建/重啟、tailcat 服務
# 重啟）後不會自己退出——監聽埠還在、systemd 顯示 active，但轉發連線永遠掛住，
# 只有手動重啟該服務才會恢復（2026-12-10 實測兩次）。systemd 的 Restart=always
# 只對「行程退出」有效，對「行程活著但連線死了」無效，所以需要外部探測：
#   1. 服務未 active → start（RestartSec 之外的保險）
#   2. HTTP 探測通 → 什麼都不做
#   3. HTTP 探測不通 → 先 tailcat ping 確認 VM 端 tailcat 本體還在不在：
#      ping 不通 = VM 端還沒起來（重建還原中），重啟本機 forward 也沒用，本輪略過；
#      ping 通 = VM tailcat 活著但本機 forward 的連線已失效，restart 該服務。
#
#清單檔（FORWARD_WATCHDOG_LIST，TSV，一行一條 forward）：
#   <unit>\t<probe_url>\t<addr_file>\t<tailcat_bin>
#addr_file 內容是憑證（tailcat 位址）：本腳本只在執行期讀入傳給 ping，不印出。
#測試可用 FORWARD_WATCHDOG_CURL_BIN / FORWARD_WATCHDOG_SYSTEMCTL_BIN 注入假指令。
set -uo pipefail

LIST_FILE="${FORWARD_WATCHDOG_LIST:-$HOME/.config/orca/muse-server/forward-watchdog.list}"
CURL_BIN="${FORWARD_WATCHDOG_CURL_BIN:-curl}"
SYSTEMCTL_BIN="${FORWARD_WATCHDOG_SYSTEMCTL_BIN:-systemctl}"
PROBE_TIMEOUT="${FORWARD_WATCHDOG_PROBE_TIMEOUT:-5}"
PING_TIMEOUT="${FORWARD_WATCHDOG_PING_TIMEOUT:-15}"

log() { printf '[forward-watchdog] %s\n' "$*"; }

if [ ! -s "$LIST_FILE" ]; then
  log "清單不存在或為空，略過：$LIST_FILE"
  exit 0
fi

# 最後一行沒有換行結尾時 read 仍會回傳非零，必须用 || [ -n "$unit" ] 接住，
# 否則清單最後一條（只有一條時即全部）會被跳過、迴圈零次執行（2026-12-10 實測）。
while IFS="$(printf '\t')" read -r unit probe_url addr_file tailcat_bin || [ -n "${unit:-}" ]; do
  [ -n "${unit:-}" ] || continue
  case "$unit" in '#'*) continue ;; esac
  if ! "$SYSTEMCTL_BIN" --user is-active --quiet "$unit" 2>/dev/null; then
    log "$unit 未 active，啟動中（下一輪探測確認是否真的能服務）"
    "$SYSTEMCTL_BIN" --user start "$unit" 2>/dev/null || log "$unit 啟動失敗，下一輪再試"
    continue
  fi
  if "$CURL_BIN" -fs -m "$PROBE_TIMEOUT" -o /dev/null "$probe_url" 2>/dev/null; then
    log "$unit 探測 OK"
    continue
  fi
  # 探測不通：區分「VM tailcat 本體不在」與「本機 forward 連線已失效」。
  if [ -n "${tailcat_bin:-}" ] && [ -s "${addr_file:-}" ] && command -v timeout >/dev/null 2>&1; then
    if ! timeout "$PING_TIMEOUT" "$tailcat_bin" ping "$(cat "$addr_file")" >/dev/null 2>&1; then
      log "$unit 探測不通且 tailcat ping 也不通（VM 端可能還沒起來），本輪不重啟"
      continue
    fi
  fi
  log "$unit 探測不通但 tailcat ping 通：forward 連線已失效，重啟服務"
  "$SYSTEMCTL_BIN" --user restart "$unit" 2>/dev/null || log "$unit 重啟失敗，下一輪再試"
done < "$LIST_FILE"

exit 0
