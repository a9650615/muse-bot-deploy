#!/usr/bin/env bash
# muse-bot-deploy — 單一入口：自動判斷這台是 VM 端還是 host 端、探測設定、呼叫對應安裝腳本
#
# 設計：
#   - 先判斷端別（訊號邏輯在 lib/detect.sh）：兩邊都沒有或兩邊都有就停下（exit 2），不猜。
#   - 再探測設定：探測得到的值自動填（並以環境變數傳給安裝腳本），探測不到的留給
#     config.env 或呼叫端處理；正式安裝前缺值就停下（exit 3）並逐項說明，不猜值。
#   - 權限：VM 端正式安裝需要 root；已是 root 或有免密 sudo 才能繼續（exit 4 其餘情況）。
#     host 端需要 sudo 的步驟由 install-host.sh 處理，setup 只在完全沒有 sudo 時預先停下。
#   - --dry-run 只預覽：不改任何檔案、不需要 root／sudo。給 AI 助理的完整流程見 AGENTS.md。
#
# 用法：./setup.sh [--dry-run] [--config FILE] [--side auto|vm|host] [-- <安裝腳本參數>]
# exit code：0=安裝腳本成功（或其回傳碼）、2=用法錯誤或判斷不出端別、3=缺值、4=權限不足
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/detect.sh
. "$SCRIPT_DIR/lib/detect.sh"

CONFIG_FILE="${MUSE_BOT_DEPLOY_CONFIG:-$SCRIPT_DIR/config.env}"
CONFIG_EXPLICIT=0
DRY_RUN=0
SIDE="auto"
EXTRA_ARGS=()

usage() {
  cat <<'EOF'
Usage: ./setup.sh [options] [-- <extra args for the installer>]

自動判斷這台機器是 VM 端還是 host 端，探測設定後呼叫對應的安裝腳本。

  --config FILE    設定檔（預設 ./config.env；不存在時只靠探測與預設值）
  --dry-run        只判斷與探測並顯示安裝計畫，不改任何東西、不需要 root/sudo
  --side SIDE      auto|vm|host（預設 auto；明確指定時跳過自動判斷）
  -h, --help       這段說明

  -- 之後的參數原樣傳給安裝腳本（例如 -- --skip-maus）。

exit code: 0 成功（或安裝腳本的回傳碼）、2 用法錯誤或判斷不出端別、
           3 缺值（探測不到又沒填 config，見輸出說明）、4 權限不足（正式安裝需要 root/sudo）
EOF
}

die2() { printf '[setup] ERROR: %s\n' "$1" >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --config)
      [ $# -ge 2 ] || die2 "--config 需要檔案路徑"
      CONFIG_FILE="$2"; CONFIG_EXPLICIT=1; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --side)
      [ $# -ge 2 ] || die2 "--side 需要 auto|vm|host"
      SIDE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; EXTRA_ARGS=("$@"); break ;;
    *) die2 "未知參數：$1（--help 看用法）" ;;
  esac
done
case "$SIDE" in
  auto|vm|host) : ;;
  *) die2 "--side 只能是 auto|vm|host，目前是 $SIDE" ;;
esac

mb_load_config "$CONFIG_FILE"

# 記下那些值在探測前就已設定（來自環境變數或 config.env），供摘要標示來源。
declare -A PRESET=()
for _k in VM_HOME VM_USER VM_ORCA_PORT VM_EGRESS_PROXY VM_TAILCAT_REGION \
          TAILCAT_BIN ORCA_BIN MAUS_BIN TAILSCALE_BIN MAUS_TEAM_FILE \
          CREDS_DIR LOCAL_FORWARD_PORT FORWARD_SERVICE MAUS_ROOMS; do
  if [ -n "${!_k:-}" ]; then PRESET["$_k"]=1; fi
done

VM_SIGNALS="$(mb_detect_vm_signals)"
HOST_SIGNALS="$(mb_detect_host_signals)"
if [ "$SIDE" = "auto" ]; then
  DETECTED="$(mb_detect_side)"
else
  DETECTED="$SIDE"
fi

fmt_signals() {
  local s="${1:-}"
  if [ -z "$s" ]; then
    printf '（無）'
  else
    printf '%s' "$s" | tr '\n' ' ' | sed 's/ *$//'
  fi
}
printf '[setup] VM 訊號：%s\n' "$(fmt_signals "$VM_SIGNALS")"
printf '[setup] host 訊號：%s\n' "$(fmt_signals "$HOST_SIGNALS")"

case "$DETECTED" in
  vm|host) : ;;
  unknown)
    mb_err "判斷不明：VM 與 host 的訊號都沒有，無法確定這台機器的角色。"
    mb_err "不要猜：請使用者確認這台是要裝 VM 端還是 host 端；角色確定後可用 --side vm|host 明確指定再跑，本次不安裝。"
    exit 2
    ;;
  ambiguous)
    mb_err "判斷不明：VM 與 host 的訊號都有（見上），無法確定這台機器的角色。"
    mb_err "不要猜：請使用者確認這台是要裝 VM 端還是 host 端；角色確定後可用 --side vm|host 明確指定再跑，本次不安裝。"
    exit 2
    ;;
esac
if [ "$SIDE" != "auto" ]; then
  printf '[setup] 端別由 --side %s 明確指定（自動判斷訊號如上）\n' "$SIDE"
fi

if [ "$DETECTED" = "vm" ]; then
  mb_probe_vm_values
else
  mb_probe_host_values
fi
mb_apply_defaults

# --- 摘要（憑證與含認證的 proxy 只標示有無，不印值）-----------------------------
src_tag() {
  local k="$1" probed_var="MB_PROBED_$1"
  if [ -n "${PRESET[$k]:-}" ]; then
    printf 'config/環境變數'
  elif [ -n "${!probed_var:-}" ]; then
    printf '探測'
  else
    printf '預設值'
  fi
}
show_val() {
  # show_val <KEY> <顯示值>：值為空印（未設定）
  local k="$1" v="$2"
  if [ -z "$v" ]; then
    printf '[setup] %s：（未設定）\n' "$k"
  else
    printf '[setup] %s=%s（%s）\n' "$k" "$v" "$(src_tag "$k")"
  fi
}
if [ "$DETECTED" = "vm" ]; then
  printf '[setup] 判斷：VM 端\n'
  show_val VM_HOME "${VM_HOME:-}"
  show_val VM_USER "${VM_USER:-}"
  show_val VM_ORCA_PORT "${VM_ORCA_PORT:-}"
  show_val VM_TAILCAT_REGION "${VM_TAILCAT_REGION:-}"
  if [ -n "${VM_EGRESS_PROXY:-}" ]; then
    printf '[setup] VM_EGRESS_PROXY：（已探測/設定，值不印出，來源：%s）\n' "$(src_tag VM_EGRESS_PROXY)"
  else
    printf '[setup] VM_EGRESS_PROXY：（未設定）\n'
  fi
else
  printf '[setup] 判斷：host 端\n'
  show_val TAILCAT_BIN "${TAILCAT_BIN:-}"
  show_val ORCA_BIN "${ORCA_BIN:-}"
  show_val MAUS_BIN "${MAUS_BIN:-}"
  show_val TAILSCALE_BIN "${TAILSCALE_BIN:-}"
  show_val MAUS_TEAM_FILE "${MAUS_TEAM_FILE:-}"
  show_val CREDS_DIR "${CREDS_DIR:-}"
  show_val FORWARD_SERVICE "${FORWARD_SERVICE:-}"
  if [ -n "${LOCAL_FORWARD_PORT:-}" ]; then
    show_val LOCAL_FORWARD_PORT "$LOCAL_FORWARD_PORT"
  else
    printf '[setup] LOCAL_FORWARD_PORT：（未設定，安裝時自動挑埠）\n'
  fi
  if [ -n "${MAUS_ROOMS:-}" ]; then
    printf '[setup] MAUS_ROOMS：（已設定）\n'
  else
    printf '[setup] MAUS_ROOMS：（未設定）\n'
  fi
fi

# --- 缺值檢查（正式安裝前；--skip-* 的步驟不在檢查範圍）-------------------------
HAS_SKIP_MAUS=0
for _a in ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}; do
  [ "$_a" = "--skip-maus" ] && HAS_SKIP_MAUS=1
done
MISSING=()
if [ "$DETECTED" = "vm" ]; then
  if [ -z "${VM_HOME:-}" ]; then
    MISSING+=("VM_HOME：探測不到唯一的 VM 家目錄（候選為零或多個）。請在 config.env 填 VM_HOME（或 VM_USER 讓它推導 /home/<user>），不要猜。")
  fi
else
  if [ -z "${MAUS_ROOMS:-}" ] && [ "$HAS_SKIP_MAUS" = "0" ]; then
    MISSING+=("MAUS_ROOMS：bot 要加入的房間探測不到（也不要猜）。請在 config.env 填 MAUS_ROOMS（逗號分隔），或用 -- --skip-maus 略過 Maus 步驟。")
  fi
  if [ -z "${TAILCAT_BIN:-}" ]; then
    MISSING+=("TAILCAT_BIN：找不到 tailcat 指令。請先安裝 tailcat，或在 config.env 填 TAILCAT_BIN 路徑。")
  fi
  if [ -z "${ORCA_BIN:-}" ]; then
    MISSING+=("ORCA_BIN：找不到 orca CLI。請先安裝 Orca（或讓 orca 進 PATH），或在 config.env 填 ORCA_BIN 路徑。")
  fi
  if [ -z "${MAUS_BIN:-}" ] && [ "$HAS_SKIP_MAUS" = "0" ]; then
    MISSING+=("MAUS_BIN：找不到 openmausbot 指令。請先安裝 OpenMausBot，或用 -- --skip-maus 略過 Maus 步驟。")
  fi
  if [ -z "${MAUS_TEAM_FILE:-}" ] && [ "$HAS_SKIP_MAUS" = "0" ]; then
    MISSING+=("MAUS_TEAM_FILE：找不到團隊設定檔。請在 config.env 填 MAUS_TEAM_FILE（既有 team.yaml 路徑），或用 -- --skip-maus 略過 Maus 步驟。")
  fi
fi
if [ "${#MISSING[@]}" -gt 0 ]; then
  for _m in "${MISSING[@]}"; do
    printf '[setup] 缺值：%s\n' "$_m" >&2
  done
  printf '[setup] 停在安裝前：補齊 config.env（cp config.example.env config.env 後填）或同名環境變數後重跑 ./setup.sh。缺值不要猜。\n' >&2
  exit 3
fi

# --- 權限檢查 -------------------------------------------------------------------
UID_NOW="$(id -u)"
SUDO_BIN="${MB_DETECT_SUDO_BIN:-sudo}"
USE_SUDO_ENV=0
if [ "$DETECTED" = "vm" ]; then
  if [ "$UID_NOW" = "0" ]; then
    printf '[setup] 權限：已是 root\n'
  elif mb_detect_sudo_ok; then
    USE_SUDO_ENV=1
    printf '[setup] 權限：非 root，但免密 sudo 可用（正式安裝會用 sudo 執行）\n'
  elif [ "$DRY_RUN" = "1" ]; then
    mb_warn "非 root 且無免密 sudo：--dry-run 可預覽；正式安裝需要 root（sudo ./setup.sh）或免密 sudo。"
  else
    mb_err "需要 root 才能在 VM 端安裝：偵測不到 root，也沒有可用的免密 sudo（${SUDO_BIN} 不存在或 sudo -n 失敗）。"
    mb_err "請以 sudo ./setup.sh 重跑，或先讓目前帳號可免密 sudo；不要用重啟服務或改權限的方式繞過。本次不安裝。"
    exit 4
  fi
else
  if [ "$UID_NOW" != "0" ] && [ "$DRY_RUN" = "0" ]; then
    if ! mb_detect_sudo_present; then
      mb_err "需要 sudo 才能建立服務帳號與調整系統設定：找不到 sudo 指令。請以有 sudo 權限的帳號重跑，或先安裝 sudo。本次不安裝。"
      exit 4
    elif ! mb_detect_sudo_ok; then
      mb_warn "sudo 需要密碼：正式安裝可能停在 sudo 提示。請由使用者本人在場時執行，不要代輸入密碼；AI 助理先回報此狀態。"
    fi
  fi
fi

# --- 呼叫對應安裝腳本 -------------------------------------------------------------
INSTALLER_ARGS=()
if [ "$CONFIG_EXPLICIT" = "1" ]; then
  INSTALLER_ARGS+=(--config "$CONFIG_FILE")
fi
if [ "$DRY_RUN" = "1" ]; then
  INSTALLER_ARGS+=(--dry-run)
fi
if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
  INSTALLER_ARGS+=("${EXTRA_ARGS[@]}")
fi

if [ "$DETECTED" = "vm" ]; then
  INSTALLER="$SCRIPT_DIR/install-vm.sh"
  DOCTOR_HINT="./doctor.sh --side vm"
else
  INSTALLER="$SCRIPT_DIR/install-host.sh"
  DOCTOR_HINT="./doctor.sh --side host"
fi

RC=0
if [ "$USE_SUDO_ENV" = "1" ] && [ "$DRY_RUN" = "0" ]; then
  # sudo 會清掉環境變數：把探測/設定值逐一以 env 傳入（只印鍵名，不印值）。
  ENV_ARGS=()
  ENV_KEYS=""
  for _k in VM_HOME VM_USER VM_ORCA_PORT VM_EGRESS_PROXY VM_TAILCAT_REGION \
            VM_HOOK_POLL_SECS VM_TAILCAT_SSH_MODE ENABLE_ORCA \
            TAILCAT_VERSION TAILCAT_TARBALL_SHA256; do
    if [ -n "${!_k:-}" ]; then
      ENV_ARGS+=("$_k=${!_k}")
      ENV_KEYS="$ENV_KEYS $_k"
    fi
  done
  printf '[setup] 以 sudo 呼叫 VM 端安裝（傳入環境變數：%s，不印出值）\n' "$ENV_KEYS"
  "$SUDO_BIN" env "${ENV_ARGS[@]}" bash "$INSTALLER" "${INSTALLER_ARGS[@]}" || RC=$?
else
  printf '[setup] 呼叫：bash %s' "$INSTALLER"
  for _a in ${INSTALLER_ARGS[@]+"${INSTALLER_ARGS[@]}"}; do
    printf ' %q' "$_a"
  done
  printf '\n'
  bash "$INSTALLER" "${INSTALLER_ARGS[@]}" || RC=$?
fi

if [ "$RC" = "0" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    printf '[setup] dry-run 完成（未安裝）。正式安裝：去掉 --dry-run 重跑 ./setup.sh（先給使用者看上面的計畫）。\n'
  else
    printf '[setup] 安裝完成。驗證：%s（在 clone 目錄執行；需要同一份 config 時加 --config）\n' "$DOCTOR_HINT"
  fi
fi
exit "$RC"
