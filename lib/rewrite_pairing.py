#!/usr/bin/env python3
"""把 Orca 配對碼裡的 endpoint 改寫成本機 forward 位址。

用法：rewrite_pairing.py <pairing-code 檔案> <新 endpoint> <輸出檔案>
配對碼格式：orca://pair?code=<base64url(JSON)>，JSON 內有 endpoint 欄位。
只改 endpoint，其他欄位原值保留；重新編碼沿用原檔案有無 padding 的風格。
任何錯誤只印通用訊息到 stderr，絕不印出配對碼內容。
"""
import base64
import json
import os
import sys
import urllib.parse


def fail(msg):
    print(f"rewrite_pairing: {msg}", file=sys.stderr)
    sys.exit(1)


def main():
    if len(sys.argv) != 4:
        fail("usage: rewrite_pairing.py <input-file> <new-endpoint> <output-file>")
    in_path, new_endpoint, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
    try:
        with open(in_path, "r", encoding="utf-8") as fh:
            raw_text = fh.read().strip()
    except OSError as exc:
        fail(f"cannot read pairing file: {exc.strerror or exc}")

    code = ""
    if raw_text.startswith("orca://"):
        params = urllib.parse.parse_qs(urllib.parse.urlparse(raw_text).query)
        values = params.get("code") or []
        if values:
            code = values[0]
    if not code:
        # 容忍直接貼 code 值（base64url 字串）進檔案的情況。
        candidate = raw_text.split()[-1] if raw_text.split() else ""
        if candidate and all(c.isalnum() or c in "-_=" for c in candidate):
            code = candidate
    if not code:
        fail("pairing file does not look like an orca://pair?... code")

    had_padding = code.endswith("=")
    padded = code + "=" * (-len(code) % 4)
    try:
        payload = json.loads(base64.urlsafe_b64decode(padded.encode("ascii")))
    except Exception:
        fail("pairing code payload is not valid base64url JSON")
    if not isinstance(payload, dict) or "endpoint" not in payload:
        fail("pairing code payload has no endpoint field; refusing to guess its structure")

    payload["endpoint"] = new_endpoint
    encoded = base64.urlsafe_b64encode(
        json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ).decode("ascii")
    if not had_padding:
        encoded = encoded.rstrip("=")
    out_text = f"orca://pair?code={encoded}\n"

    fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, out_text.encode("utf-8"))
    finally:
        os.close(fd)
    os.chmod(out_path, 0o600)


if __name__ == "__main__":
    main()
