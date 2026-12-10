#!/usr/bin/env bash
# muse-bot-deploy — host（本機）端安裝
#
# 做四件事（全部 idempotent，重跑只補缺少的、不重複建立）：
#   1. tailcat forward 的 systemd 使用者服務（VM Orca 埠 → 本機空閒埠）
#   2. 用配對碼把 Orca 遠端環境加進本機（endpoint 改寫成本機 forward）
#   3. 低權限服務帳號（無 sudo、密碼鎖定）+ 保證 Tailscale OperatorUser 不被改走
#   4. OpenMausBot 專屬 bot 與 client token（token 存服務帳號家目錄 600）
#
# 既有的 token 絕不重發或撤銷：token 名稱已存在時直接略過。
# 既有的配對絕不更動 environment 名稱衝突以外的東西：名稱已存在但 endpoint
# 不同時停下來報告，不自動覆蓋。
#
# 用法：./install-host.sh [--config FILE] [--dry-run] [--skip-pairing]
#                          [--skip-user] [--skip-maus]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

CONFIG_FILE="${MUSE_BOT_DEPLOY_CONFIG:-$SCRIPT_DIR/config.env}"
SKIP_PAIRING=0
SKIP_USER=0
SKIP_MAUS=0
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: install-host.sh [options]
  --config FILE   設定檔（預設 ./config.env；也可用 MUSE_BOT_DEPLOY_CONFIG）
  --dry-run       只印出會執行的指令，不改任何東西
  --skip-pairing  略過配對碼取得與 Orca 環境新增（ENABLE_ORCA=false 時自動略過）
  --skip-user     略過服務帳號建立檢查
  --skip-maus     略過 OpenMausBot bot 與 token
  -h, --help      這段說明
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --skip-pairing) SKIP_PAIRING=1; shift ;;
    --skip-user) SKIP_USER=1; shift ;;
    --skip-maus) SKIP_MAUS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) mb_die "未知參數：$1（--help 看用法）" ;;
  esac
done
export DRY_RUN

mb_load_config "$CONFIG_FILE"
mb_apply_defaults
if [ "$ENABLE_ORCA" != "true" ]; then
  SKIP_PAIRING=1
  mb_log "ENABLE_ORCA 未開啟：只做 tailcat（forward、帳號、Maus），略過 Orca 配對與 environment 新增"
fi
: "${FORWARD_SERVICE:=muse-server-forward}"
case "$FORWARD_SERVICE" in *[!A-Za-z0-9_.-]*|"") mb_die "FORWARD_SERVICE 格式不合法：$FORWARD_SERVICE" ;; esac

mb_require_cmd python3 "請先安裝 python3"
mb_require_cmd curl "請先安裝 curl"

# 解析指令路徑（自動搜尋慣用位置；找不到的之後會硬失敗並給提示）。
TAILCAT_CANDIDATES=()
if [ -n "${HOMEBREW_PREFIX:-}" ]; then
  TAILCAT_CANDIDATES+=("$HOMEBREW_PREFIX/bin/tailcat")
elif command -v brew >/dev/null 2>&1; then
  _brew_prefix="$(brew --prefix 2>/dev/null || true)"
  [ -n "$_brew_prefix" ] && TAILCAT_CANDIDATES+=("$_brew_prefix/bin/tailcat")
fi
mb_resolve_bin TAILCAT_BIN tailcat "${TAILCAT_CANDIDATES[@]}" || true
mb_resolve_bin ORCA_BIN orca "$HOME/.config/orca/cli/bin/orca" || true
mb_resolve_bin TAILSCALE_BIN tailscale || true
MAUS_CANDIDATES=()
for _c in "$HOME"/.local/share/openmausbot*/node_modules/.bin/openmausbot; do
  [ -x "$_c" ] && MAUS_CANDIDATES+=("$_c")
done
mb_resolve_bin MAUS_BIN openmausbot "${MAUS_CANDIDATES[@]}" || true

[ -n "$TAILCAT_BIN" ] || mb_die "找不到 tailcat；安裝方式見 README（host 端需要 tailcat 才能 forward）"
[ -n "$ORCA_BIN" ] || mb_die "找不到 orca CLI；請先安裝 Orca 並確認 orca 指令可用"
case "$TAILCAT_BIN" in /*) : ;; *) TAILCAT_BIN="$(command -v "$TAILCAT_BIN")" ;; esac

if [ -z "${MAUS_TEAM_FILE:-}" ]; then
  for _cand in "$HOME"/.config/openmausbot*/team.yaml; do
    if [ -f "$_cand" ]; then MAUS_TEAM_FILE="$_cand"; break; fi
  done
fi

PAIRING_FILE="$CREDS_DIR/pairing-code"
ORCA_ADDR_FILE="$CREDS_DIR/orca.addr"
SSH_ADDR_FILE="$CREDS_DIR/ssh.addr"
PORT_STATE_FILE="$CREDS_DIR/forward-port"
SERVICE_UNIT_FILE="$SYSTEMD_USER_DIR/$FORWARD_SERVICE.service"
TMP_CREATED=""

cleanup_tmp() {
  if [ -n "$TMP_CREATED" ] && [ -f "$TMP_CREATED" ]; then
    if command -v shred >/dev/null 2>&1; then shred -u "$TMP_CREATED" 2>/dev/null || rm -f "$TMP_CREATED";
    else rm -f "$TMP_CREATED"; fi
  fi
}
trap cleanup_tmp EXIT

# --- 配對碼取得（檔案不存在才試，從 VM journal 或 pairing.txt，不得印出內容）---
fetch_pairing_if_missing() {
  if [ -s "$PAIRING_FILE" ] && grep -q '^orca://pair?' "$PAIRING_FILE" 2>/dev/null; then
    mb_ok "配對碼檔案已存在（$PAIRING_FILE，未讀內容）"
    return 0
  fi
  if [ "$SKIP_PAIRING" = "1" ]; then
    mb_warn "--skip-pairing：略過配對碼取得"
    return 0
  fi
  [ -s "$SSH_ADDR_FILE" ] || mb_die "缺少配對碼且沒有 SSH 位址檔 $SSH_ADDR_FILE，無法自動取得配對碼；請在 VM 產生新配對碼寫入 $PAIRING_FILE（600）後重跑"
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] tailcat ssh %s@<ssh.addr> <從 VM journal 撈最新 Pairing URL 寫入 %s>\n' "$SSH_USER" "$PAIRING_FILE"
    return 0
  fi
  mb_log "本機沒有配對碼，嘗試從 VM 取得最新配對 URL（不經印出）…"
  local vm_home_re='^[A-Za-z0-9/._-]+$'
  local svc_re='^[A-Za-z0-9@_.-]+$'
  local remote_cmd=""
  if [[ "$VM_ORCA_SERVICE" =~ $svc_re ]]; then
    remote_cmd="_u=\$(journalctl -u $VM_ORCA_SERVICE --no-pager -n 1000 2>/dev/null | grep -o 'orca://pair?[^ ]*' | tail -n 1); "
  fi
  if [[ "$VM_HOME" =~ $vm_home_re ]]; then
    remote_cmd="${remote_cmd}if [ -z \"\${_u:-}\" ]; then _u=\$(cat $VM_HOME/orca/pairing.txt 2>/dev/null | grep -o 'orca://pair?[^ ]*' | head -n 1); fi; "
  fi
  remote_cmd="${remote_cmd}printf '%s' \"\${_u:-}\""
  local fetched=""
  fetched="$("$TAILCAT_BIN" ssh "$SSH_USER@$(cat "$SSH_ADDR_FILE")" "$remote_cmd" </dev/null 2>/dev/null | tail -n 1 | tr -d '\r' || true)"
  case "$fetched" in
    orca://pair?*) : ;;
    *) mb_die "從 VM 沒拿到可辨識的配對 URL；請在 VM 上確認 orca.service 有在跑（journalctl -u orca.service | grep 'Pairing URL'），或手動把配對碼寫入 $PAIRING_FILE（600）後重跑" ;;
  esac
  [ "${#fetched}" -gt 80 ] || mb_die "從 VM 拿到的配對 URL 長度異常（${#fetched}），拒絕寫入"
  mkdir -p "$CREDS_DIR"
  local tmp_f
  tmp_f="$(mktemp "$CREDS_DIR/.pairing.XXXXXX")"
  printf '%s\n' "$fetched" > "$tmp_f"
  chmod 600 "$tmp_f"
  mv "$tmp_f" "$PAIRING_FILE"
  mb_ok "配對碼已寫入 $PAIRING_FILE（600）"
}

# --- 1. forward systemd 使用者服務 -------------------------------------------
FORWARD_PORT=""

ensure_forward_service() {
  [ -s "$ORCA_ADDR_FILE" ] || mb_die "缺少 Orca tailcat 位址檔 $ORCA_ADDR_FILE（把 VM 的 orca.addr 複製進來，600）"
  local port=""
  if [ -z "${LOCAL_FORWARD_PORT:-}" ] && [ ! -s "$PORT_STATE_FILE" ]; then
    local inferred=""
    inferred="$(mb_port_from_orca_env "$ORCA_BIN" "$VM_NAME")"
    if [ -n "$inferred" ] && mb_port_in_use "$inferred"; then
      port="$inferred"
      mb_log "沿用既有 Orca 配對的 forward 埠 $port（之後會寫入狀態檔）"
    fi
  fi
  [ -n "$port" ] || port="$(mb_pick_port "$PORT_STATE_FILE" "$FORWARD_SERVICE")" || mb_die "挑不到可用的本機 forward 埠"
  FORWARD_PORT="$port"
  local unit_content
  unit_content="$(cat <<EOF
[Unit]
Description=muse bot deploy: forward VM Orca $VM_ORCA_PORT to 127.0.0.1:$port
After=network-online.target

[Service]
ExecStart=/bin/sh -c 'exec $TAILCAT_BIN forward --bind=127.0.0.1 "\$(cat $ORCA_ADDR_FILE)" $port:$VM_ORCA_PORT'
Restart=always
RestartSec=15

[Install]
WantedBy=default.target
EOF
)"
  local changed=0
  if [ -f "$SERVICE_UNIT_FILE" ]; then
    if [ "$(cat "$SERVICE_UNIT_FILE")" != "$unit_content" ]; then changed=1; fi
  else
    changed=1
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] 寫入 systemd 使用者服務 %s（埠 %s，內容與現有相同=%s）\n' "$SERVICE_UNIT_FILE" "$port" "$([ "$changed" = "0" ] && echo yes || echo no)"
    mb_run systemctl --user daemon-reload
    mb_run systemctl --user enable "$FORWARD_SERVICE"
    [ "$changed" = "1" ] && mb_run systemctl --user restart "$FORWARD_SERVICE"
    printf '[dry-run] 等待 http://127.0.0.1:%s/ 回 200 並寫入狀態檔 %s\n' "$port" "$PORT_STATE_FILE"
    return 0
  fi
  mkdir -p "$SYSTEMD_USER_DIR" "$CREDS_DIR"
  chmod 700 "$CREDS_DIR" 2>/dev/null || true
  if [ -f "$SERVICE_UNIT_FILE" ] && [ "$changed" = "1" ]; then
    cp -a "$SERVICE_UNIT_FILE" "$SERVICE_UNIT_FILE.bak-$(date +%Y%m%d%H%M%S)-muse-bot-deploy"
    mb_log "服務檔有變更，已備份為 $SERVICE_UNIT_FILE.bak-*-muse-bot-deploy"
  fi
  printf '%s\n' "$unit_content" > "$SERVICE_UNIT_FILE"
  chmod 644 "$SERVICE_UNIT_FILE"
  mb_run systemctl --user daemon-reload
  mb_run systemctl --user enable "$FORWARD_SERVICE" >/dev/null
  if [ "$changed" = "1" ] || ! systemctl --user is-active --quiet "$FORWARD_SERVICE" 2>/dev/null; then
    mb_run systemctl --user restart "$FORWARD_SERVICE"
  else
    mb_log "forward 服務已在跑且設定未變，不重啟"
  fi
  local i
  for i in $(seq 1 30); do
    if curl -fs -m 5 -o /dev/null "http://127.0.0.1:$port/" 2>/dev/null; then
      break
    fi
    [ "$i" = "30" ] && mb_die "forward 埠 $port 等了 60 秒仍沒有 HTTP 200：先跑 doctor 看服務與 VM 端狀態（VM 剛重建時 tailcat 服務可能要等自檢回來）"
    sleep 2
  done
  printf '%s\n' "$port" > "$PORT_STATE_FILE"
  chmod 600 "$PORT_STATE_FILE"
  mb_ok "forward 已就緒：127.0.0.1:$port -> VM Orca:$VM_ORCA_PORT"
}

# --- 2. Orca 遠端環境 ---------------------------------------------------------
ensure_orca_env() {
  local expected="ws://127.0.0.1:$FORWARD_PORT"
  local list_out existing=""
  list_out="$("$ORCA_BIN" environment list 2>/dev/null || true)"
  existing="$(printf '%s\n' "$list_out" | awk -v n="$VM_NAME" '$2 == n {print $3; exit}')"
  if [ "$existing" = "$expected" ]; then
    mb_ok "Orca 環境 '$VM_NAME' 已存在且 endpoint 正確，略過配對"
    return 0
  fi
  if [ -n "$existing" ]; then
    mb_die "Orca 環境 '$VM_NAME' 已存在但 endpoint 是 $existing，不是 $expected。為避免覆蓋既有配對已停下：請先 ./uninstall-host.sh 還原後重跑，或把 LOCAL_FORWARD_PORT 改成舊埠"
  fi
  [ -s "$PAIRING_FILE" ] || mb_die "沒有配對碼檔案 $PAIRING_FILE，無法新增 Orca 環境（用 --skip-pairing 可略過這步）"
  local tmp_f
  tmp_f="$(mktemp)"
  TMP_CREATED="$tmp_f"
  chmod 600 "$tmp_f"
  python3 "$SCRIPT_DIR/lib/rewrite_pairing.py" "$PAIRING_FILE" "$expected" "$tmp_f" \
    || mb_die "配對碼改寫失敗（檔案格式不是 orca://pair?... 或沒有 endpoint 欄位）"
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] orca environment add --name %q --pairing-code <改寫後配對碼>\n' "$VM_NAME"
    cleanup_tmp
    TMP_CREATED=""
    return 0
  fi
  "$ORCA_BIN" environment add --name "$VM_NAME" --pairing-code "$(cat "$tmp_f")" >/dev/null \
    || mb_die "orca environment add 失敗：配對碼可能已失效（VM 重建後舊配對碼不可用），請在 VM 產生新配對碼後重跑"
  cleanup_tmp
  TMP_CREATED=""
  "$ORCA_BIN" environment show --environment "$VM_NAME" >/dev/null 2>&1 \
    || mb_warn "配對已新增但 environment show 驗證未過，請跑 doctor 或 orca environment list 人工確認"
  mb_ok "Orca 環境 '$VM_NAME' 已新增（endpoint $expected）"
}

# --- 3. 低權限服務帳號 --------------------------------------------------------
ensure_service_user() {
  local home=""
  home="$(mb_user_home "$SERVICE_USER" || true)"
  [ -n "$home" ] || home="/home/$SERVICE_USER"
  if id "$SERVICE_USER" >/dev/null 2>&1; then
    mb_log "服務帳號 $SERVICE_USER 已存在，檢查權限…"
    local group
    for group in sudo wheel docker; do
      if grep -Fxq "$group" <<< "$(id -nG "$SERVICE_USER" 2>/dev/null | tr ' ' '\n')"; then
        mb_warn "帳號在高權限群組 $group，移除中"
        [ "$DRY_RUN" = "1" ] || mb_require_sudo
        mb_run "${SUDO_CMD[@]}" gpasswd -d "$SERVICE_USER" "$group"
      fi
    done
    local lock_state=""
    if [ "${#SUDO_CMD[@]}" -gt 0 ]; then
      lock_state="$("${SUDO_CMD[@]}" passwd -S "$SERVICE_USER" 2>/dev/null | awk '{print $2}' || true)"
    else
      lock_state="$(passwd -S "$SERVICE_USER" 2>/dev/null | awk '{print $2}' || true)"
    fi
    if [ -z "$lock_state" ]; then
      mb_warn "無法讀取密碼鎖定狀態（略過這項；doctor.sh 會再檢查）"
    fi
    if [ -n "$lock_state" ] && [ "$lock_state" != "L" ]; then
      mb_warn "帳號密碼未鎖定（狀態 $lock_state），鎖定中"
      [ "$DRY_RUN" = "1" ] || mb_require_sudo
      mb_run "${SUDO_CMD[@]}" passwd -l "$SERVICE_USER"
    fi
    if [ -d "$home" ]; then
      local mode=""
      if [ "${#SUDO_CMD[@]}" -gt 0 ] && [ "$DRY_RUN" = "0" ]; then
        mode="$("${SUDO_CMD[@]}" stat -c '%a' "$home" 2>/dev/null || true)"
      else
        mode="$(mb_file_mode "$home" || true)"
      fi
      if [ -n "$mode" ] && [ "$mode" != "700" ]; then
        mb_log "家目錄權限是 $mode，收緊為 700"
        [ "$DRY_RUN" = "1" ] || mb_require_sudo
        mb_run "${SUDO_CMD[@]}" chmod 700 "$home"
      fi
    fi
    mb_ok "服務帳號 $SERVICE_USER 權限檢查完成（無 sudo 群組、密碼詳見 doctor）"
    return 0
  fi
  mb_log "建立服務帳號 $SERVICE_USER（無 sudo、密碼鎖定）…"
  [ "$DRY_RUN" = "1" ] || mb_require_sudo
  mb_run "${SUDO_CMD[@]}" useradd -m -s /bin/bash "$SERVICE_USER"
  mb_run "${SUDO_CMD[@]}" passwd -l "$SERVICE_USER"
  mb_run "${SUDO_CMD[@]}" chmod 700 "$home"
  mb_ok "服務帳號 $SERVICE_USER 已建立"
}

# --- 3b. Tailscale OperatorUser 守衛 -------------------------------------------
ensure_operator_guard() {
  [ -n "${TAILSCALE_BIN:-}" ] || { mb_warn "找不到 tailscale，略過 OperatorUser 檢查"; return 0; }
  local prefs operator runssh
  prefs="$("$TAILSCALE_BIN" debug prefs 2>/dev/null || true)"
  [ -n "$prefs" ] || { mb_warn "tailscale debug prefs 無輸出，略過 OperatorUser 檢查"; return 0; }
  operator="$(printf '%s' "$prefs" | python3 -c 'import sys,json; print((json.load(sys.stdin).get("OperatorUser") or ""))' 2>/dev/null || true)"
  runssh="$(printf '%s' "$prefs" | python3 -c 'import sys,json; print("true" if json.load(sys.stdin).get("RunSSH") else "false")' 2>/dev/null || true)"
  if [ "$operator" = "$SERVICE_USER" ]; then
    [ -n "$OWNER_USER" ] && [ "$OWNER_USER" != "$SERVICE_USER" ] \
      || mb_die "OperatorUser 被改成服務帳號 $SERVICE_USER，但 OWNER_USER 未設定（應為你平常的帳號），拒絕猜測"
    mb_warn "OperatorUser 是服務帳號（低權限帳號不該有此權限），還原給 $OWNER_USER"
    [ "$DRY_RUN" = "1" ] || mb_require_sudo
    mb_run "${SUDO_CMD[@]}" "$TAILSCALE_BIN" set --operator="$OWNER_USER"
  else
    mb_ok "OperatorUser 檢查通過（${operator:+非服務帳號}）"
  fi
  if [ "$runssh" != "true" ]; then
    mb_warn "Tailscale SSH 未開啟；VM 端要 SSH 進本機需要它（tailscale set --ssh）"
    [ "$DRY_RUN" = "1" ] || mb_require_sudo
    mb_run "${SUDO_CMD[@]}" "$TAILSCALE_BIN" set --ssh
  fi
}

# --- 4. OpenMausBot bot 與 token ----------------------------------------------
file_state() {
  # 印出 present|absent|unknown（家目錄無讀權限且無 sudo 時為 unknown）
  # 免密 sudo 的唯讀 test 在 dry-run 也安全使用。
  local path="$1"
  if [ -e "$path" ]; then printf 'present\n'; return 0; fi
  if [ "${#SUDO_CMD[@]}" -ge 2 ] && [ "${SUDO_CMD[0]}" = "sudo" ] && [ "${SUDO_CMD[1]}" = "-n" ]; then
    if "${SUDO_CMD[@]}" test -e "$path" 2>/dev/null; then printf 'present\n'; else printf 'absent\n'; fi
    return 0
  fi
  if [ "${#SUDO_CMD[@]}" -gt 0 ] && [ "$DRY_RUN" = "0" ]; then
    if "${SUDO_CMD[@]}" test -e "$path" 2>/dev/null; then printf 'present\n'; else printf 'absent\n'; fi
    return 0
  fi
  # 無法確認時保守歸類：目錄可達但檔案不存在才算 absent。
  local dir
  dir="$(dirname "$path")"
  if [ -d "$dir" ] && [ -r "$dir" ]; then printf 'absent\n'; else printf 'unknown\n'; fi
}

ensure_maus() {
  [ -n "$MAUS_BIN" ] || mb_die "找不到 openmausbot；用 --skip-maus 略過 Maus 步驟，或安裝後重跑"
  [ -n "${MAUS_TEAM_FILE:-}" ] && [ -f "$MAUS_TEAM_FILE" ] \
    || mb_die "找不到團隊設定檔（MAUS_TEAM_FILE），請在 config.env 指定既有 team.yaml 路徑"
  [ -n "${MAUS_ROOMS:-}" ] || mb_die "MAUS_ROOMS 未設定：請在 config.env 填 bot 要加入的房間（逗號分隔）"
  local home token_path
  home="$(mb_user_home "$SERVICE_USER" || true)"
  [ -n "$home" ] || home="/home/$SERVICE_USER"
  token_path="$home/.config/openmausbot/token"

  mb_log "檢查 team.yaml 的 bot 與房間成員…"
  set +e
  python3 "$SCRIPT_DIR/lib/team_edit.py" --file "$MAUS_TEAM_FILE" --bot-name "$MAUS_BOT_NAME" \
    --rooms "$MAUS_ROOMS" --model "${MAUS_BOT_MODEL:-}" --soul-file "$SCRIPT_DIR/lib/bot_soul.txt" \
    --effort "$MAUS_BOT_EFFORT" --approval "$MAUS_BOT_APPROVAL" --computer "$MAUS_BOT_COMPUTER" \
    --check
  local check_rc=$?
  set -e
  if [ "$check_rc" = "1" ]; then
    mb_die "team.yaml 檢查失敗（見上）；確認 bot 名稱與房間都存在於設定檔"
  elif [ "$check_rc" = "3" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      printf '[dry-run] 備份 %s 後套用 team.yaml 變更並執行 team apply（先 --dry-run 看計畫）\n' "$MAUS_TEAM_FILE"
    else
      local bak
      bak="$MAUS_TEAM_FILE.bak-$(date +%Y%m%d%H%M%S)-muse-bot-deploy"
      cp -a "$MAUS_TEAM_FILE" "$bak"
      mb_log "已備份團隊設定：$bak"
      python3 "$SCRIPT_DIR/lib/team_edit.py" --file "$MAUS_TEAM_FILE" --bot-name "$MAUS_BOT_NAME" \
        --rooms "$MAUS_ROOMS" --model "${MAUS_BOT_MODEL:-}" --soul-file "$SCRIPT_DIR/lib/bot_soul.txt" \
        --effort "$MAUS_BOT_EFFORT" --approval "$MAUS_BOT_APPROVAL" --computer "$MAUS_BOT_COMPUTER" \
        || mb_die "team.yaml 編輯失敗；原檔備份在 $bak"
      "$MAUS_BIN" team apply "$MAUS_TEAM_FILE" --dry-run 2>/dev/null | sed 's/^/[maus-plan] /' || true
      "$MAUS_BIN" team apply "$MAUS_TEAM_FILE" >/dev/null 2>&1 \
        || mb_die "team apply 失敗；設定檔已備份在 $bak，可還原後重跑"
    fi
  else
    mb_ok "team.yaml 已含 bot '$MAUS_BOT_NAME' 與房間成員，略過套用"
  fi

  mb_log "檢查專屬 token（名稱 $MAUS_TOKEN_LABEL，已存在絕不重發）…"
  local listed="" state=""
  if "$MAUS_BIN" token list 2>/dev/null | awk -v want="$MAUS_TOKEN_LABEL" '$1 == want {found=1} END {exit !found}'; then
    listed=1
  fi
  state="$(file_state "$token_path")"
  if [ -n "$listed" ]; then
    if [ "$state" = "absent" ]; then
      mb_die "token 名稱已存在但檔案 $token_path 不見了。既有 token 無法取回，請人工決定：(1) 找回檔案放回原地，或 (2) 在 Maus 主控台撤銷舊 token 後，刪掉相關紀錄再重跑本腳本（或 ./uninstall-host.sh --with-maus 還原）"
    fi
    mb_ok "專屬 token 已存在（略過建立；檔案狀態：$state）"
    return 0
  fi
  if [ "$state" = "present" ]; then
    mb_die "token 檔案已存在但 token 名稱不在清單上：可能是舊部署殘留。請先確認後人工移除 $token_path，或執行 ./uninstall-host.sh --with-maus 還原再重跑"
  fi
  if [ "$state" = "unknown" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      printf '[dry-run] 無法確認 token 檔是否存在（無免密 sudo）；正式安裝時會以 sudo 確認，名稱已存在將略過建立\n'
      return 0
    fi
    mb_die "無法確認 $token_path 是否存在（家目錄無讀權限且無 sudo）。請用有 sudo 的帳號重跑"
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] openmausbot token create %q --out <暫存檔> --scope client --expires %q，再以 %s 帳號擁有、600 權限裝到 %s\n' \
      "$MAUS_TOKEN_LABEL" "$MAUS_TOKEN_EXPIRES" "$SERVICE_USER" "$token_path"
    return 0
  fi
  mb_require_sudo
  mkdir -p "$CREDS_DIR"
  local tmp_tok
  tmp_tok="$(mktemp "$CREDS_DIR/.token.XXXXXX")"
  TMP_CREATED="$tmp_tok"
  chmod 600 "$tmp_tok"
  "$MAUS_BIN" token create "$MAUS_TOKEN_LABEL" --out "$tmp_tok" --scope client --expires "$MAUS_TOKEN_EXPIRES" >/dev/null 2>&1 \
    || mb_die "openmausbot token create 失敗（token 不會在畫面上印出；請確認 Maus 服務在跑再重跑）"
  "${SUDO_CMD[@]}" install -d -o "$SERVICE_USER" -m 700 "$(dirname "$token_path")"
  "${SUDO_CMD[@]}" install -o "$SERVICE_USER" -m 600 "$tmp_tok" "$token_path"
  cleanup_tmp
  TMP_CREATED=""
  mb_ok "專屬 token 已建立並存到 $token_path（600、屬於 $SERVICE_USER）"
  if "${SUDO_CMD[@]}" -u "$SERVICE_USER" env HOME="$home" "$MAUS_BIN" whoami --token-file "$token_path" --url "$MAUS_URL" >/dev/null 2>&1; then
    mb_ok "whoami 驗證通過（服務帳號身分可讀取 token）"
  else
    mb_warn "whoami 驗證未過（不影響 token 已建立；請跑 doctor 看細節）"
  fi
}

main() {
  mb_detect_sudo || true
  mb_log "host 端安裝開始（config：${CONFIG_FILE}，dry-run：$DRY_RUN）"
  fetch_pairing_if_missing
  ensure_forward_service
  if [ "$SKIP_PAIRING" = "1" ]; then
    mb_warn "--skip-pairing：略過 Orca 環境新增"
  else
    ensure_orca_env
  fi
  if [ "$SKIP_USER" = "1" ]; then
    mb_warn "--skip-user：略過服務帳號步驟"
  else
    ensure_service_user
  fi
  ensure_operator_guard
  if [ "$SKIP_MAUS" = "1" ]; then
    mb_warn "--skip-maus：略過 Maus bot 與 token"
  else
    ensure_maus
  fi
  mb_ok "host 端安裝完成。下一步在 VM 端跑 install-vm.sh（見 README），並以 ./doctor.sh 驗證"
}

main "$@"


