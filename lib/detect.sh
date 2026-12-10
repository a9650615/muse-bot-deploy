#!/usr/bin/env bash
# muse-bot-deploy — 端別判斷與設定探測（由 setup.sh 與 install-vm.sh source 使用，不直接執行）
#
# 判斷分兩組訊號，兩組都沒有 = unknown、兩組都有 = ambiguous，呼叫端會停下不猜：
#   VM 訊號：hatch runtime 目錄、runtime-cell 標記檔、家目錄下的 runtime hooks 定義目錄、
#            系統級 orca / tailcat-orca 服務（systemctl cat 可辨識或 unit 檔存在）
#   host 訊號：使用者級 forward 服務檔、OpenMausBot 團隊設定檔、OpenMausBot 指令、
#              已登入的 Tailscale（tailscale ip -4 有輸出）
# 可用 MB_DETECT_* 環境變數覆寫探測根目錄與指令（fixture 測試用），預設值都是系統慣例路徑，
# 沒有任何一台機器的專屬名、位址或家目錄寫死在這裡。
# 探測只讀不寫；憑證內容（位址檔、配對碼、token、含認證的 proxy 值）一律不印出，
# proxy 只回報「探測得到」與否，值只留給安裝腳本寫進權限受控的檔案。

MB_PROBED_VM_HOME=""
MB_PROBED_VM_USER=""
MB_PROBED_VM_ORCA_PORT=""
MB_PROBED_VM_EGRESS_PROXY=""
MB_PROBED_VM_TAILCAT_REGION=""
MB_PROBED_VM_TAILCAT_SSH_MODE=""
MB_PROBED_TAILCAT_BIN=""
MB_PROBED_ORCA_BIN=""
MB_PROBED_MAUS_BIN=""
MB_PROBED_TAILSCALE_BIN=""
MB_PROBED_MAUS_TEAM_FILE=""
MB_PROBED_CREDS_DIR=""
MB_PROBED_LOCAL_FORWARD_PORT=""
MB_PROBED_FORWARD_SERVICE=""
# 探測來源標記由呼叫端（setup.sh）以 ${!name} 間接讀取，故 export。
export MB_PROBED_VM_HOME MB_PROBED_VM_USER MB_PROBED_VM_ORCA_PORT
export MB_PROBED_VM_EGRESS_PROXY MB_PROBED_VM_TAILCAT_REGION MB_PROBED_VM_TAILCAT_SSH_MODE
export MB_PROBED_TAILCAT_BIN MB_PROBED_ORCA_BIN MB_PROBED_MAUS_BIN MB_PROBED_TAILSCALE_BIN
export MB_PROBED_MAUS_TEAM_FILE MB_PROBED_CREDS_DIR MB_PROBED_LOCAL_FORWARD_PORT MB_PROBED_FORWARD_SERVICE

# mb_detect_have_bin <cmd-or-path>
mb_detect_have_bin() {
  local c="${1:-}"
  [ -n "$c" ] || return 1
  case "$c" in
    */*) [ -x "$c" ] ;;
    *) command -v "$c" >/dev/null 2>&1 ;;
  esac
}

mb_detect_home_has_marker() {
  local d="${1:-}"
  [ -n "$d" ] && { [ -d "$d/hooks" ] || [ -d "$d/tailcat" ] || [ -d "$d/orca" ]; }
}

# 印出「可能是 VM 家目錄」的候選家目錄：$HOME（有標記時）與家目錄根目錄下有標記的子目錄。
mb_detect_vm_home_candidates() {
  local root="${MB_DETECT_HOME_ROOT:-/home}" d
  if mb_detect_home_has_marker "${HOME:-}"; then
    printf '%s\n' "$HOME"
  fi
  for d in "$root"/*; do
    [ -d "$d" ] || continue
    [ "$d" = "${HOME:-}" ] && continue
    mb_detect_home_has_marker "$d" || continue
    printf '%s\n' "$d"
  done
  return 0
}

mb_detect_vm_signals() {
  local sysdir="${MB_DETECT_SYSTEMD_SYSTEM_DIR:-/etc/systemd/system}"
  local ctl="${MB_DETECT_SYSTEMCTL_BIN:-systemctl}"
  local c
  if [ -d "${MB_DETECT_OPT_HATCH_DIR:-/opt/hatch}" ]; then
    printf '%s\n' "hatch-runtime-dir"
  fi
  if [ -f "${MB_DETECT_RUNTIME_CELL_FILE:-/opt/hatch-image/bin/runtime-cell.kdl}" ]; then
    printf '%s\n' "hatch-runtime-cell"
  fi
  while IFS= read -r c; do
    if [ -d "$c/hooks/definitions" ]; then
      printf '%s\n' "runtime-hooks-dir"
      break
    fi
  done < <(mb_detect_vm_home_candidates)
  if [ -f "$sysdir/orca.service" ] || "$ctl" cat orca.service >/dev/null 2>&1; then
    printf '%s\n' "orca-system-service"
  fi
  if [ -f "$sysdir/tailcat-orca.service" ] || "$ctl" cat tailcat-orca.service >/dev/null 2>&1; then
    printf '%s\n' "tailcat-orca-system-service"
  fi
  return 0
}

mb_detect_host_signals() {
  local udir="${SYSTEMD_USER_DIR:-${HOME:-}/.config/systemd/user}"
  local f tsbin tsip=""
  if [ -f "$udir/${FORWARD_SERVICE:-muse-server-forward}.service" ]; then
    printf '%s\n' "forward-user-service"
  fi
  for f in "${HOME:-}"/.config/openmausbot*/team.yaml; do
    if [ -f "$f" ]; then
      printf '%s\n' "openmausbot-team-file"
      break
    fi
  done
  if mb_detect_have_bin "${MAUS_BIN:-}" || mb_detect_have_bin openmausbot; then
    printf '%s\n' "openmausbot-bin"
  else
    for f in "${HOME:-}"/.local/share/openmausbot*/node_modules/.bin/openmausbot; do
      if [ -x "$f" ]; then
        printf '%s\n' "openmausbot-bin"
        break
      fi
    done
  fi
  tsbin="${MB_DETECT_TAILSCALE_BIN:-${TAILSCALE_BIN:-tailscale}}"
  if mb_detect_have_bin "$tsbin"; then
    tsip="$("$tsbin" ip -4 2>/dev/null | head -n 1 || true)"
    if [ -n "$tsip" ]; then
      printf '%s\n' "tailscale-logged-in"
    fi
  fi
  return 0
}

# mb_detect_side：印出 vm | host | unknown | ambiguous
mb_detect_side() {
  local vm host
  vm="$(mb_detect_vm_signals)"
  host="$(mb_detect_host_signals)"
  if [ -n "$vm" ] && [ -n "$host" ]; then
    printf '%s\n' "ambiguous"
  elif [ -n "$vm" ]; then
    printf '%s\n' "vm"
  elif [ -n "$host" ]; then
    printf '%s\n' "host"
  else
    printf '%s\n' "unknown"
  fi
}

# mb_detect_sudo_ok：已是 root 或 sudo -n 可用（不跳互動式密碼提示）。
mb_detect_sudo_ok() {
  [ "$(id -u)" = "0" ] && return 0
  local sb="${MB_DETECT_SUDO_BIN:-sudo}"
  mb_detect_have_bin "$sb" || return 1
  "$sb" -n true >/dev/null 2>&1
}

mb_detect_sudo_present() {
  mb_detect_have_bin "${MB_DETECT_SUDO_BIN:-sudo}"
}

# --- VM 端探測：只填目前還是空的值，並在 MB_PROBED_<KEY> 標記來源 -----------------
# 探測順序：config／環境變數已設定的值不動；VM_HOME 從家目錄標記候選推出
# （$HOME 優先，其次唯一的候選；多個候選又不在 $HOME 時留空，由呼叫端報缺值）。
mb_probe_vm_values() {
  local root="${MB_DETECT_HOME_ROOT:-/home}"
  if [ -z "${VM_HOME:-}" ]; then
    local count=0 first="" home_hit="" c picked=""
    while IFS= read -r c; do
      count=$((count + 1))
      [ -z "$first" ] && first="$c"
      [ "$c" = "${HOME:-}" ] && home_hit="$c"
    done < <(mb_detect_vm_home_candidates)
    if [ -n "$home_hit" ]; then
      picked="$home_hit"
    elif [ "$count" = "1" ]; then
      picked="$first"
    fi
    if [ -n "$picked" ]; then
      VM_HOME="$picked"
      MB_PROBED_VM_HOME="1"
    fi
  fi
  if [ -z "${VM_USER:-}" ] && [ -n "${VM_HOME:-}" ]; then
    case "$VM_HOME" in
      "$root"/*)
        local u="${VM_HOME#"$root"/}"
        u="${u%%/*}"
        if [ -n "$u" ] && id "$u" >/dev/null 2>&1; then
          VM_USER="$u"
          MB_PROBED_VM_USER="1"
        fi
        ;;
    esac
  fi
  if [ -z "${VM_ORCA_PORT:-}" ] && [ -n "${VM_HOME:-}" ] && [ -f "$VM_HOME/orca/run.sh" ]; then
    local p=""
    p="$(grep -oE -- '--port[= ]*[0-9]+' "$VM_HOME/orca/run.sh" 2>/dev/null | head -n 1 | grep -oE '[0-9]+$' || true)"
    if [ -n "$p" ]; then
      VM_ORCA_PORT="$p"
      MB_PROBED_VM_ORCA_PORT="1"
    fi
  fi
  if [ -n "${VM_HOME:-}" ] && [ -f "$VM_HOME/tailcat/vm-deploy.env" ]; then
    local sidecar="$VM_HOME/tailcat/vm-deploy.env" v=""
    if [ -z "${VM_TAILCAT_REGION:-}" ]; then
      v="$(grep -E '^VM_TAILCAT_REGION=' "$sidecar" 2>/dev/null | head -n 1 | cut -d '=' -f 2- || true)"
      if [ -n "$v" ]; then
        VM_TAILCAT_REGION="$v"
        MB_PROBED_VM_TAILCAT_REGION="1"
      fi
    fi
    if [ -z "${VM_EGRESS_PROXY:-}" ]; then
      v="$(grep -E '^VM_EGRESS_PROXY=' "$sidecar" 2>/dev/null | head -n 1 | cut -d '=' -f 2- || true)"
      if [ -n "$v" ]; then
        VM_EGRESS_PROXY="$v"
        MB_PROBED_VM_EGRESS_PROXY="1"
      fi
    fi
    if [ -z "${VM_TAILCAT_SSH_MODE:-}" ]; then
      v="$(grep -E '^VM_TAILCAT_SSH_MODE=' "$sidecar" 2>/dev/null | head -n 1 | cut -d '=' -f 2- || true)"
      case "$v" in
        no-auth-ssh|ssh)
          VM_TAILCAT_SSH_MODE="$v"
          MB_PROBED_VM_TAILCAT_SSH_MODE="1"
          ;;
      esac
    fi
  fi
  if [ -z "${VM_EGRESS_PROXY:-}" ] && [ -n "${VM_HOME:-}" ]; then
    local unit v2=""
    for unit in "$VM_HOME"/tailcat/*.service; do
      [ -f "$unit" ] || continue
      v2="$(grep -oE 'Environment=([A-Za-z_]*PROXY|http_proxy|https_proxy)=[^[:space:]"'"'"']+' "$unit" 2>/dev/null | head -n 1 | sed -E 's/^Environment=[^=]*=//' || true)"
      if [ -n "$v2" ]; then
        VM_EGRESS_PROXY="$v2"
        MB_PROBED_VM_EGRESS_PROXY="1"
        break
      fi
    done
  fi
  [ -n "${VM_HOME:-}" ] && export VM_HOME
  [ -n "${VM_USER:-}" ] && export VM_USER
  [ -n "${VM_ORCA_PORT:-}" ] && export VM_ORCA_PORT
  [ -n "${VM_EGRESS_PROXY:-}" ] && export VM_EGRESS_PROXY
  [ -n "${VM_TAILCAT_REGION:-}" ] && export VM_TAILCAT_REGION
  return 0
}

# --- host 端探測：只填目前還是空的值 ---------------------------------------------
# 探測得到：指令位置（PATH、Homebrew 前綴、工具慣用安裝位置）、團隊設定檔、
# 憑證目錄、既有 forward 埠紀錄、既有 forward 服務名。
# 探測不到也絕不猜：MAUS_ROOMS 等需要使用者決定的值（留空，由呼叫端報缺值）。
mb_probe_host_values() {
  local udir="${SYSTEMD_USER_DIR:-${HOME:-}/.config/systemd/user}"
  if [ -z "${TAILCAT_BIN:-}" ]; then
    local -a tc_cands=()
    if [ -n "${HOMEBREW_PREFIX:-}" ]; then
      tc_cands+=("$HOMEBREW_PREFIX/bin/tailcat")
    elif command -v brew >/dev/null 2>&1; then
      local bp=""
      bp="$(brew --prefix 2>/dev/null || true)"
      [ -n "$bp" ] && tc_cands+=("$bp/bin/tailcat")
    fi
    mb_resolve_bin TAILCAT_BIN tailcat "${tc_cands[@]}" || true
    [ -n "${TAILCAT_BIN:-}" ] && MB_PROBED_TAILCAT_BIN="1"
  fi
  if [ -z "${ORCA_BIN:-}" ]; then
    mb_resolve_bin ORCA_BIN orca "${HOME:-}/.config/orca/cli/bin/orca" || true
    [ -n "${ORCA_BIN:-}" ] && MB_PROBED_ORCA_BIN="1"
  fi
  if [ -z "${MAUS_BIN:-}" ]; then
    local -a maus_cands=() f
    for f in "${HOME:-}"/.local/share/openmausbot*/node_modules/.bin/openmausbot; do
      [ -x "$f" ] && maus_cands+=("$f")
    done
    mb_resolve_bin MAUS_BIN openmausbot "${maus_cands[@]}" || true
    [ -n "${MAUS_BIN:-}" ] && MB_PROBED_MAUS_BIN="1"
  fi
  if [ -z "${TAILSCALE_BIN:-}" ]; then
    mb_resolve_bin TAILSCALE_BIN tailscale "${MB_DETECT_TAILSCALE_BIN:-}" || true
    [ -n "${TAILSCALE_BIN:-}" ] && MB_PROBED_TAILSCALE_BIN="1"
  fi
  if [ -z "${MAUS_TEAM_FILE:-}" ]; then
    local tf
    for tf in "${HOME:-}"/.config/openmausbot*/team.yaml; do
      if [ -f "$tf" ]; then
        MAUS_TEAM_FILE="$tf"
        MB_PROBED_MAUS_TEAM_FILE="1"
        break
      fi
    done
  fi
  local creds_default="${HOME:-}/.config/orca/muse-server"
  if [ -z "${CREDS_DIR:-}" ] && [ -s "$creds_default/orca.addr" ]; then
    CREDS_DIR="$creds_default"
    MB_PROBED_CREDS_DIR="1"
  fi
  if [ -z "${LOCAL_FORWARD_PORT:-}" ]; then
    local creds_now="${CREDS_DIR:-$creds_default}" port=""
    if [ -s "$creds_now/forward-port" ]; then
      port="$(cat "$creds_now/forward-port" 2>/dev/null || true)"
    fi
    case "$port" in
      ''|*[!0-9]*) port="" ;;
    esac
    if [ -z "$port" ] && [ -n "${ORCA_BIN:-}" ]; then
      port="$(mb_port_from_orca_env "$ORCA_BIN" "${VM_NAME:-muse-server}" || true)"
    fi
    if [ -n "$port" ]; then
      LOCAL_FORWARD_PORT="$port"
      MB_PROBED_LOCAL_FORWARD_PORT="1"
    fi
  fi
  if [ -z "${FORWARD_SERVICE:-}" ]; then
    if [ -f "$udir/muse-server-forward.service" ]; then
      FORWARD_SERVICE="muse-server-forward"
      MB_PROBED_FORWARD_SERVICE="1"
    else
      local count=0 only="" uf
      for uf in "$udir"/*-forward.service; do
        [ -f "$uf" ] || continue
        count=$((count + 1))
        only="${uf##*/}"
        only="${only%.service}"
      done
      if [ "$count" = "1" ]; then
        FORWARD_SERVICE="$only"
        MB_PROBED_FORWARD_SERVICE="1"
      fi
    fi
  fi
  [ -n "${TAILCAT_BIN:-}" ] && export TAILCAT_BIN
  [ -n "${ORCA_BIN:-}" ] && export ORCA_BIN
  [ -n "${MAUS_BIN:-}" ] && export MAUS_BIN
  [ -n "${TAILSCALE_BIN:-}" ] && export TAILSCALE_BIN
  [ -n "${MAUS_TEAM_FILE:-}" ] && export MAUS_TEAM_FILE
  [ -n "${LOCAL_FORWARD_PORT:-}" ] && export LOCAL_FORWARD_PORT
  [ -n "${FORWARD_SERVICE:-}" ] && export FORWARD_SERVICE
  return 0
}
