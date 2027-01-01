#!/usr/bin/env bash
# 在 checkout 或獨立的 linux-native/ 目錄執行。測試只用暫存 HOME 與本機 stub。
set -euo pipefail
unset CDPATH
cd -- "$(dirname -- "$0")"
if [[ "$(uname -s)" != Linux || $EUID == 0 ]]; then
  echo '請用一般 Linux 使用者執行。測試需要以 chmod 模擬權限錯誤。' >&2
  exit 2
fi
for cmd in bash node git perl ps pgrep find stat awk grep sed sha256sum; do
  command -v "$cmd" >/dev/null || { echo "缺少 $cmd" >&2; exit 2; }
done
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
if [[ ! -d "$work" || "$work" != /* || "$work" == *:* ]]; then
  echo 'TMPDIR 須為絕對路徑且不得含冒號，以便將測試用指令加進 PATH。' >&2
  exit 2
fi
mkdir "$work"/{home,tmp,bin}
# 個別測試會再前置自己的 stub。漏接時中止，不使用主機上的 Codex 或 npm。
for cmd in codex npm; do
  cat > "$work/bin/$cmd" <<'SH'
#!/bin/sh
echo "$0" >> "$TEST_HITS"
exit 97
SH
  chmod +x "$work/bin/$cmd"
done
: > "$work/hits"
isolated() {
  env -i HOME="$work/home" TMPDIR="$work/tmp" LANG=C.UTF-8 PATH="$work/bin:$PATH" \
    TEST_HITS="$work/hits" GIT_CONFIG_NOSYSTEM=1 "$@"
}
rc=0
isolated "$work/bin/codex" selftest || rc=$?
if [[ $rc != 97 || ! -s "$work/hits" ]]; then
  echo '測試用指令無法執行，請把 TMPDIR 設到允許執行腳本的位置。' >&2
  exit 2
fi
: > "$work/hits"

skill=skills/超級模式
tests="$skill/tests"
for f in test.sh "$skill"/scripts/*.sh "$tests"/*.sh "$tests"/codex-check-stubs/*; do isolated bash -n "$f"; done
for f in hooks/*.js "$skill"/lib/*.js "$tests"/*.js; do isolated node --check "$f"; done
# 各平台獨立維護，與 macOS 的差異僅供移植時參考。
if [[ -f ../macos/skills/超級模式/SKILL.md ]]; then
  for f in lib/gate-registration.js lib/consult-answer.js tests/matcher-contract.test.js; do
    if ! cmp -s "$skill/$f" "../macos/$skill/$f"; then
      printf '提醒：%s 與 macOS 版有差異或無法比對，繼續測試 Linux 版。\n' "$f" >&2
    fi
  done
fi

failed=0
ran=0
run() {
  local f="$1" want="$2" cmd="$3" log="$work/$1.log" rc=0
  shift 3
  isolated "$cmd" "$tests/$f" "$@" > "$log" 2>&1 || rc=$?
  ((++ran))
  if [[ "$rc" == 0 ]] && grep -Eq "$want" "$log" &&
     ! grep -Eq '^ *SKIP|MUTANT-(NOT-APPLICABLE|NOT-INJECTED|PERL-FAILED)|LOCALE-DIMENSION-NOT-COVERED' "$log"; then
    printf 'PASS  %-32s %s\n' "$f" "$(grep -E "$want" "$log")"
  else
    cat "$log" >&2
    echo "FAIL  $f (exit=$rc)" >&2
    ((++failed))
  fi
}
all='([1-9][0-9]*)/\1$'
pass='pass=[1-9][0-9]* fail=0'
run run-gate-tests.js            "^PASS $all"                              node
run matcher-contract.test.js     '^RESULT_CODE=OK$'                        node --repo
run canonical-alias.test.js      "^CANONICAL-ALIAS $all"                   node
run run-e2e.sh                   '^---- [1-9][0-9]* passed, 0 failed ----$' bash
run linux-workflow.tests.sh      '^linux-workflow\.tests: OK$'            bash
# 以含冒號的 TMPDIR 單獨執行流程測試，應在呼叫 PATH 上的備用 codex 前拒絕。
mkdir "$work/unsafe:tmp"
rc=0
isolated env TMPDIR="$work/unsafe:tmp" bash "$tests/linux-workflow.tests.sh" > "$work/unsafe.log" 2>&1 || rc=$?
if [[ "$rc" != 2 || -s "$work/hits" ]] || ! grep -q TMPDIR "$work/unsafe.log"; then
  cat "$work/unsafe.log" >&2
  echo 'FAIL  linux-workflow.tests.sh 未隔離含冒號的 TMPDIR' >&2
  exit 1
fi
run super-mode-args.tests.sh     "^super-mode-args\.tests: $pass$"         bash
run off-cleanup.tests.sh         "^off-cleanup\.tests: $pass skip=0 "      bash
run project-root-marker.tests.sh "^project-root-marker\.tests: $pass$"     bash
run consult-credential.tests.sh  "^CONSULT-CREDENTIAL $all"                bash
run consult-schema.tests.sh      "^CONSULT-SCHEMA $all"                    bash
run transcript-integrity.tests.sh '^transcript-integrity\.tests: OK$'     bash
run exit-code-contract.smoke.sh  "^exit-code-contract\.smoke: $pass "      bash
run fault-injection.smoke.sh     "^fault-injection\.smoke: $pass "         bash
run exec-last-message.tests.sh   "^exec-last-message\.tests: $pass$"       bash
run exec-report.tests.sh         "^exec-report\.tests: $pass$"             bash
run codex-check.tests.sh         '^TOTAL [1-9][0-9]* FAIL 0$'               bash

for f in "$tests"/*.js "$tests"/*.sh; do
  [[ -f "$work/${f##*/}.log" ]] || { echo "未執行 $f" >&2; exit 1; }
done
if [[ -s "$work/hits" || -e "$work/home/.claude" ]]; then
  echo '測試未正確隔離 HOME 或 CLI' >&2
  cat "$work/hits" >&2
  exit 1
fi
echo "Linux: $ran suites, $failed failed"
[[ "$failed" == 0 ]]
