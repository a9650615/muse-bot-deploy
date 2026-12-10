#!/usr/bin/env python3
"""確保/修補 runtime 托管 hook 的定義檔（tailcat-health）。

背景：這台 VM 沒有 OS cron；15 分鐘自檢的實體是 runtime 托管的 hook：
  ~/hooks/definitions/tailcat-health.json   定義（enabled / poll_interval_secs / script_path）
  ~/hooks/scripts/tailcat-health.sh         檢查腳本（本包的 vm/tailcat-health.sh 安裝到這裡）
  ~/hooks/runtime/poll-schedule/*.json      runtime 排程檔（runtime 寫，本工具不碰）
  ~/hooks/logs/tailcat-health.jsonl         執行紀錄（runtime 寫，本工具不碰）
定義與腳本都在持久區，VM 重建後 home 還在、hook 就還在。

行為（最小修補，不覆蓋自訂內容）：
  - 檔案不存在：建立完整定義（created_at_ms/updated_at_ms 用現在時間）。
  - 檔案存在：只把 managed 欄位補正到期望值（enabled、script_path、
    poll_interval_secs、script_timeout_secs）；prompt 與其他未知欄位保留原值，
    prompt 遺失/空白才補本包範本；created_at_ms 保留（遺失才補），有變更時
    updated_at_ms 更新為現在。id 不是 tailcat-health 時拒絕更動（避免誤傷別的 hook）。
  - --check：不寫檔；無需變更回傳 0，需要變更回傳 3，錯誤回傳 1。
  - --remove：id 與 script_path 都對得上才刪檔，否則拒絕並回傳 1。

用法：
  hook_patch.py --file F --script-path "~/hooks/scripts/tailcat-health.sh" \
      --poll-secs 900 --enabled true|false --prompt-file FILE [--check]
  hook_patch.py --file F --script-path "..." --remove [--check]
"""
import argparse
import json
import os
import sys
import time

HOOK_ID = "tailcat-health"
SCRIPT_TIMEOUT_SECS = 600


def fail(msg):
    print(f"hook_patch: ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def now_ms():
    return int(time.time() * 1000)


def load_definition(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as exc:
        fail(f"cannot parse hook definition {path}: {exc}")
    if not isinstance(data, dict):
        fail(f"hook definition {path} is not a JSON object; refusing to modify")
    return data


def desired_fields(args, prompt_text):
    return {
        "version": 1,
        "id": HOOK_ID,
        "enabled": args.enabled,
        "script_path": args.script_path,
        "poll_interval_secs": args.poll_secs,
        "script_timeout_secs": SCRIPT_TIMEOUT_SECS,
    }


def compute_ensure(path, args, prompt_text):
    """回傳 (新內容 dict 或 None=不需變更, notes)。"""
    data = load_definition(path)
    notes = []
    if data is None:
        new = desired_fields(args, prompt_text)
        new["prompt"] = prompt_text.strip()
        new["delivery"] = {"surface": "main"}
        new["presentation_locale"] = "zh-TW"
        ts = now_ms()
        new["created_at_ms"] = ts
        new["updated_at_ms"] = ts
        return new, ["definition created"]
    if data.get("id") != HOOK_ID:
        fail(f"{path} has id={data.get('id')!r}, expected {HOOK_ID!r}; refusing to modify another hook")
    new = dict(data)
    for key, value in desired_fields(args, prompt_text).items():
        if new.get(key) != value:
            new[key] = value
            notes.append(f"{key} set to expected value")
    if not str(new.get("prompt") or "").strip():
        new["prompt"] = prompt_text.strip()
        notes.append("prompt restored from package template")
    if not isinstance(new.get("delivery"), dict):
        new["delivery"] = {"surface": "main"}
        notes.append("delivery restored")
    if not new.get("presentation_locale"):
        new["presentation_locale"] = "zh-TW"
        notes.append("presentation_locale restored")
    if not isinstance(new.get("created_at_ms"), (int, float)):
        new["created_at_ms"] = now_ms()
        notes.append("created_at_ms restored")
    if notes:
        new["updated_at_ms"] = now_ms()
        return new, notes
    return None, ["definition already matches"]


def write_definition(path, data):
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    text = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o664)
    try:
        os.write(fd, text.encode("utf-8"))
    finally:
        os.close(fd)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", required=True)
    ap.add_argument("--script-path", required=True)
    ap.add_argument("--poll-secs", type=int, default=900)
    ap.add_argument("--enabled", choices=["true", "false"], default="true")
    ap.add_argument("--prompt-file", default="")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--remove", action="store_true")
    args = ap.parse_args()
    args.enabled = args.enabled == "true"
    args.poll_secs = int(args.poll_secs)

    if args.remove:
        data = load_definition(args.file)
        if data is None:
            print("UNCHANGED: hook definition absent")
            sys.exit(0)
        if data.get("id") != HOOK_ID or data.get("script_path") != args.script_path:
            fail("definition does not look like ours (id/script_path mismatch); refusing to remove")
        if args.check:
            print("WOULD-CHANGE: hook definition would be removed")
            sys.exit(3)
        os.remove(args.file)
        print("CHANGED: hook definition removed")
        sys.exit(0)

    prompt_text = ""
    if args.prompt_file:
        try:
            with open(args.prompt_file, "r", encoding="utf-8") as fh:
                prompt_text = fh.read()
        except OSError as exc:
            fail(f"cannot read prompt file: {exc.strerror or exc}")

    new_data, notes = compute_ensure(args.file, args, prompt_text)
    changed = new_data is not None
    for note in notes:
        prefix = "WOULD-CHANGE" if (args.check and changed) else ("CHANGED" if changed else "UNCHANGED")
        print(f"{prefix}: {note}")
    if args.check:
        sys.exit(3 if changed else 0)
    if changed:
        write_definition(args.file, new_data)
    sys.exit(0)


if __name__ == "__main__":
    main()
