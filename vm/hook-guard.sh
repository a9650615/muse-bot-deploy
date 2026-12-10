#!/usr/bin/env bash
# hook-guard：確保 tailcat-health runtime hook 保持 enabled（systemd timer 觸發）。
#
#為什麼需要它：這台 VM 沒有 OS cron，VM 重建後家目錄裡的 runtime hook 是唯一能
# 自動把 tailcat 拉回來的機制。但 hook 定義在 ~/hooks/ 持久區，enabled 被改成
# false 後 runtime 就不再排程，之後 VM 再重建也沒有任何東西自動還原服務
# （2026-12-10 實測：hook 被停用後 VM 重建，tailcat 69 分鐘沒回來，靠人手動跑）。
# 本守衛只做一件事：定義檔有本包的 hook 且 enabled=false 時，把 enabled 改回 true
# 並更新 updated_at_ms（與 lib/hook_patch.py 的最小修補一致），其餘欄位原樣保留。
# 它不跑健康檢查、不跑還原——那是 hook 本體的工作；守衛只保住 hook 的開關。
# 健康時（enabled=true）零輸出結束，不留紀錄噪音。
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# canonical 副本裝在 ~/tailcat/ 下，VM_HOME 是其上層；測試可用 MB_HOOK_DEF 覆寫。
HOOK_DEF="${MB_HOOK_DEF:-$(dirname "$SCRIPT_DIR")/hooks/definitions/tailcat-health.json}"

if [ ! -f "$HOOK_DEF" ]; then
  printf '[hook-guard] 定義不存在，略過：%s\n' "$HOOK_DEF"
  exit 0
fi
command -v python3 >/dev/null 2>&1 || { printf '[hook-guard] 找不到 python3，略過\n' >&2; exit 0; }

python3 - "$HOOK_DEF" <<'PYEOF'
import json, os, stat, sys, tempfile, time

path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:
    print(f"[hook-guard] 定義無法解析，不更動：{exc}", file=sys.stderr)
    sys.exit(0)

if not isinstance(data, dict) or data.get("id") != "tailcat-health":
    print("[hook-guard] 不是本包的 hook 定義，不更動")
    sys.exit(0)

if data.get("enabled") is True:
    sys.exit(0)

data["enabled"] = True
data["updated_at_ms"] = int(time.time() * 1000)
text = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
mode = stat.S_IMODE(os.stat(path).st_mode)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".hook-guard-", suffix=".tmp")
try:
    os.write(fd, text.encode("utf-8"))
    os.close(fd)
    os.chmod(tmp, mode)
    os.replace(tmp, path)
except Exception as exc:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    print(f"[hook-guard] 寫回失敗：{exc}", file=sys.stderr)
    sys.exit(1)
print("[hook-guard] tailcat-health 原為停用，已改回 enabled=true（runtime 會重新排程）")
PYEOF
