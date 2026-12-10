#!/usr/bin/env bash
# muse-bot-deploy — VM 端安裝（在 VM 上、以 root 執行）
#
# 做三件事（全部 idempotent；canonical 副本放在家目錄 tailcat/ 下，/etc 只是安裝目標）：
#   1. tailcat 伺服器（orca/ssh 兩支 systemd 服務）就緒：binary、金鑰、unit、啟動驗證
#   2. 每 15 分鐘自檢：這台 VM 沒有 OS cron，用 runtime 托管的 hook
#      （~/hooks/definitions/tailcat-health.json + ~/hooks/scripts/tailcat-health.sh，
#      都在家目錄持久區，VM 重建後 home 還在 hook 就還在）；不健康時 hook 自動跑
#      install-or-restore.sh 還原。
#   2b. hook-guard（systemd timer）：hook 被停用（enabled=false）時 runtime 不會
#      再排程它、重建後也沒人拉回 tailcat；guard 只負責把 enabled 改回 true，
#      健康檢查與還原仍歸 hook 本體（2026-12-10 實測停用事件後加裝）。
#   3.（可選）把 Orca run.sh 的 --pairing-address 改成正確位址（值由 config 或
#      tailscale ip 推導，推導不到就跳過並警告，絕不寫死）
#
# 既有的 install-or-restore.sh 若已存在預設不覆蓋（除非 --update-restore）；
# 每次 start 前 restore 都會驗證 binary 與金鑰，缺了才補、補金鑰會警告位址變更。
# 位址檔（*.addr）是憑證：本腳本只列檔名與權限，絕不印出內容。
#
# 用法（在 VM 的 clone 目錄）：
#   sudo ./install-vm.sh [--config FILE] [--dry-run] [--no-start]
#                        [--skip-orca-pairing-address] [--restart-orca]
#                        [--emit-pairing] [--update-restore]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/detect.sh
. "$SCRIPT_DIR/lib/detect.sh"

CONFIG_FILE="${MUSE_BOT_DEPLOY_CONFIG:-$SCRIPT_DIR/config.env}"
DRY_RUN=0
NO_START=0
SKIP_PAIRING_ADDR=0
RESTART_ORCA=0
EMIT_PAIRING=0
UPDATE_RESTORE=0

usage() {
  cat <<'EOF'
Usage: sudo install-vm.sh [options]
  --config FILE                 設定檔（預設 ./config.env）
  --dry-run                     只印出會執行的指令（非 root 也可預覽）
  --no-start                    只裝檔案，不啟動服務；hook 定義以停用狀態寫入
  --skip-orca-pairing-address   不動 Orca run.sh 的 --pairing-address
  --restart-orca                配對位址有變更時順帶重啟 Orca 服務（預設不重啟）
  --emit-pairing                把 VM 當下最新的配對 URL 寫入 ~/orca/pairing.txt（600，不印出）
  --update-restore              覆蓋既有的 install-or-restore.sh（預設保留原檔）
  -h, --help                    這段說明
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --no-start) NO_START=1; shift ;;
    --skip-orca-pairing-address) SKIP_PAIRING_ADDR=1; shift ;;
    --restart-orca) RESTART_ORCA=1; shift ;;
    --emit-pairing) EMIT_PAIRING=1; shift ;;
    --update-restore) UPDATE_RESTORE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) mb_die "未知參數：$1（--help 看用法）" ;;
  esac
done
export DRY_RUN

mb_load_config "$CONFIG_FILE"
# VM_HOME（與相關 VM 值）未設定時先探測：家目錄下要有 hooks/tailcat/orca 標記的唯一候選，
# 探測不到就維持未設定，由下面的檢查停下並說明（或改走 ./setup.sh）。
if [ -z "${VM_HOME:-}" ]; then
  mb_probe_vm_values || true
fi
mb_apply_defaults

case "${VM_TAILCAT_SSH_MODE:-no-auth-ssh}" in
  no-auth-ssh|ssh) : ;;
  *) mb_die "VM_TAILCAT_SSH_MODE 只能是 no-auth-ssh 或 ssh，目前是 ${VM_TAILCAT_SSH_MODE}" ;;
esac
case "${VM_EGRESS_PROXY:-}" in
  *' '*|*'"'*|*"'"*|*$'\t'*)
    mb_die "VM_EGRESS_PROXY 格式不合法（含空白或引號）；請填無認證形式的 proxy 網址或留空" ;;
esac
case "${VM_EGRESS_PROXY:-}" in
  ""|http://*|https://*|socks5://*|socks5h://*) : ;;
  *) mb_die "VM_EGRESS_PROXY 應以 http://、https:// 或 socks5:// 開頭，或留空" ;;
esac

[ -n "${VM_HOME:-}" ] || mb_die "VM_HOME 未設定：探測不到唯一的 VM 家目錄。請在 config.env 填 VM 家目錄（或 VM_USER 讓腳本推導 /home/<user>），或改用 ./setup.sh 自動探測"
TC_DIR="$VM_HOME/tailcat"
KEYS_DIR="$VM_HOME/.config/tailcat/keys"
ORCA_DIR="$VM_HOME/orca"
HOOKS_DIR="$VM_HOME/hooks"
HOOK_DEF="$HOOKS_DIR/definitions/tailcat-health.json"
HOOK_SCRIPT="$HOOKS_DIR/scripts/tailcat-health.sh"
# shellcheck disable=SC2088 # runtime script_path 的字面值，刻意不展開
HOOK_SCRIPT_PATH="~/hooks/scripts/tailcat-health.sh"

if [ "$(id -u)" != "0" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    mb_warn "非 root 執行（dry-run 預覽模式允許）；實際安裝請 sudo 重跑"
  else
    mb_die "需要 root 才能裝 systemd unit 與金鑰，請以 sudo ./install-vm.sh 執行"
  fi
fi
[ -d "$(dirname "$VM_HOME")" ] || mb_die "VM_HOME 的上層目錄不存在：$VM_HOME"
[ -f "$SCRIPT_DIR/vm/tailcat-health.sh" ] && [ -f "$SCRIPT_DIR/lib/hook_patch.py" ] \
  || mb_die "找不到 vm/tailcat-health.sh 或 lib/hook_patch.py，請在完整 clone 的目錄執行本腳本"

# install_content <dest> <content> <mode>：內容不同才寫（先備份），dry-run 只印計畫。
install_content() {
  local dest="$1" content="$2" mode="$3" changed=0
  if [ -f "$dest" ]; then
    [ "$(cat "$dest")" != "$content" ] && changed=1
  else
    changed=1
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] install %s (mode %s, changed=%s)\n' "$dest" "$mode" "$([ "$changed" = "1" ] && echo yes || echo no)"
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  if [ "$changed" = "1" ] && [ -f "$dest" ]; then
    cp -a "$dest" "$dest.bak-$(date +%Y%m%d%H%M%S)-muse-bot-deploy"
  fi
  if [ "$changed" = "1" ]; then
    printf '%s\n' "$content" > "$dest"
  fi
  chmod "$mode" "$dest"
}

proxy_env_lines() {
  [ -n "${VM_EGRESS_PROXY:-}" ] || return 0
  cat <<EOF
Environment=HTTP_PROXY=$VM_EGRESS_PROXY
Environment=HTTPS_PROXY=$VM_EGRESS_PROXY
Environment=ALL_PROXY=$VM_EGRESS_PROXY
Environment=http_proxy=$VM_EGRESS_PROXY
Environment=https_proxy=$VM_EGRESS_PROXY
Environment=all_proxy=$VM_EGRESS_PROXY
Environment=NO_PROXY=localhost,127.0.0.1,::1
Environment=no_proxy=localhost,127.0.0.1,::1
EOF
}

proxy_export_lines() {
  [ -n "${VM_EGRESS_PROXY:-}" ] || return 0
  cat <<EOF
export HTTP_PROXY="$VM_EGRESS_PROXY"
export HTTPS_PROXY="$VM_EGRESS_PROXY"
export ALL_PROXY="$VM_EGRESS_PROXY"
export http_proxy="$VM_EGRESS_PROXY"
export https_proxy="$VM_EGRESS_PROXY"
export all_proxy="$VM_EGRESS_PROXY"
export NO_PROXY="\${NO_PROXY:-localhost,127.0.0.1,::1}"
export no_proxy="\${no_proxy:-localhost,127.0.0.1,::1}"
EOF
}

# --- 檔案安裝 ---------------------------------------------------------------
install_vm_files() {
  # sidecar 設定（restore 與 hook 腳本在 VM 上自包含讀取；600）
  local sidecar
  sidecar="$(cat <<EOF
# 由 install-vm.sh 自 config 產生（muse-bot-deploy）；改設定請改 config.env 後重跑
VM_TAILCAT_REGION=${VM_TAILCAT_REGION:-}
VM_EGRESS_PROXY=${VM_EGRESS_PROXY:-}
VM_ORCA_PORT=${VM_ORCA_PORT:-6768}
VM_TAILCAT_SSH_MODE=${VM_TAILCAT_SSH_MODE:-no-auth-ssh}
TAILCAT_VERSION=${TAILCAT_VERSION:-0.8.0}
TAILCAT_TARBALL_SHA256=${TAILCAT_TARBALL_SHA256:-}
TAILCAT_API_ASSET_TARBALL=${TAILCAT_API_ASSET_TARBALL:-}
TAILCAT_API_ASSET_CHECKSUMS=${TAILCAT_API_ASSET_CHECKSUMS:-}
EOF
)"
  install_content "$TC_DIR/vm-deploy.env" "$sidecar" 600

  local restore_content
  if [ -f "$TC_DIR/install-or-restore.sh" ] && [ "$UPDATE_RESTORE" != "1" ] && [ "$DRY_RUN" != "1" ]; then
    mb_log "既有 install-or-restore.sh 保留不覆蓋（需要更新請加 --update-restore）"
  else
    restore_content="$(cat "$SCRIPT_DIR/vm/install-or-restore.sh")"
    install_content "$TC_DIR/install-or-restore.sh" "$restore_content" 755
  fi

  local proxy_exports proxy_envs
  proxy_exports="$(proxy_export_lines)"
  proxy_envs="$(proxy_env_lines)"

  local run_orca run_ssh
  run_orca="$(cat <<EOF
#!/usr/bin/env bash
# 由 install-vm.sh 產生（muse-bot-deploy）：tailcat 伺服器，露出 Orca 埠 $VM_ORCA_PORT。
# 金鑰 orca 讓位址跨重啟穩定；位址自動寫入 orca.addr。不用 --verbose（日誌會印 proxy 憑證）。
set -u
cd "$TC_DIR" || exit 1
$proxy_exports
export TAILCAT_ADDR_FILE="\${TAILCAT_ADDR_FILE:-$TC_DIR/orca.addr}"
exec ./tailcat --key=orca serve $VM_ORCA_PORT
EOF
)"
  install_content "$TC_DIR/run-orca.sh" "$run_orca" 755

  run_ssh="$(cat <<EOF
#!/usr/bin/env bash
# 由 install-vm.sh 產生（muse-bot-deploy）：tailcat SSH 伺服器（模式 $VM_TAILCAT_SSH_MODE）。
# no-auth-ssh 時位址即憑證（等同 root shell），只可私下傳遞；ssh 模式需金鑰認證。
set -u
cd "$TC_DIR" || exit 1
$proxy_exports
export TAILCAT_ADDR_FILE="\${TAILCAT_ADDR_FILE:-$TC_DIR/ssh.addr}"
exec ./tailcat --key=ssh serve $VM_TAILCAT_SSH_MODE
EOF
)"
  install_content "$TC_DIR/run-ssh.sh" "$run_ssh" 755

  local unit_orca unit_ssh
  unit_orca="$(cat <<EOF
[Unit]
Description=tailcat server for Orca (port $VM_ORCA_PORT via DERP relay)
StartLimitIntervalSec=600
StartLimitBurst=5
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Group=root
Environment=HOME=$VM_HOME
$proxy_envs
Environment=TAILCAT_ADDR_FILE=$TC_DIR/orca.addr
WorkingDirectory=$TC_DIR
ExecStart=$TC_DIR/run-orca.sh
Restart=always
RestartSec=10
KillMode=control-group
TimeoutStopSec=30

[Install]
WantedBy=default.target
EOF
)"
  install_content "$TC_DIR/tailcat-orca.service" "$unit_orca" 644

  unit_ssh="$(cat <<EOF
[Unit]
Description=tailcat SSH server ($VM_TAILCAT_SSH_MODE via DERP relay)
StartLimitIntervalSec=600
StartLimitBurst=5
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Group=root
Environment=HOME=$VM_HOME
$proxy_envs
Environment=TAILCAT_ADDR_FILE=$TC_DIR/ssh.addr
WorkingDirectory=$TC_DIR
ExecStart=$TC_DIR/run-ssh.sh
Restart=always
RestartSec=10
KillMode=control-group
TimeoutStopSec=30

[Install]
WantedBy=default.target
EOF
)"
  install_content "$TC_DIR/tailcat-ssh.service" "$unit_ssh" 644

  # hook-guard（canonical 放在家目錄，/etc 是安裝目標，與 tailcat units 同慣例）
  local guard_content
  guard_content="$(cat "$SCRIPT_DIR/vm/hook-guard.sh")"
  install_content "$TC_DIR/hook-guard.sh" "$guard_content" 755

  local unit_guard unit_guard_timer
  unit_guard="$(cat <<EOF
[Unit]
Description=tailcat-health hook guard (re-enable the runtime hook if it was disabled)
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $TC_DIR/hook-guard.sh
EOF
)"
  install_content "$TC_DIR/tailcat-hook-guard.service" "$unit_guard" 644

  unit_guard_timer="$(cat <<EOF
[Unit]
Description=Run tailcat-health hook guard every 15 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
AccuracySec=1min
Unit=tailcat-hook-guard.service

[Install]
WantedBy=timers.target
EOF
)"
  install_content "$TC_DIR/tailcat-hook-guard.timer" "$unit_guard_timer" 644

}

install_units_to_etc() {
  local name
  for name in tailcat-orca.service tailcat-ssh.service tailcat-hook-guard.service tailcat-hook-guard.timer; do
    if [ "$DRY_RUN" = "1" ]; then
      printf '[dry-run] cp %s /etc/systemd/system/\n' "$TC_DIR/$name"
    elif [ -f "$TC_DIR/$name" ]; then
      cp "$TC_DIR/$name" "/etc/systemd/system/$name"
    fi
  done
}

# --- runtime hook 自檢 ---------------------------------------------------------
# 這台 VM 沒有 OS cron；自檢的實體是 runtime 托管的 hook（定義與腳本都在
# ~/hooks/ 持久區，VM 重建後 home 還在、hook 就還在）。
install_hook() {
  mb_log "確保 runtime hook 自檢（定義：$HOOK_DEF）…"
  local hook_content
  hook_content="$(cat "$SCRIPT_DIR/vm/tailcat-health.sh")"
  install_content "$HOOK_SCRIPT" "$hook_content" 755
  command -v python3 >/dev/null 2>&1 || { mb_warn "找不到 python3，略過 hook 定義修補（腳本已安裝）"; return 0; }
  local enabled="true"
  [ "$NO_START" = "1" ] && enabled="false"
  local rc=0
  python3 "$SCRIPT_DIR/lib/hook_patch.py" --file "$HOOK_DEF" --script-path "$HOOK_SCRIPT_PATH" \
    --poll-secs "$VM_HOOK_POLL_SECS" --enabled "$enabled" \
    --prompt-file "$SCRIPT_DIR/lib/hook_prompt.txt" --check || rc=$?
  if [ "$rc" = "1" ]; then
    mb_die "hook 定義檢查失敗（見上）；拒絕覆蓋陌生的定義檔"
  fi
  if [ "$rc" = "0" ]; then
    mb_ok "hook 定義已存在且符合期望，略過"
    return 0
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] 備份後修補 hook 定義（enabled=%s、poll_interval_secs=%s、script_path=%s）\n' \
      "$enabled" "$VM_HOOK_POLL_SECS" "$HOOK_SCRIPT_PATH"
    return 0
  fi
  if [ -f "$HOOK_DEF" ]; then
    cp -a "$HOOK_DEF" "$HOOK_DEF.bak-$(date +%Y%m%d%H%M%S)-muse-bot-deploy"
  fi
  python3 "$SCRIPT_DIR/lib/hook_patch.py" --file "$HOOK_DEF" --script-path "$HOOK_SCRIPT_PATH" \
    --poll-secs "$VM_HOOK_POLL_SECS" --enabled "$enabled" \
    --prompt-file "$SCRIPT_DIR/lib/hook_prompt.txt" \
    || mb_die "hook 定義修補失敗（原檔已備份）"
  mb_ok "hook 定義已就緒（runtime 會在持久區排程執行，無需 OS cron/timer）"
}

# --- Orca 配對位址修正（可選，ENABLE_ORCA=true 才做）----------------------------
fix_orca_pairing_address() {
  if [ "$ENABLE_ORCA" != "true" ]; then
    mb_log "略過 Orca 配對位址修正（ENABLE_ORCA 未開啟；需要時在 config 設 true）"
    return 0
  fi
  [ "$SKIP_PAIRING_ADDR" = "1" ] && { mb_log "略過 Orca 配對位址修正（--skip-orca-pairing-address）"; return 0; }
  local run_sh="$ORCA_DIR/run.sh"
  [ -f "$run_sh" ] || { mb_log "找不到 $run_sh，略過配對位址修正"; return 0; }
  grep -q -- '--pairing-address' "$run_sh" || { mb_log "run.sh 沒有 --pairing-address，略過"; return 0; }
  local current target=""
  current="$(grep -oE -- '--pairing-address[= ][^[:space:]"]+' "$run_sh" | head -n 1 | sed -E 's/^--pairing-address[= ]//' || true)"
  target="${VM_PAIRING_ADDRESS:-}"
  if [ -z "$target" ] && command -v tailscale >/dev/null 2>&1; then
    target="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  fi
  if [ -z "$target" ]; then
    if [ -n "$current" ]; then
      mb_log "配對位址推導不到（config 未填、無 tailscale），保留 run.sh 現有值（不印出）"
    else
      mb_warn "配對位址推導不到且 run.sh 無現有值，這一步略過；請在 config 填 VM_PAIRING_ADDRESS"
    fi
    return 0
  fi
  case "$target" in
    *[!0-9A-Za-z.:_-]*|"") mb_warn "VM_PAIRING_ADDRESS 不是合法主機/IP 形式（$target），略過修正"; return 0 ;;
  esac
  if [ "$target" = "$current" ]; then
    mb_ok "Orca --pairing-address 已正確，略過"
    return 0
  fi
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] 備份後把 %s 的 --pairing-address 改為 config 推導值（不印舊值）\n' "$run_sh"
    return 0
  fi
  command -v python3 >/dev/null 2>&1 || { mb_warn "找不到 python3，略過配對位址修正"; return 0; }
  cp -a "$run_sh" "$run_sh.bak-$(date +%Y%m%d%H%M%S)-muse-bot-deploy"
  python3 - "$run_sh" "$target" <<'PYEOF'
import re, sys
path, target = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read()
new_text, n = re.subn(r"(--pairing-address[=\s]+)[^ \t\"']+", r"\g<1>" + target, text, count=1)
if n != 1:
    print("pairing-address rewrite found no match", file=sys.stderr)
    sys.exit(1)
open(path, "w", encoding="utf-8").write(new_text)
PYEOF
  mb_ok "Orca --pairing-address 已更新（舊檔已備份）"
  if [ "$RESTART_ORCA" = "1" ]; then
    mb_run systemctl restart "$VM_ORCA_SERVICE"
  else
    mb_log "提醒：配對位址要重啟 Orca 服務才生效（預設不自動重啟；需要時加 --restart-orca 重跑或手動 systemctl restart $VM_ORCA_SERVICE）"
  fi
}

emit_pairing() {
  [ "$EMIT_PAIRING" = "1" ] || return 0
  if [ "$ENABLE_ORCA" != "true" ]; then
    mb_warn "--emit-pairing 已給但 ENABLE_ORCA 未開啟，略過（配對功能預設關閉）"
    return 0
  fi
  [ -d "$ORCA_DIR" ] || { mb_warn "找不到 $ORCA_DIR，略過 --emit-pairing"; return 0; }
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] 從 %s 服務 journal 撈最新 Pairing URL 寫入 %s（600，不印出）\n' "$VM_ORCA_SERVICE" "$ORCA_DIR/pairing.txt"
    return 0
  fi
  local url=""
  url="$(journalctl -u "$VM_ORCA_SERVICE" --no-pager -n 1000 2>/dev/null | grep -o 'orca://pair?[^ ]*' | tail -n 1 || true)"
  case "$url" in
    orca://pair?*) : ;;
    *) mb_warn "journal 裡沒有可辨識的 Pairing URL，略過（先確認 Orca 服務在跑）"; return 0 ;;
  esac
  local tmp_f
  tmp_f="$(mktemp "$ORCA_DIR/.pairing.XXXXXX")"
  printf '%s\n' "$url" > "$tmp_f"
  chmod 600 "$tmp_f"
  mv "$tmp_f" "$ORCA_DIR/pairing.txt"
  mb_ok "最新配對 URL 已寫入 $ORCA_DIR/pairing.txt（600，未印出）"
}

main() {
  mb_log "VM 端安裝開始（VM_HOME：$VM_HOME，dry-run：$DRY_RUN）"
  if [ "$DRY_RUN" != "1" ]; then
    mkdir -p "$TC_DIR" "$KEYS_DIR"
  fi
  install_vm_files
  install_units_to_etc
  install_hook
  if [ "$NO_START" = "1" ]; then
    mb_log "--no-start：只裝檔案，不啟動服務（hook 定義以停用狀態寫入）"
  else
    mb_run systemctl daemon-reload
    if [ "$DRY_RUN" = "1" ]; then
      printf '[dry-run] %s/install-or-restore.sh（binary/金鑰/啟動/驗證一條龍）\n' "$TC_DIR"
    else
      "$TC_DIR/install-or-restore.sh" || mb_warn "install-or-restore.sh 回傳非零，見 $TC_DIR/restore.log"
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    # hook-guard timer：hook 被停用時自動把 enabled 拉回 true（見 script 頭）
    mb_run systemctl enable --now tailcat-hook-guard.timer
  fi
  fix_orca_pairing_address
  emit_pairing
  if [ "$DRY_RUN" != "1" ]; then
    mb_log "位址檔（憑證，只列名稱與權限）："
    local f
    for f in "$TC_DIR/orca.addr" "$TC_DIR/ssh.addr"; do
      if [ -e "$f" ]; then stat -c '  %a %n' "$f" 2>/dev/null || true; else mb_warn "缺少 $f"; fi
    done
  fi
  mb_ok "VM 端安裝完成。驗證：./doctor.sh --side vm；host 端的取得配對位址方式見 README"
}

main "$@"

