#!/usr/bin/env bash
# muse-bot-deploy — doctor（唯讀健康檢查，兩端共用）
#
# 只讀不寫：所有探測都是唯讀指令（is-active、stat、list、whoami）。
# 憑證永遠不印出：pairing-code 只看形狀、*.addr 只看存在與權限、token 只看名稱在清單與檔案權限。
# --side auto 與 setup.sh 用同一套判斷（lib/detect.sh）：判斷不出端別時 exit 2 停下不猜，
# 行為與 setup.sh 一致。其餘 exit code：有 FAIL 項回 1，否則 0（WARN/SKIP 不影響）。
#
# 用法：./doctor.sh [--config FILE] [--side auto|host|vm|all] [--quick]
#   --quick  跳過 tailcat ping（DERP 探測較慢）
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/detect.sh
. "$SCRIPT_DIR/lib/detect.sh"

CONFIG_FILE="${MUSE_BOT_DEPLOY_CONFIG:-$SCRIPT_DIR/config.env}"
SIDE="auto"
QUICK=0
PASS_N=0; WARN_N=0; FAIL_N=0; SKIP_N=0

usage() {
  cat <<'EOF'
Usage: doctor.sh [options]
  --config FILE     設定檔（預設 ./config.env）
  --side SIDE       auto|host|vm|all（auto：與 setup.sh 同一套判斷（lib/detect.sh）；
                    判斷不出端別時 exit 2 停下，不檢查任一端）
  --quick           跳過耗時的連線探測
  -h, --help        這段說明
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --side) SIDE="$2"; shift 2 ;;
    --quick) QUICK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) mb_die "未知參數：$1（--help 看用法）" ;;
  esac
done

mb_load_config "$CONFIG_FILE"
# VM_HOME 未設定時先探測（與 setup.sh／install-vm.sh 同一套探測邏輯），
# 探測不到維持未設定，由 doctor_vm 照原行為報 FAIL。
if [ -z "${VM_HOME:-}" ]; then
  mb_probe_vm_values || true
fi
mb_apply_defaults

# doctor 只用免密 sudo 做唯讀探測，不跳互動式密碼提示。
SUDO_CMD=()
if [ "$(id -u)" != "0" ] && sudo -n true 2>/dev/null; then
  SUDO_CMD=(sudo -n)
fi

result() {
  local level="$1" msg="$2"
  case "$level" in
    PASS) PASS_N=$((PASS_N + 1)); printf '  [PASS] %s\n' "$msg" ;;
    WARN) WARN_N=$((WARN_N + 1)); printf '  [WARN] %s\n' "$msg" ;;
    FAIL) FAIL_N=$((FAIL_N + 1)); printf '  [FAIL] %s\n' "$msg" ;;
    SKIP) SKIP_N=$((SKIP_N + 1)); printf '  [SKIP] %s\n' "$msg" ;;
  esac
}

# expect <fail-level> <ok-msg> <bad-msg> -- <cmd...>
expect() {
  local level="$1" ok_msg="$2" bad_msg="$3"
  shift 3
  [ "${1:-}" = "--" ] && shift
  if "$@" >/dev/null 2>&1; then
    result PASS "$ok_msg"
  else
    result "$level" "$bad_msg"
  fi
}

sudo_stat_mode() {
  if [ "${#SUDO_CMD[@]}" -gt 0 ]; then
    "${SUDO_CMD[@]}" stat -c '%a' "$1" 2>/dev/null || true
  else
    mb_file_mode "$1" || true
  fi
}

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
if [ -z "${MAUS_TEAM_FILE:-}" ]; then
  for _cand in "$HOME"/.config/openmausbot*/team.yaml; do
    [ -f "$_cand" ] && { MAUS_TEAM_FILE="$_cand"; break; }
  done
fi

# --- host 端 -------------------------------------------------------------------
doctor_host() {
  printf '== host 端檢查 ==\n'
  expect FAIL "tailcat：$TAILCAT_BIN" "tailcat 找不到（forward 需要）" -- test -n "$TAILCAT_BIN"
  if [ "$ENABLE_ORCA" = "true" ]; then
    expect FAIL "orca CLI：$ORCA_BIN" "orca CLI 找不到（ENABLE_ORCA=true 需要）" -- test -n "$ORCA_BIN"
  else
    expect WARN "orca CLI：$ORCA_BIN" "orca CLI 找不到（ENABLE_ORCA 未開啟，僅在需要時才需要）" -- test -n "$ORCA_BIN"
  fi
  expect FAIL "python3 可用" "python3 找不到（配對改寫需要）" -- command -v python3
  expect WARN "curl 可用" "curl 找不到（HTTP 探測略過）" -- command -v curl

  local creds="$CREDS_DIR"
  expect FAIL "憑證目錄存在" "憑證目錄不存在：$creds" -- test -d "$creds"
  if [ -d "$creds" ]; then
    local dmode
    dmode="$(mb_file_mode "$creds" || true)"
    expect WARN "憑證目錄權限 700" "憑證目錄權限是 ${dmode:-未知}（建議 700）" -- test "$dmode" = "700"
  fi
  local f_name f_path f_mode
  for f_name in orca.addr ssh.addr; do
    f_path="$creds/$f_name"
    if [ -s "$f_path" ]; then
      result PASS "$f_name 存在"
      f_mode="$(sudo_stat_mode "$f_path")"
      if [ -n "$f_mode" ]; then
        expect WARN "$f_name 權限 600" "$f_name 權限是 $f_mode（建議 600）" -- test "$f_mode" = "600"
      else
        result SKIP "$f_name 權限無法讀取（無 sudo 且目錄無讀權限時正常）"
      fi
    else
      result FAIL "$f_name 不存在或為空（見 README 取得方式）"
    fi
  done
  f_path="$creds/pairing-code"
  if [ -s "$f_path" ]; then
    result PASS "pairing-code 存在"
    f_mode="$(sudo_stat_mode "$f_path")"
    if [ -n "$f_mode" ]; then
      expect WARN "pairing-code 權限 600" "pairing-code 權限是 $f_mode（建議 600）" -- test "$f_mode" = "600"
    else
      result SKIP "pairing-code 權限無法讀取（無 sudo 且目錄無讀權限時正常）"
    fi
    expect WARN "pairing-code 形狀看起來是 orca://pair?..." "pairing-code 不是 orca://pair?... 形狀" \
      -- grep -q '^orca://pair?' "$f_path"
  elif [ "$ENABLE_ORCA" = "true" ]; then
    result FAIL "pairing-code 不存在或為空（ENABLE_ORCA=true 需要；見 README 取得方式）"
  else
    result SKIP "pairing-code 不存在（ENABLE_ORCA 未開啟，只用 tailcat 時不需要）"
  fi

  local unit_file="$SYSTEMD_USER_DIR/$FORWARD_SERVICE.service"
  expect FAIL "forward 服務檔存在" "forward 服務檔不存在：$unit_file（先跑 install-host.sh）" -- test -f "$unit_file"
  if [ -f "$unit_file" ]; then
    expect FAIL "forward 服務 active" "forward 服務未 active（systemctl --user status $FORWARD_SERVICE）" \
      -- systemctl --user is-active --quiet "$FORWARD_SERVICE"
  fi
  local port=""
  [ -s "$creds/forward-port" ] && port="$(cat "$creds/forward-port" 2>/dev/null)"
  [ -n "$port" ] || port="${LOCAL_FORWARD_PORT:-}"
  [ -n "$port" ] || port="$(mb_port_from_orca_env "$ORCA_BIN" "$VM_NAME")"
  [ -n "$port" ] || result WARN "無狀態檔/設定埠也無法從 Orca 環境推導埠"
  if [ -n "$port" ]; then
    local listen_hit=""
    listen_hit="$(ss -ltn 2>/dev/null | grep -E "127\.0\.0\.1:${port}[[:space:]]" || true)"
    expect FAIL "本機埠 $port 在聽" "本機埠 $port 沒有在聽" -- test -n "$listen_hit"
    if command -v curl >/dev/null 2>&1; then
      local tmo=8
      [ "$QUICK" = "1" ] && tmo=4
      expect FAIL "forward 的 HTTP 探測回 200" "forward HTTP 探測失敗（VM 端 tailcat/orca 可能沒起來）" \
        -- curl -fs -m "$tmo" -o /dev/null "http://127.0.0.1:$port/"
    else
      result SKIP "HTTP 探測略過（無 curl）"
    fi
  else
    result WARN "找不到 forward 埠紀錄（狀態檔與 LOCAL_FORWARD_PORT 都空）"
  fi

  # forward watchdog：沒有它，forward 連線死掉（VM 重建/重啟後常見）時
  # 行程還活著但轉發永遠掛住，systemd 的 Restart=always 不會動作，
  # 只能靠人手動重啟。timer 不在 = 這個修法 absent，下面兩項任一缺即 FAIL。
  local wd_service="${FORWARD_SERVICE}-watchdog"
  expect FAIL "forward watchdog timer active" "forward watchdog timer 未 active：$wd_service.timer（連線死掉時不會自動重啟，先跑 install-host.sh）" \
    -- systemctl --user is-active --quiet "$wd_service.timer"
  expect FAIL "forward watchdog 腳本存在且可執行" "forward watchdog 腳本不存在或不可執行：$creds/forward-watchdog.sh（先跑 install-host.sh）" \
    -- test -x "$creds/forward-watchdog.sh"
  if [ -n "${FORWARD_TAILNET_PORT:-}" ]; then
    local tn_service="${FORWARD_TAILNET_SERVICE:-${FORWARD_SERVICE}-tailnet}"
    expect FAIL "tailnet forward 服務 active" "tailnet forward 服務未 active：$tn_service" \
      -- systemctl --user is-active --quiet "$tn_service"
    if [ -n "${TAILSCALE_BIN:-}" ] && command -v curl >/dev/null 2>&1; then
      local tn_ip=""
      tn_ip="$("$TAILSCALE_BIN" ip -4 2>/dev/null | head -n 1 || true)"
      if [ -n "$tn_ip" ]; then
        expect FAIL "tailnet forward 的 HTTP 探測回 200" "tailnet forward HTTP 探測失敗（http://$tn_ip:$FORWARD_TAILNET_PORT/）" \
          -- curl -fs -m 8 -o /dev/null "http://$tn_ip:$FORWARD_TAILNET_PORT/"
      else
        result WARN "取不到 tailscale IP，tailnet forward HTTP 探測略過"
      fi
    else
      result SKIP "tailnet forward HTTP 探測略過（無 tailscale 或 curl）"
    fi
  fi

  if [ "$ENABLE_ORCA" != "true" ]; then
    result SKIP "Orca 環境 '$VM_NAME' 檢查略過（ENABLE_ORCA 未開啟；forward 本身已在上方檢查）"
  elif [ -n "$ORCA_BIN" ]; then
    local list_out existing=""
    list_out="$("$ORCA_BIN" environment list 2>/dev/null || true)"
    existing="$(printf '%s\n' "$list_out" | awk -v n="$VM_NAME" '$2 == n {print $3; exit}')"
    if [ -z "$existing" ]; then
      result FAIL "Orca 環境 '$VM_NAME' 不存在"
    elif [ -n "$port" ] && [ "$existing" = "ws://127.0.0.1:$port" ]; then
      result PASS "Orca 環境 '$VM_NAME' endpoint 正確（ws://127.0.0.1:$port）"
    elif [ -n "$port" ]; then
      result FAIL "Orca 環境 '$VM_NAME' endpoint 不符（紀錄埠 $port）"
    else
      result WARN "Orca 環境 '$VM_NAME' 存在（無埠紀錄可比對）"
    fi
  else
    result SKIP "Orca 環境檢查略過（無 orca CLI）"
  fi

  if id "$SERVICE_USER" >/dev/null 2>&1; then
    result PASS "服務帳號 $SERVICE_USER 存在"
    local bad_groups="" g
    for g in sudo wheel docker; do
      grep -Fxq "$g" <<< "$(id -nG "$SERVICE_USER" 2>/dev/null | tr ' ' '\n')" && bad_groups="$bad_groups $g"
    done
    expect FAIL "服務帳號不在高權限群組" "服務帳號在高權限群組：$bad_groups" -- test -z "$bad_groups"
    local lock_state=""
    if [ "${#SUDO_CMD[@]}" -gt 0 ]; then
      lock_state="$("${SUDO_CMD[@]}" passwd -S "$SERVICE_USER" 2>/dev/null | awk '{print $2}' || true)"
    else
      lock_state="$(passwd -S "$SERVICE_USER" 2>/dev/null | awk '{print $2}' || true)"
    fi
    if [ -n "$lock_state" ]; then
      expect FAIL "服務帳號密碼已鎖定" "服務帳號密碼未鎖定（狀態 $lock_state）" -- test "$lock_state" = "L"
    else
      result SKIP "密碼鎖定狀態無法讀取"
    fi
    local home_dir home_mode=""
    home_dir="$(mb_user_home "$SERVICE_USER" || true)"
    if [ -n "$home_dir" ]; then
      home_mode="$(sudo_stat_mode "$home_dir")"
      if [ -n "$home_mode" ]; then
        expect WARN "服務帳號家目錄權限 700" "家目錄權限是 $home_mode（建議 700）" -- test "$home_mode" = "700"
      else
        result SKIP "家目錄權限無法讀取"
      fi
    fi
  else
    result FAIL "服務帳號 $SERVICE_USER 不存在"
  fi

  if [ -n "${TAILSCALE_BIN:-}" ]; then
    local prefs operator="" runssh=""
    prefs="$("$TAILSCALE_BIN" debug prefs 2>/dev/null || true)"
    if [ -n "$prefs" ]; then
      operator="$(printf '%s' "$prefs" | python3 -c 'import sys,json; print((json.load(sys.stdin).get("OperatorUser") or ""))' 2>/dev/null || true)"
      runssh="$(printf '%s' "$prefs" | python3 -c 'import sys,json; print("true" if json.load(sys.stdin).get("RunSSH") else "false")' 2>/dev/null || true)"
      if [ "$operator" = "$SERVICE_USER" ]; then
        result FAIL "OperatorUser 是服務帳號 $SERVICE_USER（高權限外洩，立即還原）"
      elif [ -n "$operator" ]; then
        result PASS "OperatorUser 不是服務帳號"
      else
        result WARN "OperatorUser 無法判讀"
      fi
      expect FAIL "Tailscale SSH 已開啟" "Tailscale SSH 未開啟（VM 端無法 SSH 進本機）" -- test "$runssh" = "true"
    else
      result SKIP "tailscale debug prefs 無輸出"
    fi
  else
    result SKIP "未找到 tailscale，略過 SSH/OperatorUser 檢查"
  fi
  result SKIP "tailnet ACL 是否允許 VM 以 $SERVICE_USER 登入：主機端無法驗證，請在 Tailscale 主控台確認 ssh 規則"

  if [ -n "${MAUS_BIN:-}" ] && [ -f "${MAUS_TEAM_FILE:-}" ]; then
    python3 "$SCRIPT_DIR/lib/team_edit.py" --file "$MAUS_TEAM_FILE" --bot-name "$MAUS_BOT_NAME" \
      --rooms "${MAUS_ROOMS:-}" --model "${MAUS_BOT_MODEL:-}" --soul-file "$SCRIPT_DIR/lib/bot_soul.txt" \
      --effort "$MAUS_BOT_EFFORT" --approval "$MAUS_BOT_APPROVAL" --computer "$MAUS_BOT_COMPUTER" \
      --check >/dev/null 2>&1
    local team_rc=$?
    if [ "$team_rc" = "0" ]; then
      result PASS "team.yaml 已含 bot 與房間成員"
    elif [ "$team_rc" = "3" ]; then
      result FAIL "team.yaml 缺 bot 或房間成員（先跑 install-host.sh）"
    else
      result FAIL "team.yaml 檢查出錯（房間不存在或格式問題）"
    fi
    local token_hit=""
    token_hit="$("$MAUS_BIN" token list 2>/dev/null | awk -v want="$MAUS_TOKEN_LABEL" '$1 == want {print "yes"; exit}' || true)"
    expect FAIL "token 名稱 '$MAUS_TOKEN_LABEL' 在清單上" "token 名稱不在清單上（尚未建立或已撤銷）" -- test -n "$token_hit"
    local home_dir2 token_path token_mode=""
    home_dir2="$(mb_user_home "$SERVICE_USER" || true)"
    [ -n "$home_dir2" ] || home_dir2="/home/$SERVICE_USER"
    token_path="$home_dir2/.config/openmausbot/token"
    token_mode="$(sudo_stat_mode "$token_path")"
    if [ -n "$token_mode" ]; then
      expect FAIL "token 檔權限 600" "token 檔權限是 $token_mode（必須 600）" -- test "$token_mode" = "600"
      if [ "${#SUDO_CMD[@]}" -gt 0 ]; then
        expect WARN "whoami 以服務帳號身分通過" "whoami 未過（手動以服務帳號執行確認）" \
          -- "${SUDO_CMD[@]}" -u "$SERVICE_USER" env HOME="$home_dir2" "$MAUS_BIN" whoami --token-file "$token_path" --url "$MAUS_URL"
      else
        result SKIP "whoami 略過（無免密 sudo）"
      fi
    else
      result SKIP "token 檔權限無法讀取（無 sudo 時無法確認家目錄內檔案）"
    fi
  else
    result SKIP "Maus 檢查略過（找不到 openmausbot 或團隊設定檔）"
  fi
}

# --- VM 端 ---------------------------------------------------------------------
doctor_vm() {
  printf '== VM 端檢查 ==\n'
  if [ -z "${VM_HOME:-}" ]; then
    result FAIL "VM_HOME 未設定（在 config.env 填 VM_HOME 或 VM_USER）"
    return 0
  fi
  local tc_dir="$VM_HOME/tailcat"
  local keys_dir="$VM_HOME/.config/tailcat/keys"
  expect FAIL "tailcat 目錄存在" "tailcat 目錄不存在：$tc_dir" -- test -d "$tc_dir"
  expect FAIL "tailcat binary 可執行" "tailcat binary 不存在或不可執行" -- test -x "$tc_dir/tailcat"
  local k
  for k in orca ssh; do
    expect FAIL "金鑰 $k 存在" "金鑰 $k 不見了（install-or-restore 會重生，但位址會變）" \
      -- test -f "$keys_dir/$k.private.json"
    if [ -s "$tc_dir/$k.addr" ]; then
      local amode=""
      amode="$(mb_file_mode "$tc_dir/$k.addr" || true)"
      result PASS "$k 位址檔存在（權限 ${amode:-未知}）"
      expect WARN "$k 位址檔權限 600" "$k 位址檔權限是 ${amode:-未知}（位址即憑證，建議 600）" -- test "$amode" = "600"
    else
      result FAIL "$k 位址檔不存在（服務沒跑起來過）"
    fi
  done
  expect WARN "install-or-restore.sh 存在" "install-or-restore.sh 不存在（hook 不健康時靠它還原）" \
    -- test -f "$tc_dir/install-or-restore.sh"
  local s
  for s in orca ssh; do
    expect FAIL "tailcat-$s.service active" "tailcat-$s.service 未 active" \
      -- systemctl is-active --quiet "tailcat-$s.service"
    if [ -f "$tc_dir/tailcat-$s.service" ] && [ -f "/etc/systemd/system/tailcat-$s.service" ]; then
      expect WARN "tailcat-$s.service 的 /etc 副本與 canonical 一致" "tailcat-$s.service 的 /etc 副本與 canonical 不同（自檢會修好）" \
        -- cmp -s "$tc_dir/tailcat-$s.service" "/etc/systemd/system/tailcat-$s.service"
    fi
  done

  # runtime hook 自檢（這台 VM 沒有 OS cron；定義與腳本在 ~/hooks/ 持久區）
  local hooks_dir="$VM_HOME/hooks"
  local hook_def="$hooks_dir/definitions/tailcat-health.json"
  local hook_script="$hooks_dir/scripts/tailcat-health.sh"
  expect FAIL "hook 定義存在" "hook 定義不存在：$hook_def（先跑 install-vm.sh）" -- test -f "$hook_def"
  expect FAIL "hook 腳本存在且可執行" "hook 腳本不存在或不可執行：$hook_script" -- test -x "$hook_script"
  if [ -f "$hook_def" ] && command -v python3 >/dev/null 2>&1; then
    local hook_info="" hook_enabled="" hook_interval="" hook_path=""
    hook_info="$(python3 - "$hook_def" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    print("true" if d.get("enabled") else "false")
    print(d.get("poll_interval_secs"))
    print(d.get("script_path") or "")
except Exception:
    print("error")
    print("")
    print("")
PYEOF
)"
    hook_enabled="$(printf '%s\n' "$hook_info" | sed -n '1p')"
    hook_interval="$(printf '%s\n' "$hook_info" | sed -n '2p')"
    hook_path="$(printf '%s\n' "$hook_info" | sed -n '3p')"
    if [ "$hook_enabled" = "true" ]; then
      result PASS "hook 已 enabled"
    elif [ "$hook_enabled" = "error" ]; then
      result FAIL "hook 定義無法解析"
    else
      result FAIL "hook 未 enabled"
    fi
    expect WARN "hook poll_interval_secs=$VM_HOOK_POLL_SECS" "hook poll_interval_secs 是 ${hook_interval:-未知}" \
      -- test "$hook_interval" = "$VM_HOOK_POLL_SECS"
    # shellcheck disable=SC2088 # 比對 runtime script_path 字面值，不展開
    expect WARN "hook script_path 正確" "hook script_path 是 ${hook_path:-未知}" \
      -- test "$hook_path" = "~/hooks/scripts/tailcat-health.sh"
    local hook_log="$hooks_dir/logs/tailcat-health.jsonl"
    if [ -f "$hook_log" ]; then
      local recent="" recent_outcome="" recent_age=""
      recent="$(python3 - "$hook_log" <<'PYEOF'
import json, sys, time
last = None
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    if d.get("dry_run"):
        continue
    last = d
if last is None:
    print("none|0")
else:
    age = int(time.time() - float(last.get("finished_at_ms", 0)) / 1000)
    print(f"{last.get('outcome', 'unknown')}|{age}")
PYEOF
)"
      recent_outcome="${recent%%|*}"
      recent_age="${recent##*|}"
      if [ "$recent_outcome" = "none" ]; then
        result WARN "hook 尚無正式執行紀錄（runtime 可能還沒跑過第一輪）"
      elif [ "$recent_outcome" != "silent" ]; then
        result FAIL "最近一次 hook 執行 outcome=$recent_outcome（非 silent，代表自檢後仍不健康）"
      elif [ "$recent_age" -gt $((VM_HOOK_POLL_SECS * 2 + 300)) ]; then
        result FAIL "最近一次 hook 執行距今 ${recent_age}s（超過 2 個 poll 週期，hook 疑似停跑）"
      else
        result PASS "最近一次 hook 執行 silent healthy（${recent_age}s 前）"
      fi
    else
      result WARN "hook 尚無執行紀錄檔（runtime 可能還沒跑過）"
    fi
  elif [ -f "$hook_def" ]; then
    result SKIP "hook 定義/最近執行檢查略過（無 python3）"
  fi
  expect WARN "runtime 排程檔存在" "runtime 排程檔不存在（runtime 尚未排程，第一輪後會建立）" \
    -- test -f "$hooks_dir/runtime/poll-schedule/tailcat-health.json"
  # hook-guard：hook 本體被停用時唯一的自動拉回機制（systemd timer）。
  # 缺了不直接代表 hook 壞掉（hook enabled 檢查已 FAIL），故 WARN 等級，
  # 與 host 端 watchdog 的 FAIL 分工一致：hook 是主，guard 是保險。
  expect WARN "hook-guard timer active" "tailcat-hook-guard.timer 未 active（hook 被停用時不會自動拉回 enabled；重跑 install-vm.sh）" \
    -- systemctl is-active --quiet tailcat-hook-guard.timer
  # orca-health 是 VM 既有的另一支 runtime hook，本包不管理它，只提醒：
  # 它若是停用，VM 重建後 orca 服務不會自動還原（tailcat-health 只管 tailcat）。
  local orca_hook_def="$hooks_dir/definitions/orca-health.json"
  if [ -f "$orca_hook_def" ] && command -v python3 >/dev/null 2>&1; then
    local orca_hook_enabled=""
    orca_hook_enabled="$(python3 - "$orca_hook_def" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    print("true" if d.get("enabled") else "false")
except Exception:
    print("error")
PYEOF
)"
    if [ "$orca_hook_enabled" = "true" ]; then
      result PASS "orca-health hook 已 enabled（本包不管理，僅提醒）"
    elif [ "$orca_hook_enabled" = "error" ]; then
      result WARN "orca-health hook 定義無法解析（本包不管理，請至 VM 確認）"
    else
      result WARN "orca-health hook 未 enabled（本包不管理；VM 重建後 orca 服務不會自動還原，請至 VM 確認後開啟）"
    fi
  fi
  if [ "$QUICK" != "1" ] && [ -x "$tc_dir/tailcat" ] && [ -s "$tc_dir/orca.addr" ]; then
    expect FAIL "tailcat ping 到 orca 位址成功" "tailcat ping 失敗（DERP 或服務異常）" \
      -- timeout 30 "$tc_dir/tailcat" ping "$(cat "$tc_dir/orca.addr")"
  else
    result SKIP "tailcat ping 略過（--quick 或前置條件不足）"
  fi
  if [ "$ENABLE_ORCA" != "true" ]; then
    result SKIP "Orca 埠 $VM_ORCA_PORT 在聽檢查略過（ENABLE_ORCA 未開啟）"
  else
    local orca_listen=""
    orca_listen="$(ss -ltn 2>/dev/null | grep -E ":${VM_ORCA_PORT}[[:space:]]" || true)"
    expect WARN "Orca 埠 $VM_ORCA_PORT 在聽" "Orca 埠 $VM_ORCA_PORT 沒有在聽（tailcat 通了也連不到 Orca）" -- test -n "$orca_listen"
  fi
}

fmt_signals() {
  local s="${1:-}"
  if [ -z "$s" ]; then
    printf '（無）'
  else
    printf '%s' "$s" | tr '\n' ' ' | sed 's/ *$//'
  fi
}

main() {
  case "$SIDE" in
    auto)
      # 與 setup.sh 同一套判斷（lib/detect.sh 的 mb_detect_side），不再各用一套規則：
      # 判斷不出端別（unknown／ambiguous）時與 setup.sh 一致：列訊號、exit 2、不猜。
      local vm_signals host_signals detected
      vm_signals="$(mb_detect_vm_signals)"
      host_signals="$(mb_detect_host_signals)"
      detected="$(mb_detect_side)"
      printf '[doctor] VM 訊號：%s\n' "$(fmt_signals "$vm_signals")"
      printf '[doctor] host 訊號：%s\n' "$(fmt_signals "$host_signals")"
      case "$detected" in
        vm)
          printf '[doctor] 判斷：VM 端（--side auto）\n'
          doctor_vm
          ;;
        host)
          printf '[doctor] 判斷：host 端（--side auto）\n'
          doctor_host
          ;;
        unknown)
          mb_err "判斷不明：VM 與 host 的訊號都沒有，無法確定這台機器的角色（與 setup.sh 一致）。"
          mb_err "不要猜：請使用者確認這台機器的角色，或用 --side vm|host 明確指定再跑；本次不檢查任一端。"
          exit 2
          ;;
        ambiguous)
          mb_err "判斷不明：VM 與 host 的訊號都有（見上），無法確定這台機器的角色（與 setup.sh 一致）。"
          mb_err "不要猜：請使用者確認這台機器的角色，或用 --side vm|host 明確指定再跑；本次不檢查任一端。"
          exit 2
          ;;
      esac
      ;;
    host) doctor_host ;;
    vm) doctor_vm ;;
    all) doctor_host; doctor_vm ;;
    *) mb_die "--side 只能是 auto|host|vm|all，目前是 $SIDE" ;;
  esac
  printf '== 結果：PASS %d、WARN %d、FAIL %d、SKIP %d ==\n' "$PASS_N" "$WARN_N" "$FAIL_N" "$SKIP_N"
  [ "$FAIL_N" = "0" ] || exit 1
  exit 0
}

main "$@"
