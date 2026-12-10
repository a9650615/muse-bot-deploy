#!/usr/bin/env bash
# run-tests — muse-bot-deploy 回歸測試（fixture 環境，不碰真實系統）
#
# 全部在 mktemp 目錄裡用假設定與 stub 指令跑：
#   - bash -n 語法檢查
#   - rewrite_pairing：endpoint 改寫、其他欄位保留
#   - team_edit：新增 bot/房間、重跑冪等、--check 行為、remove
#   - port picker：跳過被占用埠、沿用狀態檔
#   - install-host --dry-run：exit 0 且 fixture 樹零寫入、stub 無異動呼叫
#   - install-vm --dry-run：exit 0 且 VM_HOME 零寫入
#   - setup.sh：VM／host 判斷、判斷不明與缺值停下、權限偵測（fixture 覆寫探測根目錄）
#   - doctor --side auto：與 setup.sh 同一 fixture 判斷相同（共用 lib/detect.sh）
#   - uninstall-host 未加 --yes：只印計畫 exit 2
#   - secret-scan：repo 本身乾淨
# 任何一項失敗 exit 1。執行：bash tests/run-tests.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
PASS_N=0
FAIL_N=0
PORT_PID=""

cleanup() {
  [ -n "$PORT_PID" ] && kill "$PORT_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

t_pass() { PASS_N=$((PASS_N + 1)); printf '  [PASS] %s\n' "$1"; }
t_fail() { FAIL_N=$((FAIL_N + 1)); printf '  [FAIL] %s\n' "$1"; }
assert_eq() { # assert_eq <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then t_pass "$1"; else t_fail "$1（要='$2' 實際='$3'）"; fi
}
assert_contains() { # assert_contains <desc> <file> <pattern>
  if grep -qF -- "$3" "$2" 2>/dev/null; then t_pass "$1"; else t_fail "$1（找不到：$3）"; fi
}
assert_not_contains() {
  if grep -qF -- "$3" "$2" 2>/dev/null; then t_fail "$1（不該出現：$3）"; else t_pass "$1"; fi
}

printf '== T1 bash -n ==\n'
for f in "$ROOT/setup.sh" "$ROOT/install-host.sh" "$ROOT/uninstall-host.sh" "$ROOT/install-vm.sh" \
         "$ROOT/uninstall-vm.sh" "$ROOT/doctor.sh" "$ROOT/lib/common.sh" "$ROOT/lib/detect.sh" \
         "$ROOT/lib/forward-watchdog.sh" "$ROOT/vm/hook-guard.sh" \
         "$ROOT/vm/install-or-restore.sh" "$ROOT/vm/tailcat-health.sh" \
         "$ROOT/tools/secret-scan.sh" "$ROOT/tests/run-tests.sh"; do
  if bash -n "$f" 2>/dev/null; then t_pass "語法 OK: ${f##*/}"; else t_fail "語法錯誤: $f"; fi
done

# --- fixture 準備 -------------------------------------------------------------
FIX="$TMP/fixture"
mkdir -p "$FIX/creds" "$FIX/systemd-user" "$FIX/home/.config/openmausbot" "$FIX/stubbin" "$FIX/vmhome/orca"
chmod 700 "$FIX/creds"
printf 'tc-fixture-addr\n' > "$FIX/creds/orca.addr"
printf 'tc-fixture-addr\n' > "$FIX/creds/ssh.addr"
chmod 600 "$FIX/creds/orca.addr" "$FIX/creds/ssh.addr"

python3 - "$FIX/creds/pairing-code" <<'PYEOF'
import base64, json, sys
payload = {
    "deviceToken": "fixture-device-token",
    "endpoint": "ws://192.0.2.10:6768",
    "hostDescriptor": {"os": "fixture"},
    "pairedDeviceId": "fixture-device-id",
    "publicKeyB64": "Zml4dHVyZQ==",
    "scope": "runtime",
    "v": 1,
}
code = base64.urlsafe_b64encode(json.dumps(payload, separators=(",", ":")).encode()).decode().rstrip("=")
open(sys.argv[1], "w").write(f"orca://pair?code={code}\n")
PYEOF
chmod 600 "$FIX/creds/pairing-code"

cat > "$FIX/team.yaml" <<'YEOF'
version: 1
teams: []
bots:
  - name: fixtureadmin
    model: fixture/model
    effort: low
    approval: ask
    computer: off
rooms:
  - name: RoomA
    members: [fixtureadmin]
  - name: RoomB
    members:
      - fixtureadmin
YEOF

cat > "$FIX/stubbin/orca" <<'SEOF'
#!/usr/bin/env bash
printf 'orca %s\n' "$*" >> "$STUB_LOG"
case "${1:-} ${2:-}" in
  "environment list") exit 0 ;;
  "environment show") exit 0 ;;
  "environment add") exit 0 ;;
  *) exit 0 ;;
esac
SEOF

cat > "$FIX/stubbin/openmausbot" <<'SEOF'
#!/usr/bin/env bash
printf 'openmausbot %s\n' "$*" >> "$STUB_LOG"
case "${1:-} ${2:-}" in
  "token list") exit 0 ;;
  "token create") exit 0 ;;
  "token revoke") exit 0 ;;
  "team apply") printf 'plan: no-op (stub)\n'; exit 0 ;;
  bots) exit 0 ;;
  whoami) exit 0 ;;
  *) exit 0 ;;
esac
SEOF

cat > "$FIX/stubbin/tailscale" <<'SEOF'
#!/usr/bin/env bash
printf 'tailscale %s\n' "$*" >> "$STUB_LOG"
case "${1:-} ${2:-}" in
  "debug prefs") printf '{"OperatorUser":"fixtureowner","RunSSH":true}\n'; exit 0 ;;
  *) exit 0 ;;
esac
SEOF
chmod +x "$FIX/stubbin/orca" "$FIX/stubbin/openmausbot" "$FIX/stubbin/tailscale"
export STUB_LOG="$FIX/stub.log"
: > "$STUB_LOG"

cat > "$FIX/vmhome/orca/run.sh" <<'REOF'
#!/usr/bin/env bash
exec app serve --port 6768 --pairing-address 192.0.2.99
REOF

cat > "$FIX/config.env" <<CEOF
ENABLE_ORCA=true
VM_NAME=fixtureenv
VM_ORCA_PORT=6768
LOCAL_FORWARD_PORT=
LOCAL_FORWARD_PORT_BASE=18080
TAILCAT_BIN=/bin/true
ORCA_BIN=$FIX/stubbin/orca
MAUS_BIN=$FIX/stubbin/openmausbot
TAILSCALE_BIN=$FIX/stubbin/tailscale
CREDS_DIR=$FIX/creds
SYSTEMD_USER_DIR=$FIX/systemd-user
SERVICE_USER=fixtureuser
SERVICE_USER_HOME=$FIX/home
OWNER_USER=fixtureowner
MAUS_TEAM_FILE=$FIX/team.yaml
MAUS_BOT_NAME=fixturebot
MAUS_TOKEN_LABEL=fixturebot-token
MAUS_TOKEN_EXPIRES=90d
MAUS_ROOMS=RoomA,RoomB
MAUS_BOT_MODEL=fixture/model
VM_USER=fixturevm
VM_HOME=$FIX/vmhome
VM_EGRESS_PROXY=
VM_PAIRING_ADDRESS=192.0.2.20
CEOF

printf '== T2 rewrite_pairing ==\n'
python3 "$ROOT/lib/rewrite_pairing.py" "$FIX/creds/pairing-code" "ws://127.0.0.1:18080" "$TMP/rewritten.txt"
assert_eq "改寫後檔案存在" "yes" "$([ -s "$TMP/rewritten.txt" ] && echo yes || echo no)"
rewrite_result="$(python3 - "$TMP/rewritten.txt" <<'PYEOF'
import base64, json, sys, urllib.parse
text = open(sys.argv[1]).read().strip()
code = urllib.parse.parse_qs(urllib.parse.urlparse(text).query)["code"][0]
code += "=" * (-len(code) % 4)
d = json.loads(base64.urlsafe_b64decode(code))
print(d["endpoint"])
PYEOF
)"
assert_eq "endpoint 改寫正確" "ws://127.0.0.1:18080" "$rewrite_result"
rewrite_fields="$(python3 - "$TMP/rewritten.txt" <<'PYEOF'
import base64, json, sys, urllib.parse
text = open(sys.argv[1]).read().strip()
code = urllib.parse.parse_qs(urllib.parse.urlparse(text).query)["code"][0]
code += "=" * (-len(code) % 4)
d = json.loads(base64.urlsafe_b64decode(code))
print(d["deviceToken"] + "|" + d["scope"] + "|" + d["pairedDeviceId"])
PYEOF
)"
assert_eq "其他欄位原值保留" "fixture-device-token|runtime|fixture-device-id" "$rewrite_fields"

printf '== T3 team_edit ==\n'
cp "$FIX/team.yaml" "$TMP/team-before.yaml"
python3 "$ROOT/lib/team_edit.py" --file "$FIX/team.yaml" --bot-name fixturebot \
  --rooms RoomA,RoomB --model fixture/model --soul-file "$ROOT/lib/bot_soul.txt" \
  --effort low --approval ask --computer off --check >/dev/null 2>&1
assert_eq "--check 未套用時 rc=3" "3" "$?"
if cmp -s "$FIX/team.yaml" "$TMP/team-before.yaml"; then t_pass "--check 不寫檔"; else t_fail "--check 寫了檔"; fi
python3 "$ROOT/lib/team_edit.py" --file "$FIX/team.yaml" --bot-name fixturebot \
  --rooms RoomA,RoomB --model fixture/model --soul-file "$ROOT/lib/bot_soul.txt" \
  --effort low --approval ask --computer off >/dev/null
assert_eq "edit rc=0" "0" "$?"
assert_contains "bot 區塊已新增" "$FIX/team.yaml" "- name: fixturebot"
assert_contains "RoomA flow 名單含 bot" "$FIX/team.yaml" "members: [fixtureadmin, fixturebot]"
assert_contains "RoomB block 名單含 bot" "$FIX/team.yaml" "- fixturebot"
python3 "$ROOT/lib/team_edit.py" --file "$FIX/team.yaml" --bot-name fixturebot \
  --rooms RoomA,RoomB --model fixture/model --soul-file "$ROOT/lib/bot_soul.txt" --check >/dev/null 2>&1
assert_eq "重跑 --check 冪等 rc=0" "0" "$?"
cp "$FIX/team.yaml" "$TMP/team-after-add.yaml"
python3 "$ROOT/lib/team_edit.py" --file "$FIX/team.yaml" --bot-name fixturebot \
  --rooms RoomA,RoomB --model fixture/model --soul-file "$ROOT/lib/bot_soul.txt" >/dev/null
if cmp -s "$FIX/team.yaml" "$TMP/team-after-add.yaml"; then t_pass "重跑 edit 零變更"; else t_fail "重跑 edit 改了檔案"; fi
python3 "$ROOT/lib/team_edit.py" --file "$FIX/team.yaml" --bot-name fixturebot --remove >/dev/null
assert_not_contains "remove 後 bot 區塊消失" "$FIX/team.yaml" "name: fixturebot"
assert_not_contains "remove 後房間名單無 bot" "$FIX/team.yaml" "fixturebot"

printf '== T4 port picker ==\n'
python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1",18799)); s.listen(1); time.sleep(60)' &
PORT_PID=$!
sleep 1
picked="$(bash -c '. "$1/lib/common.sh"; LOCAL_FORWARD_PORT_BASE=18799; LOCAL_FORWARD_PORT=""; mb_pick_port "$2"' _ "$ROOT" "$TMP/no-state")"
kill "$PORT_PID" 2>/dev/null
PORT_PID=""
if [ -n "$picked" ] && [ "$picked" != "18799" ]; then t_pass "占用埠被跳過（picked=$picked）"; else t_fail "占用埠沒被跳過（picked=$picked）"; fi
printf '18801\n' > "$TMP/state-port"
picked2="$(bash -c '. "$1/lib/common.sh"; LOCAL_FORWARD_PORT_BASE=18799; LOCAL_FORWARD_PORT=""; mb_pick_port "$2"' _ "$ROOT" "$TMP/state-port")"
assert_eq "狀態檔埠沿用" "18801" "$picked2"

printf '== T5 install-host --dry-run ==\n'
cp "$FIX/team.yaml" "$TMP/team-t5-before.yaml"
find "$FIX" -type f ! -path '*/stub.log' | sort > "$TMP/files-before.txt"
: > "$STUB_LOG"
bash "$ROOT/install-host.sh" --config "$FIX/config.env" --dry-run > "$TMP/t5.out" 2>&1
assert_eq "dry-run rc=0" "0" "$?"
assert_contains "輸出含 dry-run 計畫" "$TMP/t5.out" "[dry-run]"
assert_contains "輸出提到 forward" "$TMP/t5.out" "forward"
assert_contains "ENABLE_ORCA=true 時計畫配對" "$TMP/t5.out" "environment add"
assert_not_contains "stub 未被要求真發 token" "$STUB_LOG" "token create"
assert_not_contains "stub 未被要求真套用 team" "$STUB_LOG" "team apply"
find "$FIX" -type f ! -path '*/stub.log' | sort > "$TMP/files-after.txt"
if cmp -s "$TMP/files-before.txt" "$TMP/files-after.txt" && cmp -s "$FIX/team.yaml" "$TMP/team-t5-before.yaml"; then
  t_pass "fixture 樹零寫入"
else
  t_fail "dry-run 寫入了 fixture"
fi

printf '== T5b host dry-run（ENABLE_ORCA 關閉） ==\n'
ENABLE_ORCA=false bash "$ROOT/install-host.sh" --config "$FIX/config.env" --dry-run > "$TMP/t5b.out" 2>&1
assert_eq "預設關閉 Orca 時 rc=0" "0" "$?"
assert_contains "輸出提到 ENABLE_ORCA 未開啟" "$TMP/t5b.out" "ENABLE_ORCA 未開啟"
assert_not_contains "未計畫新增 Orca 環境" "$TMP/t5b.out" "environment add"

printf '== T6 install-vm --dry-run ==\n'
find "$FIX/vmhome" -type f | sort > "$TMP/vm-before.txt"
bash "$ROOT/install-vm.sh" --config "$FIX/config.env" --dry-run > "$TMP/t6.out" 2>&1
assert_eq "vm dry-run rc=0" "0" "$?"
assert_contains "輸出提到 hook 定義" "$TMP/t6.out" "tailcat-health.json"
assert_not_contains "不再安裝 systemd timer" "$TMP/t6.out" "tailcat-ensure.timer"
assert_contains "輸出提到配對位址修正" "$TMP/t6.out" "pairing-address"
find "$FIX/vmhome" -type f | sort > "$TMP/vm-after.txt"
if cmp -s "$TMP/vm-before.txt" "$TMP/vm-after.txt"; then t_pass "VM_HOME 零寫入"; else t_fail "vm dry-run 寫入了 VM_HOME"; fi
assert_contains "run.sh 未被改" "$FIX/vmhome/orca/run.sh" "192.0.2.99"

printf '== T6b install-vm dry-run（ENABLE_ORCA 關閉） ==\n'
ENABLE_ORCA=false bash "$ROOT/install-vm.sh" --config "$FIX/config.env" --dry-run > "$TMP/t6b.out" 2>&1
assert_eq "vm 預設關閉 Orca 時 rc=0" "0" "$?"
assert_contains "輸出提到略過配對位址修正" "$TMP/t6b.out" "略過 Orca 配對位址修正"

printf '== T7 uninstall-host 未加 --yes ==\n'
: > "$STUB_LOG"
bash "$ROOT/uninstall-host.sh" --config "$FIX/config.env" > "$TMP/t7.out" 2>&1
assert_eq "未加 --yes rc=2" "2" "$?"
assert_not_contains "未呼叫 orca 環境移除" "$STUB_LOG" "environment rm"

printf '== T9 hook_patch ==\n'
hook_ast="$(python3 - "$ROOT/lib/hook_patch.py" <<'PYEOF'
import ast, sys
ast.parse(open(sys.argv[1], encoding="utf-8").read())
print("AST_OK")
PYEOF
)"
assert_eq "hook_patch 語法 OK" "AST_OK" "$hook_ast"
HOOKF="$TMP/tailcat-health.json"
HP="$ROOT/lib/hook_patch.py"
# shellcheck disable=SC2088 # runtime script_path 的字面值，刻意不展開
HOOK_PATH="~/hooks/scripts/tailcat-health.sh"
python3 "$HP" --file "$HOOKF" --script-path "$HOOK_PATH" \
  --poll-secs 900 --enabled true --prompt-file "$ROOT/lib/hook_prompt.txt" --check >/dev/null 2>&1
assert_eq "定義不存在時 --check rc=3" "3" "$?"
python3 "$HP" --file "$HOOKF" --script-path "$HOOK_PATH" \
  --poll-secs 900 --enabled true --prompt-file "$ROOT/lib/hook_prompt.txt" >/dev/null
assert_eq "建立定義 rc=0" "0" "$?"
assert_contains "定義含 id" "$HOOKF" '"id": "tailcat-health"'
assert_contains "定義 enabled" "$HOOKF" '"enabled": true'
python3 "$HP" --file "$HOOKF" --script-path "$HOOK_PATH" \
  --poll-secs 900 --enabled true --prompt-file "$ROOT/lib/hook_prompt.txt" --check >/dev/null 2>&1
assert_eq "重跑 --check 冪等 rc=0" "0" "$?"
created1="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["created_at_ms"])' "$HOOKF")"
python3 - "$HOOKF" <<'PYEOF'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["prompt"] = "custom-prompt"
d["poll_interval_secs"] = 300
d["enabled"] = False
json.dump(d, open(p, "w", encoding="utf-8"), indent=2)
PYEOF
python3 "$HP" --file "$HOOKF" --script-path "$HOOK_PATH" \
  --poll-secs 900 --enabled true --prompt-file "$ROOT/lib/hook_prompt.txt" >/dev/null
assert_contains "自訂 prompt 保留" "$HOOKF" "custom-prompt"
assert_contains "poll 已修補回 900" "$HOOKF" '"poll_interval_secs": 900'
created2="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["created_at_ms"])' "$HOOKF")"
assert_eq "created_at_ms 保留" "$created1" "$created2"
python3 "$HP" --file "$HOOKF" --script-path "$HOOK_PATH" --remove --check >/dev/null 2>&1
assert_eq "remove --check rc=3" "3" "$?"
python3 "$HP" --file "$HOOKF" --script-path "$HOOK_PATH" --remove >/dev/null
assert_eq "remove 後檔案不存在" "no" "$([ -e "$HOOKF" ] && echo yes || echo no)"
python3 "$HP" --file "$HOOKF" --script-path "$HOOK_PATH" --remove >/dev/null 2>&1
assert_eq "remove 重跑 rc=0" "0" "$?"

printf '== T10 doctor hook 與 Orca 可選 ==\n'
VD="$FIX/vmdoctor"
mkdir -p "$VD/tailcat" "$VD/.config/tailcat/keys" "$VD/hooks/definitions" \
         "$VD/hooks/scripts" "$VD/hooks/logs" "$VD/hooks/runtime/poll-schedule"
printf '#!/usr/bin/env bash\nexit 0\n' > "$VD/hooks/scripts/tailcat-health.sh"
chmod +x "$VD/hooks/scripts/tailcat-health.sh"
printf '{}\n' > "$VD/hooks/runtime/poll-schedule/tailcat-health.json"
python3 - "$VD/hooks/definitions/tailcat-health.json" <<'PYEOF'
import json, sys
d = {
    "version": 1,
    "id": "tailcat-health",
    "enabled": True,
    "script_path": "~/hooks/scripts/tailcat-health.sh",
    "poll_interval_secs": 900,
    "script_timeout_secs": 600,
}
json.dump(d, open(sys.argv[1], "w", encoding="utf-8"), indent=2)
PYEOF
python3 - "$VD/hooks/logs/tailcat-health.jsonl" <<'PYEOF'
import json, sys, time
row = {"dry_run": False, "outcome": "silent", "finished_at_ms": int(time.time() * 1000) - 60000}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(row) + "\n")
PYEOF
cat > "$FIX/vmdoctor.env" <<VEOF
VM_HOME=$VD
VM_HOOK_POLL_SECS=900
ENABLE_ORCA=false
VEOF
bash "$ROOT/doctor.sh" --config "$FIX/vmdoctor.env" --side vm --quick > "$TMP/t10.out" 2>&1
assert_contains "doctor hook 定義 PASS" "$TMP/t10.out" "[PASS] hook 定義存在"
assert_contains "doctor hook 最近 silent PASS" "$TMP/t10.out" "[PASS] 最近一次 hook 執行 silent healthy"
assert_contains "doctor Orca 埠 SKIP" "$TMP/t10.out" "[SKIP] Orca 埠"
python3 - "$VD/hooks/logs/tailcat-health.jsonl" <<'PYEOF'
import json, sys, time
row = {"dry_run": False, "outcome": "wake", "finished_at_ms": int(time.time() * 1000) - 60000}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(row) + "\n")
PYEOF
bash "$ROOT/doctor.sh" --config "$FIX/vmdoctor.env" --side vm --quick > "$TMP/t10w.out" 2>&1
assert_contains "doctor hook wake FAIL" "$TMP/t10w.out" "[FAIL] 最近一次 hook 執行 outcome=wake"
ENABLE_ORCA=false bash "$ROOT/doctor.sh" --config "$FIX/config.env" --side host --quick > "$TMP/t10h.out" 2>&1
assert_contains "doctor host Orca 環境 SKIP" "$TMP/t10h.out" "Orca 環境 'fixtureenv' 檢查略過"

printf '== T12 setup.sh 判斷 VM + 探測（無 config） ==\n'
DETFIX="$TMP/detect"
mkdir -p "$DETFIX/home" "$DETFIX/homeroot/vmhome/hooks/definitions" \
         "$DETFIX/homeroot/vmhome/tailcat" "$DETFIX/homeroot/vmhome/orca" \
         "$DETFIX/opt-hatch" "$DETFIX/cell" "$DETFIX/systemd-system" \
         "$DETFIX/systemd-user-empty" "$DETFIX/empty-homeroot" "$DETFIX/empty-sysd" \
         "$DETFIX/hosthome/.config/systemd/user" "$DETFIX/hosthome/.config/openmausbot" \
         "$DETFIX/stubbin"
touch "$DETFIX/cell/runtime-cell.kdl"
touch "$DETFIX/systemd-system/orca.service" "$DETFIX/systemd-system/tailcat-orca.service"
touch "$DETFIX/hosthome/.config/systemd/user/muse-server-forward.service"
printf 'version: 1\n' > "$DETFIX/hosthome/.config/openmausbot/team.yaml"
printf '#!/usr/bin/env bash\nexec app serve --port 6768\n' > "$DETFIX/homeroot/vmhome/orca/run.sh"
printf '[Service]\nEnvironment=HTTP_PROXY=http://proxy.invalid:3128\n' > "$DETFIX/homeroot/vmhome/tailcat/tailcat-orca.service"
cat > "$DETFIX/stubbin/systemctl" <<'SEOF'
#!/usr/bin/env bash
if [ "${1:-}" = "cat" ] && [ -f "${MB_DETECT_SYSTEMD_SYSTEM_DIR:-/etc/systemd/system}/${2:-}" ]; then exit 0; fi
exit 1
SEOF
cat > "$DETFIX/stubbin/tailscale" <<'SEOF'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" = "ip -4" ] && [ -n "${STUB_TAILSCALE_IP:-}" ]; then printf '%s\n' "$STUB_TAILSCALE_IP"; fi
exit 0
SEOF
cat > "$DETFIX/stubbin/fake-sudo" <<'SEOF'
#!/usr/bin/env bash
exit 1
SEOF
chmod +x "$DETFIX/stubbin/systemctl" "$DETFIX/stubbin/tailscale" "$DETFIX/stubbin/fake-sudo"
DETPATH="$DETFIX/stubbin:/usr/bin:/bin"
bash "$ROOT/setup.sh" --help >/dev/null 2>&1
assert_eq "setup.sh --help rc=0" "0" "$?"
find "$DETFIX/homeroot/vmhome" -type f | sort > "$TMP/det-vm-before.txt"
env HOME="$DETFIX/home" PATH="$DETPATH" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/cell/runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/systemd-system" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/systemd-user-empty" \
  bash "$ROOT/setup.sh" --config "$TMP/no-such-config.env" --dry-run > "$TMP/t12.out" 2>&1
assert_eq "VM 判斷 dry-run rc=0" "0" "$?"
assert_contains "判斷為 VM 端" "$TMP/t12.out" "[setup] 判斷：VM 端"
assert_contains "VM 訊號列出" "$TMP/t12.out" "hatch-runtime-dir"
assert_contains "VM_HOME 探測值" "$TMP/t12.out" "VM_HOME=$DETFIX/homeroot/vmhome（探測）"
assert_contains "proxy 只標示不印值" "$TMP/t12.out" "值不印出"
assert_not_contains "proxy 值未印出" "$TMP/t12.out" "proxy.invalid"
assert_contains "呼叫 VM 安裝腳本" "$TMP/t12.out" "VM 端安裝開始"
find "$DETFIX/homeroot/vmhome" -type f | sort > "$TMP/det-vm-after.txt"
if cmp -s "$TMP/det-vm-before.txt" "$TMP/det-vm-after.txt"; then t_pass "VM dry-run 零寫入"; else t_fail "setup VM dry-run 寫入了 VM_HOME"; fi

printf '== T13 setup.sh 判斷 host ==\n'
env HOME="$DETFIX/hosthome" PATH="$DETPATH" STUB_TAILSCALE_IP="192.0.2.5" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/no-opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/no-runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/empty-homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/empty-sysd" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/hosthome/.config/systemd/user" \
  bash "$ROOT/setup.sh" --config "$FIX/config.env" --dry-run > "$TMP/t13.out" 2>&1
assert_eq "host 判斷 dry-run rc=0" "0" "$?"
assert_contains "判斷為 host 端" "$TMP/t13.out" "[setup] 判斷：host 端"
assert_contains "host 訊號列出" "$TMP/t13.out" "forward-user-service"
assert_contains "呼叫 host 安裝腳本" "$TMP/t13.out" "host 端安裝開始"

printf '== T14 setup.sh 判斷不明（無訊號） ==\n'
env HOME="$DETFIX/home" PATH="$DETPATH" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/no-opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/no-runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/empty-homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/empty-sysd" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/systemd-user-empty" \
  bash "$ROOT/setup.sh" --config "$TMP/no-such-config.env" --dry-run > "$TMP/t14.out" 2>&1
assert_eq "無訊號時 rc=2" "2" "$?"
assert_contains "判斷不明說明" "$TMP/t14.out" "判斷不明"
assert_not_contains "未呼叫安裝腳本" "$TMP/t14.out" "端安裝開始"

printf '== T15 setup.sh 判斷不明（兩邊都有訊號） ==\n'
env HOME="$DETFIX/hosthome" PATH="$DETPATH" STUB_TAILSCALE_IP="192.0.2.5" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/cell/runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/systemd-system" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/hosthome/.config/systemd/user" \
  bash "$ROOT/setup.sh" --config "$TMP/no-such-config.env" --dry-run > "$TMP/t15.out" 2>&1
assert_eq "兩邊有訊號時 rc=2" "2" "$?"
assert_contains "兩邊訊號說明" "$TMP/t15.out" "訊號都有"
assert_not_contains "未呼叫安裝腳本" "$TMP/t15.out" "端安裝開始"

printf '== T16 setup.sh 缺值停下 ==\n'
mkdir -p "$TMP/det-amb-home/alpha/hooks/definitions" "$TMP/det-amb-home/beta/hooks/definitions"
env HOME="$DETFIX/home" PATH="$DETPATH" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/no-opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/no-runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$TMP/det-amb-home" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/empty-sysd" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/systemd-user-empty" \
  bash "$ROOT/setup.sh" --config "$TMP/no-such-config.env" --dry-run > "$TMP/t16a.out" 2>&1
assert_eq "VM_HOME 探測不明時 rc=3" "3" "$?"
assert_contains "缺值說明含 VM_HOME" "$TMP/t16a.out" "缺值：VM_HOME"
assert_not_contains "未呼叫安裝腳本" "$TMP/t16a.out" "端安裝開始"
sed 's/^MAUS_ROOMS=.*/MAUS_ROOMS=/' "$FIX/config.env" > "$TMP/host-norooms.env"
env HOME="$DETFIX/hosthome" PATH="$DETPATH" STUB_TAILSCALE_IP="192.0.2.5" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/no-opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/no-runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/empty-homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/empty-sysd" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/hosthome/.config/systemd/user" \
  bash "$ROOT/setup.sh" --config "$TMP/host-norooms.env" --dry-run > "$TMP/t16b.out" 2>&1
assert_eq "MAUS_ROOMS 缺值時 rc=3" "3" "$?"
assert_contains "缺值說明含 MAUS_ROOMS" "$TMP/t16b.out" "缺值：MAUS_ROOMS"
assert_not_contains "未呼叫安裝腳本" "$TMP/t16b.out" "端安裝開始"

printf '== T17 setup.sh 權限偵測 ==\n'
if [ "$(id -u)" != "0" ]; then
  find "$DETFIX/homeroot/vmhome" -type f | sort > "$TMP/det-perm-before.txt"
  env HOME="$DETFIX/home" PATH="$DETPATH" \
    MB_DETECT_OPT_HATCH_DIR="$DETFIX/opt-hatch" \
    MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/cell/runtime-cell.kdl" \
    MB_DETECT_HOME_ROOT="$DETFIX/homeroot" \
    MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/systemd-system" \
    MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
    MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
    MB_DETECT_SUDO_BIN="$DETFIX/stubbin/fake-sudo" \
    SYSTEMD_USER_DIR="$DETFIX/systemd-user-empty" \
    bash "$ROOT/setup.sh" --config "$TMP/no-such-config.env" > "$TMP/t17.out" 2>&1
  assert_eq "無 root 無 sudo 時 rc=4" "4" "$?"
  assert_contains "權限不足說明" "$TMP/t17.out" "需要 root"
  find "$DETFIX/homeroot/vmhome" -type f | sort > "$TMP/det-perm-after.txt"
  if cmp -s "$TMP/det-perm-before.txt" "$TMP/det-perm-after.txt"; then t_pass "權限不足未安裝（零寫入）"; else t_fail "權限不足時仍寫入了 VM_HOME"; fi
else
  t_pass "root 環境略過 sudo 偵測測試"
fi

printf '== T18 doctor --side auto 與 setup 判斷相同 ==\n'
# 同一組 fixture 探測覆寫下，setup.sh 的判斷（T12/T13/T14 輸出）與 doctor --side auto 必須一致；
# doctor 的 exit code 在 fixture 上可能因 FAIL 項為 1，只看判斷頁首與不明時的 rc=2。
env HOME="$DETFIX/home" PATH="$DETPATH" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/cell/runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/systemd-system" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/systemd-user-empty" \
  bash "$ROOT/doctor.sh" --config "$TMP/no-such-config.env" --side auto --quick > "$TMP/t18-vm.out" 2>&1
assert_contains "doctor auto 判斷 VM 端" "$TMP/t18-vm.out" "[doctor] 判斷：VM 端"
assert_contains "doctor auto 跑 VM 檢查" "$TMP/t18-vm.out" "== VM 端檢查 =="
assert_not_contains "doctor auto 未跑 host 檢查" "$TMP/t18-vm.out" "== host 端檢查 =="
assert_not_contains "doctor auto 探測 VM_HOME（非未設定）" "$TMP/t18-vm.out" "VM_HOME 未設定"
if grep -qF '[setup] 判斷：VM 端' "$TMP/t12.out" && grep -qF '[doctor] 判斷：VM 端' "$TMP/t18-vm.out"; then
  t_pass "同一 VM fixture：setup 與 doctor 判斷相同"
else
  t_fail "同一 VM fixture：setup 與 doctor 判斷不同"
fi
env HOME="$DETFIX/hosthome" PATH="$DETPATH" STUB_TAILSCALE_IP="192.0.2.5" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/no-opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/no-runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/empty-homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/empty-sysd" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/hosthome/.config/systemd/user" \
  bash "$ROOT/doctor.sh" --config "$FIX/config.env" --side auto --quick > "$TMP/t18-host.out" 2>&1
assert_contains "doctor auto 判斷 host 端" "$TMP/t18-host.out" "[doctor] 判斷：host 端"
assert_contains "doctor auto 跑 host 檢查" "$TMP/t18-host.out" "== host 端檢查 =="
assert_not_contains "doctor auto 未跑 VM 檢查" "$TMP/t18-host.out" "== VM 端檢查 =="
if grep -qF '[setup] 判斷：host 端' "$TMP/t13.out" && grep -qF '[doctor] 判斷：host 端' "$TMP/t18-host.out"; then
  t_pass "同一 host fixture：setup 與 doctor 判斷相同"
else
  t_fail "同一 host fixture：setup 與 doctor 判斷不同"
fi
env HOME="$DETFIX/home" PATH="$DETPATH" \
  MB_DETECT_OPT_HATCH_DIR="$DETFIX/no-opt-hatch" \
  MB_DETECT_RUNTIME_CELL_FILE="$DETFIX/no-runtime-cell.kdl" \
  MB_DETECT_HOME_ROOT="$DETFIX/empty-homeroot" \
  MB_DETECT_SYSTEMD_SYSTEM_DIR="$DETFIX/empty-sysd" \
  MB_DETECT_SYSTEMCTL_BIN="$DETFIX/stubbin/systemctl" \
  MB_DETECT_TAILSCALE_BIN="$DETFIX/stubbin/tailscale" \
  SYSTEMD_USER_DIR="$DETFIX/systemd-user-empty" \
  bash "$ROOT/doctor.sh" --config "$TMP/no-such-config.env" --side auto --quick > "$TMP/t18-unknown.out" 2>&1
assert_eq "doctor 判斷不明時 rc=2（與 setup 一致）" "2" "$?"
assert_contains "doctor 判斷不明說明" "$TMP/t18-unknown.out" "判斷不明"
assert_not_contains "doctor 未跑 VM 檢查" "$TMP/t18-unknown.out" "== VM 端檢查 =="
assert_not_contains "doctor 未跑 host 檢查" "$TMP/t18-unknown.out" "== host 端檢查 =="
if grep -qF '判斷不明' "$TMP/t14.out" && grep -qF '判斷不明' "$TMP/t18-unknown.out"; then
  t_pass "同一不明 fixture：setup 與 doctor 都停下不猜"
else
  t_fail "同一不明 fixture：setup 與 doctor 行為不同"
fi

printf '== T19 forward watchdog 與 hook-guard ==\n'
WD="$TMP/watchdog"
mkdir -p "$WD/bin"
cat > "$WD/bin/systemctl" <<'SEOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$STUB_LOG"
if [ "${2:-}" = "is-active" ]; then
  [ "${MB_STUB_ACTIVE:-1}" = "1" ] && exit 0 || exit 3
fi
exit 0
SEOF
cat > "$WD/bin/curl" <<'SEOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$STUB_LOG"
exit "${MB_STUB_CURL_RC:-0}"
SEOF
cat > "$WD/bin/tailcat" <<'SEOF'
#!/usr/bin/env bash
printf 'tailcat %s\n' "$*" >> "$STUB_LOG"
exit "${MB_STUB_PING_RC:-0}"
SEOF
chmod +x "$WD/bin/systemctl" "$WD/bin/curl" "$WD/bin/tailcat"
printf 'fixture-addr\n' > "$WD/orca.addr"
printf 'muse-server-forward\thttp://127.0.0.1:18080/\t%s\t%s\n' "$WD/orca.addr" "$WD/bin/tailcat" > "$WD/list"
run_wd() { # run_wd <active> <curl_rc> <ping_rc>
  : > "$STUB_LOG"
  MB_STUB_ACTIVE="$1" MB_STUB_CURL_RC="$2" MB_STUB_PING_RC="$3" \
  FORWARD_WATCHDOG_LIST="$WD/list" FORWARD_WATCHDOG_SYSTEMCTL_BIN="$WD/bin/systemctl" \
  FORWARD_WATCHDOG_CURL_BIN="$WD/bin/curl" \
    bash "$ROOT/lib/forward-watchdog.sh" >/dev/null 2>&1
}
run_wd 1 0 0
assert_not_contains "watchdog 探測通時不重啟" "$STUB_LOG" "restart"
run_wd 1 1 0
assert_contains "watchdog 探測不通但 ping 通時重啟" "$STUB_LOG" "restart muse-server-forward"
run_wd 1 1 1
assert_not_contains "watchdog ping 也不通時不重啟（等 VM 回來）" "$STUB_LOG" "restart"
run_wd 0 1 0
assert_contains "watchdog 未 active 時 start" "$STUB_LOG" "start muse-server-forward"
assert_not_contains "watchdog 未 active 時不 restart" "$STUB_LOG" "restart"
: > "$WD/list"
: > "$STUB_LOG"
FORWARD_WATCHDOG_LIST="$WD/list" FORWARD_WATCHDOG_SYSTEMCTL_BIN="$WD/bin/systemctl" \
FORWARD_WATCHDOG_CURL_BIN="$WD/bin/curl" bash "$ROOT/lib/forward-watchdog.sh" >/dev/null 2>&1
assert_eq "watchdog 空清單 rc=0" "0" "$?"
assert_not_contains "watchdog 空清單不呼叫 systemctl" "$STUB_LOG" "systemctl"
# 清單最後一行無換行結尾也必須被處理（bash read 陷阱迴歸：2026-12-10 實測整隻 watchdog 零次執行）
printf 'muse-server-forward\thttp://127.0.0.1:18080/\t%s\t%s' "$WD/orca.addr" "$WD/bin/tailcat" > "$WD/list"
run_wd 1 1 0
assert_contains "watchdog 無換行結尾清單仍處理" "$STUB_LOG" "restart muse-server-forward"
printf 'muse-server-forward\thttp://127.0.0.1:18080/\t%s\t%s\nmuse-server-forward-tailnet\thttp://192.0.2.5:18769/\t%s\t%s\n' \
  "$WD/orca.addr" "$WD/bin/tailcat" "$WD/orca.addr" "$WD/bin/tailcat" > "$WD/list"
run_wd 1 1 0
assert_contains "watchdog 兩條清單第二條也處理" "$STUB_LOG" "restart muse-server-forward-tailnet"
assert_eq "watchdog 兩條清單各重啟一次" "2" "$(grep -c 'restart' "$STUB_LOG")"

HG="$TMP/hookguard.json"
python3 - "$HG" <<'PYEOF'
import json, sys
d = {"version": 1, "id": "tailcat-health", "enabled": False,
     "script_path": "~/hooks/scripts/tailcat-health.sh", "poll_interval_secs": 900,
     "prompt": "keep-me", "created_at_ms": 123}
json.dump(d, open(sys.argv[1], "w", encoding="utf-8"), indent=2)
PYEOF
MB_HOOK_DEF="$HG" bash "$ROOT/vm/hook-guard.sh" >/dev/null 2>&1
assert_eq "hook-guard rc=0" "0" "$?"
assert_contains "hook-guard 把 enabled 拉回 true" "$HG" '"enabled": true'
assert_contains "hook-guard 保留自訂 prompt" "$HG" "keep-me"
assert_contains "hook-guard 保留 created_at_ms" "$HG" '"created_at_ms": 123'
upd1="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["updated_at_ms"])' "$HG")"
MB_HOOK_DEF="$HG" bash "$ROOT/vm/hook-guard.sh" >/dev/null 2>&1
upd2="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["updated_at_ms"])' "$HG")"
assert_eq "hook-guard 已 enabled 時不重寫" "$upd1" "$upd2"
MB_HOOK_DEF="$TMP/no-such-hook.json" bash "$ROOT/vm/hook-guard.sh" >/dev/null 2>&1
assert_eq "hook-guard 定義不存在時 rc=0 略過" "0" "$?"

printf '== T11 secret-scan 本機規則 ==\n'
SCANROOT="$TMP/scanroot"
mkdir -p "$SCANROOT"
# 代稱字樣拆開組裝，避免測試檔本身命中本機規則掃描。
CODEWORD="$(printf 'ai%s' 'pc')"
printf 'note: %s\n' "$CODEWORD" > "$SCANROOT/data.txt"
bash "$ROOT/tools/secret-scan.sh" "$SCANROOT" > "$TMP/t11a.out" 2>&1
assert_eq "無本機規則時通用規則不命中代稱字樣" "0" "$?"
printf '%s\n' "$CODEWORD" > "$SCANROOT/.secret-scan.local"
bash "$ROOT/tools/secret-scan.sh" "$SCANROOT" > "$TMP/t11b.out" 2>&1
assert_eq "有本機規則時代稱字樣命中 rc=1" "1" "$?"
assert_contains "命中標籤為本機規則" "$TMP/t11b.out" "本機規則[1]"
assert_not_contains "本機規則檔本身不被掃描" "$TMP/t11b.out" ".secret-scan.local:"
rm -f "$SCANROOT/.secret-scan.local"

printf '== T8 secret-scan ==\n'
bash "$ROOT/tools/secret-scan.sh" "$ROOT" > "$TMP/t8.out" 2>&1
assert_eq "repo 掃描乾淨 rc=0" "0" "$?"

printf '== 結果：PASS %d、FAIL %d ==\n' "$PASS_N" "$FAIL_N"
[ "$FAIL_N" = "0" ]
