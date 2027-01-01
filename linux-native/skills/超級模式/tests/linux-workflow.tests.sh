#!/usr/bin/env bash
# 在獨立 HOME 內照實際目錄結構串接設定、開關、諮詢收據與 hook。
# 送給 hook 的 git 指令只是一段 JSON 資料，不會執行。
set -euo pipefail
unset CDPATH CLAUDE_CONFIG_DIR CLAUDE_PROJECT_DIR SUPER_MODE_NODE
src="$(cd -- "$(dirname -- "$0")/../../.." && pwd -P)"
# 直接執行時也要保證 PATH 第一項完整指向測試替身。
if [[ "${TMPDIR:-/tmp}" != /* || "${TMPDIR:-/tmp}" == *:* ]]; then
  echo 'TMPDIR 須為絕對路徑且不得含冒號，無法隔離時不執行諮詢。' >&2
  exit 2
fi
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/測試 home" PATH="$tmp/bin:$PATH"
base="$HOME/.claude"
scripts="$base/skills/超級模式/scripts"
repo="$tmp/專案 A"
other="$tmp/專案 a"
mkdir -p "$base" "$tmp/bin" "$repo" "$other"
cp -R "$src/skills" "$src/hooks" "$base/"
cp "$src/settings.snippet.json" "$base/settings.json"
cat > "$tmp/bin/codex" <<'STUB'
#!/bin/sh
cat >/dev/null
echo 'ALLOW: isolated test'
echo 'This is a simulated review with sufficient text for the validator.'
STUB
chmod +x "$tmp/bin/codex"
printf '%s\n' '測試簡報' > "$tmp/brief.md"
node "$base/skills/超級模式/tests/matcher-contract.test.js" --live | grep -Fx 'RESULT_CODE=OK'
hook="$(node -p 'require(process.argv[1]).hooks.PreToolUse[0].hooks[0].command' "$base/settings.json")"

consult() {
  if [[ ! -x "$tmp/bin/codex" || "$(command -v codex)" != "$tmp/bin/codex" ]]; then
    echo '找不到可執行的測試替身，停止離線測試。' >&2
    exit 2
  fi
  "$scripts/codex-consult.sh" -d "$repo" -f "$tmp/brief.md" "$@"
}

check_gate() {
  local result=0
  node -e 'console.log(JSON.stringify({tool_name:"Bash",cwd:process.argv[1],tool_input:{command:"git add ."}}))' "$1" > "$tmp/input"
  sh -c "$hook" < "$tmp/input" > "$tmp/out" 2> "$tmp/err" || result=$?
  if [[ "$result" != "$2" || -s "$tmp/out" ]] ||
     { [[ "$2" == 0 ]] && [[ -s "$tmp/err" ]]; } ||
     { [[ "$2" == 2 ]] && ! grep -q '超級模式' "$tmp/err"; }; then
    echo "FAIL $3 (exit=$result, expected=$2)" >&2
    cat "$tmp/out" "$tmp/err" >&2
    exit 1
  fi
  echo "PASS $3"
}

check_gate "$repo" 0 '未啟用'
"$scripts/super-mode.sh" on --scope "$repo"
"$scripts/super-mode.sh" status | grep -F "scope=$repo;"
check_gate "$repo" 2 '範圍內無收據'
check_gate "$other" 0 '只有大小寫不同的另一個專案在範圍外'
consult -n
check_gate "$repo" 2 '討論模式沒有收據'
consult
check_gate "$repo" 0 '收據對應相同專案'
"$scripts/super-mode.sh" on --scope "$other"
check_gate "$other" 2 '舊收據不能跨專案沿用'
"$scripts/super-mode.sh" off
[[ ! -e "$base/.super-mode-active" && ! -e "$base/.super-mode-consult-ok" ]]
check_gate "$other" 0 '關閉後已清除旗標與收據'
echo 'linux-workflow.tests: OK'
