#!/usr/bin/env bash
# muse-bot-deploy 共用函式。由各安裝腳本 source 使用，不直接執行。
# 設計原則：所有機器專屬值一律由 config.env 或環境變數傳入，本檔不含任何
# 主機名、位址、帳號以外的機器值；會改系統的指令一律走 mb_run，
# --dry-run 時只印出不執行。

# mb_load_config <config-file>
# 載入設定檔；已存在的環境變數優先於設定檔（先存檔、載入後還原）。
mb_config_keys() {
  printf '%s\n' \
    VM_NAME VM_ORCA_PORT LOCAL_FORWARD_PORT LOCAL_FORWARD_PORT_BASE \
    TAILCAT_BIN ORCA_BIN MAUS_BIN CREDS_DIR SERVICE_USER SERVICE_USER_HOME \
    OWNER_USER MAUS_TEAM_FILE MAUS_BOT_NAME MAUS_TOKEN_LABEL \
    MAUS_TOKEN_EXPIRES MAUS_ROOMS MAUS_BOT_MODEL MAUS_BOT_EFFORT MAUS_PORT MAUS_URL \
    MAUS_BOT_APPROVAL MAUS_BOT_COMPUTER VM_USER VM_HOME VM_TAILCAT_REGION \
    VM_EGRESS_PROXY VM_PAIRING_ADDRESS TAILCAT_VERSION \
    TAILCAT_TARBALL_SHA256 TAILCAT_API_ASSET_TARBALL \
    TAILCAT_API_ASSET_CHECKSUMS SSH_USER SYSTEMD_USER_DIR VM_SSH_BIN \
    FORWARD_SERVICE FORWARD_TAILNET_PORT FORWARD_TAILNET_SERVICE \
    TAILSCALE_BIN VM_ORCA_SERVICE VM_TAILCAT_SSH_MODE \
    VM_HOOK_POLL_SECS ENABLE_ORCA
}

mb_load_config() {
  local cfg="${1:-}" key saved
  [ -n "$cfg" ] && [ -f "$cfg" ] || return 0
  # 先記下呼叫端環境裡已設定的值，載入後還原，讓環境變數優先。
  local -a restore=()
  while IFS= read -r key; do
    if [ -n "${!key+x}" ]; then
      printf -v saved '%s=%q' "$key" "${!key}"
      restore+=("$saved")
    fi
  done < <(mb_config_keys)
  # 設定檔視為本機受信任檔案（cp config.example.env config.env 後填寫）。
  # shellcheck disable=SC1090
  . "$cfg"
  local item
  for item in "${restore[@]}"; do
    eval "$item"
  done
}

# mb_apply_defaults
# 只補「結構性」預設值（產品慣例名稱）；機器位址與憑證不給預設。
mb_apply_defaults() {
  : "${VM_NAME:=muse-server}"
  : "${VM_ORCA_PORT:=6768}"
  : "${LOCAL_FORWARD_PORT_BASE:=18080}"
  : "${SERVICE_USER:=musebot}"
  : "${SSH_USER:=root}"
  : "${CREDS_DIR:=$HOME/.config/orca/muse-server}"
  : "${MAUS_BOT_NAME:=muse}"
  : "${MAUS_TOKEN_LABEL:=${MAUS_BOT_NAME}-${SERVICE_USER}}"
  : "${MAUS_TOKEN_EXPIRES:=90d}"
  : "${MAUS_PORT:=8799}"
  : "${MAUS_URL:=http://127.0.0.1:$MAUS_PORT}"
  : "${MAUS_BOT_EFFORT:=low}"
  : "${MAUS_BOT_APPROVAL:=ask}"
  : "${MAUS_BOT_COMPUTER:=off}"
  : "${OWNER_USER:=$USER}"
  : "${SYSTEMD_USER_DIR:=$HOME/.config/systemd/user}"
  : "${VM_USER:=}"
  if [ -z "${VM_HOME:-}" ] && [ -n "$VM_USER" ]; then
    VM_HOME="/home/$VM_USER"
  fi
  : "${VM_HOME:=}"
  : "${FORWARD_SERVICE:=muse-server-forward}"
  : "${FORWARD_TAILNET_PORT:=}"
  : "${FORWARD_TAILNET_SERVICE:=}"
  : "${VM_ORCA_SERVICE:=orca.service}"
  : "${VM_TAILCAT_SSH_MODE:=no-auth-ssh}"
  : "${VM_HOOK_POLL_SECS:=900}"
  # Orca 配對預設關閉（部署包預設只做 tailcat）；true/1/yes 才開啟。
  case "${ENABLE_ORCA:-false}" in
    true|TRUE|1|yes|YES) ENABLE_ORCA="true" ;;
    *) ENABLE_ORCA="false" ;;
  esac
  : "${TAILCAT_VERSION:=0.8.0}"
  : "${TAILCAT_TARBALL_SHA256:=46a243659c28249f42702ecad4af136a388d5c8f7a77a7eaaa77f98495d5ba61}"
  export VM_NAME VM_ORCA_PORT LOCAL_FORWARD_PORT LOCAL_FORWARD_PORT_BASE
  export TAILCAT_BIN ORCA_BIN MAUS_BIN CREDS_DIR SERVICE_USER
  export SERVICE_USER_HOME OWNER_USER MAUS_TEAM_FILE MAUS_BOT_NAME
  export MAUS_TOKEN_LABEL MAUS_TOKEN_EXPIRES MAUS_ROOMS MAUS_BOT_MODEL MAUS_PORT MAUS_URL
  export MAUS_BOT_EFFORT MAUS_BOT_APPROVAL MAUS_BOT_COMPUTER VM_USER VM_HOME
  export VM_TAILCAT_REGION VM_EGRESS_PROXY VM_PAIRING_ADDRESS
  export TAILCAT_VERSION TAILCAT_TARBALL_SHA256 TAILCAT_API_ASSET_TARBALL
  export TAILCAT_API_ASSET_CHECKSUMS SSH_USER SYSTEMD_USER_DIR VM_SSH_BIN
  export FORWARD_SERVICE FORWARD_TAILNET_PORT FORWARD_TAILNET_SERVICE
  export TAILSCALE_BIN VM_ORCA_SERVICE VM_TAILCAT_SSH_MODE VM_HOOK_POLL_SECS ENABLE_ORCA
}

mb_log()  { printf '[muse-bot-deploy] %s\n' "$*"; }
mb_ok()   { printf '[muse-bot-deploy] OK: %s\n' "$*"; }
mb_warn() { printf '[muse-bot-deploy] WARN: %s\n' "$*" >&2; }
mb_err()  { printf '[muse-bot-deploy] ERROR: %s\n' "$*" >&2; }
mb_die()  { mb_err "$*"; exit 1; }

# mb_run <cmd...>：--dry-run 時只印出。DRY_RUN 由呼叫腳本設定（預設 0）。
DRY_RUN="${DRY_RUN:-0}"
mb_run() {
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] %q' "$1"
    shift
    local a
    for a in "$@"; do printf ' %q' "$a"; done
    printf '\n'
    return 0
  fi
  "$@"
}

# mb_sudo_prefix：印出 sudo 前綴（無密sudo 可用時用 sudo -n；本身是 root 時空白）。
# 結果放在全域陣列 SUDO_CMD（呼叫完 mb_detect_sudo 後再用 "${SUDO_CMD[@]}"）。
SUDO_CMD=()
mb_detect_sudo() {
  SUDO_CMD=()
  [ "$(id -u)" = "0" ] && return 0
  if sudo -n true 2>/dev/null; then
    SUDO_CMD=(sudo -n)
  elif command -v sudo >/dev/null 2>&1; then
    SUDO_CMD=(sudo)
  else
    SUDO_CMD=()
  fi
  [ "${#SUDO_CMD[@]}" -gt 0 ]
}

mb_require_sudo() {
  mb_detect_sudo || mb_die "需要 sudo 才能執行這一步（請用有 sudo 權限的帳號重跑，或先完成 sudo -v）"
}

# mb_resolve_bin <VARNAME> <cmd-name> [extra-path...]
# 把找到的路徑寫回 VARNAME；找不到印警告並回傳 1。
mb_resolve_bin() {
  local var="$1" name="$2"; shift 2
  local cur="${!var:-}" p
  if [ -n "$cur" ]; then
    case "$cur" in
      */*) [ -x "$cur" ] && return 0 ;;
      *) command -v "$cur" >/dev/null 2>&1 && return 0 ;;
    esac
    mb_warn "$var=$cur 設定了但找不到可執行檔，改用自動搜尋"
  fi
  if command -v "$name" >/dev/null 2>&1; then
    p="$(command -v "$name")"
    printf -v "$var" '%s' "$p"
    return 0
  fi
  local extra
  for extra in "$@"; do
    if [ -x "$extra" ]; then
      printf -v "$var" '%s' "$extra"
      return 0
    fi
  done
  printf -v "$var" '%s' ""
  mb_warn "找不到 $name（PATH 與慣用路徑都沒有）；相關步驟會略過或失敗，見 README 安裝方式"
  return 1
}

# mb_port_in_use <port>
mb_port_in_use() {
  local port="$1"
  (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null
}

# mb_port_from_orca_env <orca-bin> <env-name>
# 從 `orca environment list` 取該環境的 endpoint；是 ws://127.0.0.1:<port> 才印出埠。
mb_port_from_orca_env() {
  local orca_bin="$1" env_name="$2" list_out endpoint=""
  [ -n "$orca_bin" ] && [ -x "$orca_bin" ] || return 0
  list_out="$("$orca_bin" environment list 2>/dev/null || true)"
  endpoint="$(printf '%s\n' "$list_out" | awk -v n="$env_name" '$2 == n {print $3; exit}')"
  case "$endpoint" in
    ws://127.0.0.1:*)
      local p="${endpoint##*:}"
      case "$p" in
        *[!0-9]*|"") : ;;
        *) printf '%s\n' "$p" ;;
      esac
      ;;
  esac
}

# mb_pick_port <state-file> [forward-service-name]
# 決定本機 forward 埠並印到 stdout，成功回傳 0。
# 順序：config 指定埠 > 狀態檔舊值（被本服務占用也沿用；被別人占用才跳過）
#       > 從 BASE 往上找第一個空閒埠。
mb_pick_port() {
  local state_file="${1:-}" fwd_service="${2:-}"
  local base="${LOCAL_FORWARD_PORT_BASE:-18080}"
  if [ -n "${LOCAL_FORWARD_PORT:-}" ]; then
    case "$LOCAL_FORWARD_PORT" in
      *[!0-9]*) mb_err "LOCAL_FORWARD_PORT 不是數字：$LOCAL_FORWARD_PORT"; return 1 ;;
    esac
    if mb_port_in_use "$LOCAL_FORWARD_PORT"; then
      local recorded=""
      [ -n "$state_file" ] && [ -f "$state_file" ] && recorded="$(cat "$state_file")"
      if [ "$recorded" = "$LOCAL_FORWARD_PORT" ]; then
        printf '%s\n' "$LOCAL_FORWARD_PORT"
        return 0
      fi
      if [ -n "$fwd_service" ] && systemctl --user is-active --quiet "$fwd_service" 2>/dev/null; then
        printf '%s\n' "$LOCAL_FORWARD_PORT"
        return 0
      fi
      mb_err "指定埠 $LOCAL_FORWARD_PORT 已被占用且不是本部署紀錄；請改 LOCAL_FORWARD_PORT 或清掉狀態檔"
      return 1
    fi
    printf '%s\n' "$LOCAL_FORWARD_PORT"
    return 0
  fi
  if [ -n "$state_file" ] && [ -f "$state_file" ]; then
    local old
    old="$(cat "$state_file" 2>/dev/null)"
    case "$old" in
      *[!0-9]*|"") : ;;
      *)
        if ! mb_port_in_use "$old"; then
          printf '%s\n' "$old"
          return 0
        fi
        if [ -n "$fwd_service" ] && systemctl --user is-active --quiet "$fwd_service" 2>/dev/null; then
          printf '%s\n' "$old"
          return 0
        fi
        mb_warn "狀態檔紀錄的埠 $old 被占用且不是本 forward 服務，改重新挑埠"
        ;;
    esac
  fi
  local p
  p="$base"
  while [ "$p" -lt $((base + 200)) ]; do
    if ! mb_port_in_use "$p"; then
      printf '%s\n' "$p"
      return 0
    fi
    p=$((p + 1))
  done
  mb_err "從 $base 起 200 個埠都滿了，無法自動挑埠"
  return 1
}

# mb_user_home <user>：印出家目錄；優先 config 的 SERVICE_USER_HOME。
mb_user_home() {
  local user="$1"
  if [ "$user" = "${SERVICE_USER:-}" ] && [ -n "${SERVICE_USER_HOME:-}" ]; then
    printf '%s\n' "$SERVICE_USER_HOME"
    return 0
  fi
  getent passwd "$user" 2>/dev/null | cut -d: -f6
}

# mb_file_mode <file>：印出八進位權限，如 600。
mb_file_mode() {
  stat -c '%a' "$1" 2>/dev/null
}

# mb_require_cmd <cmd> <安裝提示>
mb_require_cmd() {
  command -v "$1" >/dev/null 2>&1 || mb_die "找不到 $1：$2"
}
