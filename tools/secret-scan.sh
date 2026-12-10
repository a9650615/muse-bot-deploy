#!/usr/bin/env bash
# secret-scan — push 前的憑證/個資掃描（grep 規則版；有 gitleaks 時建議併用）
#
# 掃描範圍：repo 內所有文字檔（排除 .git）。命中任何一條就 exit 1 並列出行號。
# 規則刻意只抓「長得像真憑證/真個資」的形狀，文件範例（如 192.0.2.x 文件用
# 位址、your-vm-user 佔位）不會誤報。回歸測試（tests/run-tests.sh）會跑這支。
#
# 本機專屬規則（只能寫在本機路徑或代稱等不該進 repo 的詞）不要寫死在這裡：
# 放在 .secret-scan.local（已被 .gitignore 排除），格式見 .secret-scan.local.example。
# 本腳本在該檔存在時會一併套用（規則檔本身不被掃描）。
#
# 用法：tools/secret-scan.sh [repo-dir]（預設 repo 根目錄）
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || exit 2

FAIL=0
scan() {
  # scan <label> <egrep-pattern>
  local label="$1" pattern="$2" hits
  hits="$(grep -RInE --exclude-dir=.git --exclude='secret-scan.sh' --exclude='.secret-scan.local' "$pattern" . 2>/dev/null | grep -v 'your-vm-user' || true)"
  if [ -n "$hits" ]; then
    FAIL=1
    printf 'HIT [%s]\n%s\n' "$label" "$hits"
  else
    printf 'clean [%s]\n' "$label"
  fi
}

scan "tailnet 100.64/10 位址" '\b100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}\b'
scan "MagicDNS (ts.net)" '[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.ts\.net\b'
scan "email" '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+'
scan "Orca 配對碼" 'orca://pair\?code=[A-Za-z0-9_-]{40,}'
scan "GitHub token" '(gh[opusr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})'
scan "私鑰" 'BEGIN (RSA |EC |OPENSSH |DSA )?PRIVATE KEY'
scan "AWS key" 'AKIA[0-9A-Z]{16}'
scan "Bearer token" '[Bb]earer [A-Za-z0-9._-]{20,}'
scan "Gmail 地址" '[A-Za-z0-9._%+-]+@gmail\.com'

# 本機專屬規則（.secret-scan.local，已 gitignore）：一行一個 extended regex，
# 空行與 # 開頭略過。範例見 .secret-scan.local.example；路徑可用環境變數覆寫。
LOCAL_RULES_FILE="${SECRET_SCAN_LOCAL:-$ROOT/.secret-scan.local}"
if [ -f "$LOCAL_RULES_FILE" ]; then
  rule_no=0
  while IFS= read -r pattern || [ -n "$pattern" ]; do
    case "$pattern" in
      ''|'#'*) continue ;;
    esac
    rule_no=$((rule_no + 1))
    scan "本機規則[$rule_no]" "$pattern"
  done < "$LOCAL_RULES_FILE"
  printf '（已載入本機規則 %d 條，來自 .secret-scan.local）\n' "$rule_no"
fi

# Git 作者/提交者必須中性（名稱與 noreply email 都固定；不印出不符的值本身）。
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  author_bad=0
  while IFS=$'\t' read -r a_name a_email c_name c_email; do
    if [ "$a_name" != "muse-bot-deploy" ] || [ "$c_name" != "muse-bot-deploy" ] \
       || [ "$a_email" != "muse-bot-deploy@users.noreply.github.com" ] \
       || [ "$c_email" != "muse-bot-deploy@users.noreply.github.com" ]; then
      author_bad=1
    fi
  done < <(git -C "$ROOT" log --format='%an%x09%ae%x09%cn%x09%ce' --all 2>/dev/null)
  if [ "$author_bad" = "1" ]; then
    FAIL=1
    printf 'HIT [git 作者/提交者非中性名稱或 noreply email]\n'
  else
    printf 'clean [git 作者中性]\n'
  fi
fi

if [ "$FAIL" = "1" ]; then
  printf 'secret-scan: FAIL（見上方命中，修正後重跑；不要把命中行貼到聊天）\n' >&2
  exit 1
fi
printf 'secret-scan: PASS（全部規則乾淨）\n'
