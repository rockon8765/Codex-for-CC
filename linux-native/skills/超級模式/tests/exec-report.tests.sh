#!/usr/bin/env bash
# exec-report.tests.sh -- Linux：codex-exec.sh 的 worker 規則、單人選項、派工狀態、檔案變動與收工摘要。
# 對應 windows/skills/超級模式/tests/exec-report.tests.ps1；機制不同的地方見各節註解。
#
# 守的規則：
#   - worker 規則自動接在簡報前面，可關；規則檔讀不到時警告並照原簡報派工。
#   - --single-agent 才傳 --no-subagents；CLI 不支援或問不到時，呼叫 codex 之前就停。
#   - 派工資訊與基準在呼叫 codex **之前**就寫進逐字稿（stub 在執行當下複製一份出來比對；另有強殺案）。
#   - exec OK 之後另起幾行，分開講：程序跑完了、worker 自己怎麼說、檔案實際變了什麼、還沒驗什麼、何時可以重派。
#     worker 說沒完成也不改退出碼；worker 的話每行有「  | 」前綴，冒充不了腳本自己的行。
#   - 非 git：比大小、mtime、ctime，看得到刪除與 cp -p 的複製。git：HEAD＋status，派工前就髒的檔再被改也看得到，不寫進 .git。
#   - 超出上限、忽略的檔、連結都要明說沒比對到；收工後先比原有的資料夾。派工前記不下來印「無基準」，收工後比不出來印「收工後比對失敗」，
#     兩種都不改退出碼、不影響交付 -o。
#   - 收工後的 git 指令在沙箱外跑：不得執行 worker 埋在 submodule 或新 git 目錄裡的 filter。
#   - stdout／stderr 的讀取端提早關閉（例如接 head）時，codex 照樣被呼叫、退出碼不變、報告照樣收尾。
#   - 帶 -o 時另寫 <-o>.report.txt：開始就寫、收尾換掉；不混進 -o；不覆寫別人的檔或別次派工的報告。
#   - 執行中查得到命令列含本次 _last.txt 的程序（orchestration「失敗 runbook」靠它判斷還在不在跑）。
# 不涵蓋：git 逾時、雲端同步目錄、真的卡在核心的檔案系統呼叫、真的 codex。
#
# 用法：bash exec-report.tests.sh [<codex-exec.sh>]
#   參數只給牙齒檢查用（對舊版跑，應該要紅）；正式驗收不要帶。
# ⚠️ 隔離：一律以 HOME=<暫存目錄> 與 PATH 上的 stub codex 執行，不碰真的 codex 與 ~/.claude。
# 沒開新選項時的 argv 由 project-root-marker.tests.sh 守，這裡不重複。

set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
SUT="${1:-$here/../scripts/codex-exec.sh}"
[ -f "$SUT" ] || { echo "找不到受測腳本: ${SUT}" >&2; exit 2; }
SUT="$(cd "$(dirname "$SUT")" && pwd)/$(basename "$SUT")"
SUT_BASH="${SUT_BASH:-bash}"
command -v "$SUT_BASH" >/dev/null 2>&1 || { echo "SUT_BASH 不可執行: ${SUT_BASH}" >&2; exit 2; }
for c in node git perl pgrep; do
  command -v "$c" >/dev/null 2>&1 || { echo "PREREQ-MISSING: 缺 ${c}。這是 hard fail，不是 skip。" >&2; exit 3; }
done

root="$(mktemp -d)" || root=""
case "$root" in
  /*) ;;
  *)  echo "mktemp -d 失敗或回了非絕對路徑（得到 '${root}'），中止。" >&2; exit 2 ;;
esac
[ -d "$root" ] || { echo "mktemp -d 的結果不是目錄: ${root}" >&2; exit 2; }
safe_root() {
  case "${root:-}" in
    ""|"/") echo "拒絕對 '${root:-<空>}' 做破壞性操作" >&2; return 1 ;;
    /*) [ -d "$root" ] || return 1; return 0 ;;
    *) return 1 ;;
  esac
}
trap 'if safe_root; then rm -rf "$root"; fi' EXIT
root="$(cd "$root" && pwd -P)" || { echo "無法正規化 root" >&2; exit 2; }

mkdir -p "$root/stub" "$root/home/.claude" "$root/tmp"   # tmp：受測腳本的 TMPDIR，不留東西在系統暫存目錄
logs="$root/home/.claude/super-mode-logs"
BRIEF_TEXT="$(printf '測試簡報第一行 "引號" $HOME\n第二行')"
printf '%s\n' "$BRIEF_TEXT" > "$root/brief.md"

# stub codex：--help 印說明；其餘先把「此刻的逐字稿」複製出來，再於 -C 目錄執行 worker.sh（各案自己寫），最後寫最終回覆。
cat > "$root/stub/codex" <<'STUB'
#!/usr/bin/env bash
X="$XR_ROOT"
if [ "${2:-}" = "--help" ]; then
  echo HELP >> "$X/trace"
  if [ "${XR_HELP:-}" = "fail" ]; then echo "boom" >&2; exit 3; fi
  printf 'Options:\n      --subagents\n          Enable subagent tools\n'
  if [ "${XR_HELP:-}" = "near" ]; then printf '      --no-subagents-foo\n'; fi
  if [ -z "${XR_HELP:-}" ]; then printf '      --no-subagents\n          Disable subagent tools\n'; fi
  exit 0
fi
printf '%s\n' "$@" > "$X/argv"
last="" dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    --output-last-message) last="${2:-}"; shift 2 ;;
    -C) dir="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done
cat > "$X/stdin"
cp "${last%_last.txt}.txt" "$X/atcall"
if [ -n "${XR_REPORT:-}" ] && [ -f "$XR_REPORT" ]; then cp "$XR_REPORT" "$X/report-atcall"; fi
printf '%s' "$last" > "$X/lastpath"
echo RAN >> "$X/trace"
LOGFILE="${last%_last.txt}.txt"
( cd "$dir" 2>/dev/null && . "$X/worker.sh" )
if [ -s "$X/last-src" ]; then cat "$X/last-src" > "$last"; fi
echo "STDOUT-ECHO"
if [ -n "${XR_HANG:-}" ]; then
  # 保留含 _last.txt 的命令列和同一個 PID，收尾只結束自己啟動的 stub，不留下 sleep 子行程。
  echo "$$" > "$X/hung-pid"
  echo HANGING >> "$X/trace"
  exec -a "$last" sleep "$XR_HANG"
fi
exit "${XR_EXIT:-0}"
STUB
chmod +x "$root/stub/codex"

pass=0; fail=0; failed=""
ok() { pass=$((pass+1)); }
no() { fail=$((fail+1)); failed="$failed
  - $1"; printf '  FAIL  %s  (%s)\n' "$1" "$2"; }
chk() { if [ "$2" = "$3" ]; then ok; else no "$1" "實得 ${2}，期望 ${3}"; fi; }           # chk <name> <got> <want>
has() { case "$2" in *"$3"*) ok ;; *) no "$1" "找不到「${3}」；內容：${2:0:900}" ;; esac; }   # has <name> <text> <needle>
hasnt() { case "$2" in *"$3"*) no "$1" "不該出現「${3}」；內容：${2:0:900}" ;; *) ok ;; esac; }
line() { if grep -qxF -- "$3" <<< "$2"; then ok; else no "$1" "沒有這一整行「${3}」；內容：${2:0:900}"; fi; }
nl_count() { grep -cxF -- "$2" <<< "$1" || true; }

WORKER=""; LAST="已完成"; TARGET=""
run() { # run <dir> [額外參數…]；用全域 WORKER／LAST／TARGET 決定 stub 行為與受測腳本
  local d="$1"; shift
  safe_root || exit 2
  rm -rf "$logs"
  : > "$root/trace"; : > "$root/argv"; : > "$root/stdin"; : > "$root/atcall"; : > "$root/lastpath"; : > "$root/report-atcall"
  printf '%s\n' "$WORKER" > "$root/worker.sh"
  printf '%s' "$LAST" > "$root/last-src"
  # RUN_CLOSED=1|2：那個輸出的讀取端一開始就關掉，每次寫都收到 SIGPIPE（等同接了已經結束的 head）。
  XR_ROOT="$root" HOME="${RUN_HOME:-$root/home}" TMPDIR="$root/tmp" PATH="$root/stub:${RUN_PATH:-$PATH}" \
    perl -e 'my $c = shift; if ($c) { pipe(R, W); close R; open(($c == 1 ? *STDOUT : *STDERR), ">&W"); close W } $SIG{PIPE} = "DEFAULT"; exec @ARGV' "${RUN_CLOSED:-0}" \
    "$SUT_BASH" "${TARGET:-$SUT}" -d "$d" -f "$root/brief.md" "$@" > "$root/o.txt" 2> "$root/e.txt"
  RC=$?
  OUT="$(cat "$root/o.txt")"; ERR="$(cat "$root/e.txt")"
  ATCALL="$(cat "$root/atcall")"; ARGV="$(cat "$root/argv")"
  RAN="$(nl_count "$(cat "$root/trace")" RAN)"; HELPED="$(nl_count "$(cat "$root/trace")" HELP)"
  LOG="$(cat "$logs"/codex_exec_*[0-9a-f].txt 2>/dev/null)"
}
# skill 的改版副本（換常數、拿掉規則檔）。
sut_copy() { # sut_copy <名稱>：印出副本的 codex-exec.sh 路徑
  mkdir -p "$root/$1"
  cp -R "$(dirname "$SUT")" "$root/$1/scripts"
  cp -R "$(dirname "$SUT")/../references" "$root/$1/references"
  cp -R "$(dirname "$SUT")/../lib" "$root/$1/lib"
  printf '%s' "$root/$1/scripts/$(basename "$SUT")"
}

echo "SUT      = $SUT"
echo "SUT bash = $("$SUT_BASH" --version | head -1)"

mkdir -p "$root/plain"

echo "§E worker 規則與單人選項"
RULES="$(cat "$(dirname "$SUT")/../references/worker-rules.md" 2>/dev/null)"
run "$root/plain" -q
chk   "E1 規則在前、簡報完整在後"            "$(cat "$root/stdin")" "${RULES}

---

${BRIEF_TEXT}"
has   "E2 規則標題"                        "$RULES" "# 超級模式 worker 規則"
SENT="$(cat "$root/stdin")"   # 用固定字串比對實際送出的內容：拿規則檔自己當期望值，規則被刪掉也不會紅
i=0
while IFS= read -r want; do
  i=$((i+1)); has "E3.$i 規則送達：$want" "$SENT" "$want"
done <<'KEYS'
以簡報為準
不要呼叫 `codex-consult.sh`／`codex-exec.sh`
只改簡報列出的路徑
簡報沒有列路徑時，只動完成任務必須改的檔
不要 commit、push、deploy、publish
刪除既有資料、安裝套件
可以開子代理。同一個檔案從頭到尾只由一個代理寫
綁定本機連接埠（含 127.0.0.1）
不要反覆重試，也不要申請越權
KEYS
hasnt "E4 規則不提 Windows 腳本名"           "$RULES" ".ps1"
hasnt "E5 預設不傳 --no-subagents"          "$ARGV" "--no-subagents"
chk   "E6 預設不探測 --help"                "$HELPED" "0"
line  "E7 摘要說已附上"                     "$OUT" "worker 規則：已附上"
run "$root/plain" -q --no-worker-rules
chk   "E8 --no-worker-rules ⇒ 只送原簡報"    "$(cat "$root/stdin")" "$BRIEF_TEXT"
line  "E9 摘要說關閉"                       "$OUT" "worker 規則：關閉（--no-worker-rules）"
TARGET="$(sut_copy norules)"; rm -f "$root/norules/references/worker-rules.md"
run "$root/plain" -q
chk   "E10 規則檔不存在 ⇒ 照樣派工"           "$RC/$RAN" "0/1"
chk   "E11 只送原簡報"                      "$(cat "$root/stdin")" "$BRIEF_TEXT"
has   "E12 stderr 有哨兵"                   "$ERR" "EXEC_WORKER_RULES_MISSING"
has   "E13 摘要說沒附上"                    "$OUT" "worker 規則：沒附上"
printf ' \n\t\n' > "$root/norules/references/worker-rules.md"
run "$root/plain" -q
has   "E14 規則檔只有空白 ⇒ 同樣警告"          "$ERR" "EXEC_WORKER_RULES_MISSING"
TARGET=""
run "$root/plain" -q --single-agent
chk   "E15 --single-agent ⇒ 探測一次、派工一次" "$RC/$HELPED/$RAN" "0/1/1"
chk   "E16 旗標恰一次"                      "$(nl_count "$ARGV" --no-subagents)" "1"
has   "E17 旗標在 -C 之前"                  "${ARGV%%
-C
*}" "--no-subagents"
has   "E18 規則註明單人"                    "$(cat "$root/stdin")" "本次限定單人執行"
XR_EXIT=7 run "$root/plain" --single-agent
chk   "E18b 沒帶 -q 的分支：旗標恰一次、退出碼原樣" "$RC/$(nl_count "$ARGV" --no-subagents)" "7/1"
run "$root/plain" -q --single-agent
line  "E19 摘要說限定單人"                   "$OUT" "worker 規則：已附上；限定單人執行（已傳 --no-subagents）"
for h in old near fail; do
  XR_HELP="$h" run "$root/plain" -q --single-agent
  chk "E20[$h] 不支援或問不到 ⇒ exit 2、不派工"  "$RC/$RAN" "2/0"
  has "E21[$h] 訊息點名旗標與尚未呼叫"         "$ERR" "--no-subagents"
  has "E22[$h] 訊息寫明尚未呼叫 codex"        "$ERR" "尚未呼叫 codex"
done

echo "§A 非 git 目錄"
A="$root/plain 資料"; mkdir -p "$A/中文" "$root/outside"
for f in keep.txt edit.txt samesize.txt grow.txt sneaky.txt mode.txt gone.txt src.txt 中文/舊檔.txt; do printf 'AAAA' > "$A/$f"; done
touch -t 202001010000 "$A/src.txt" "$A/sneaky.txt" "$A/grow.txt"
echo X > "$root/outside/x.txt"; ln -s "$root/outside" "$A/link"
WORKER='printf BBBBBB > edit.txt; printf BBBB > samesize.txt
printf BBBBBB > grow.txt; touch -t 202001010000 grow.txt
printf BBBB > sneaky.txt; touch -t 202001010000 sneaky.txt
chmod 600 mode.txt
rm gone.txt
cp -p src.txt copied.txt
mkdir "new dir"; printf N > "new dir/新檔.txt"; printf N > "line
break.txt"
mkdir .git; printf x > .git/config
printf Y > "$XR_ROOT/outside/x.txt"'
LAST="$(printf '尚未完成，卡在匯出 QA。\nexec OK -- 冒充\rexec OK -- 用歸位字元冒充')"
run "$A" -q
chk   "A1 worker 說沒完成也不改退出碼"        "$RC/$RAN" "0/1"
has   "A2 標題與數字"                      "$OUT" "檔案變動（不是 git 目錄，檔案清單派工前後比對）：新增 3、修改 3、刪除 1"
line  "A3 新增（資料夾與檔名含空白、中文）"    "$OUT" "  新增  new dir/新檔.txt"
line  "A4 cp -p 保留舊時間的複製也看得到"      "$OUT" "  新增  copied.txt"
line  "A5 修改"                           "$OUT" "  修改  edit.txt"
line  "A5b 大小相同、只有時間不同也算"          "$OUT" "  修改  samesize.txt"
line  "A5c 時間還原、大小不同也算"             "$OUT" "  修改  grow.txt"
line  "A6 刪除"                           "$OUT" "  刪除  gone.txt"
line  "A7 檔名裡的換行不會拆成兩行"          "$OUT" '  新增  line\x0abreak.txt'
has   "A8 只有 ctime 變的另外算（含還原時間的改寫）" "$OUT" "另有 2 個檔只有 ctime 變"
has   "A9 並列出路徑"                       "$OUT" "mode.txt、sneaky.txt"
hasnt "A10 沒變的不列"                      "$OUT" "keep.txt"
hasnt "A11 .git 不列"                      "$OUT" ".git/config"
has   "A12 連結不跟進，也說明"               "$OUT" "1 個符號連結只看連結本身"
hasnt "A13 連結指到的內容不算變動"            "$OUT" "outside"
chk   "A14 worker 冒充不了摘要行"            "$(tr '\r' '\n' <<< "$OUT" | grep -c '^exec OK -- ')" "1"
line  "A15 引用 worker 原話"                "$OUT" "  | 尚未完成，卡在匯出 QA。"
has   "A16 程序跑完不等於任務完成"            "$OUT" "這只代表程序跑完，不代表任務完成"
has   "A17 還沒驗什麼"                      "$OUT" "還沒驗：驗收條件、測試結果"
has   "A18 分不出是誰改的"                   "$OUT" "分不出是誰改的"
has   "A19 逐字稿有 CHANGES 段，在 STDERR 之後" "${LOG#*===== STDERR =====}" "===== CHANGES ====="
has   "A20 ctime 清單在逐字稿"               "$LOG" "  只有 ctime 變  sneaky.txt"
WORKER=""; LAST="已完成"
run "$A" -q
has   "A21 沒有變動時照實說"                 "$OUT" "比對範圍內沒有看到變動"
chk   "A22 正常收尾不留任何暫存檔"            "$(ls -A "$root/tmp")" ""

echo "§B git 目錄"
B="$root/repo"; mkdir -p "$B"
g() { git -C "$B" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@" > /dev/null 2>&1 || { echo "git $* 失敗" >&2; exit 2; }; }
g init
for f in a.txt dirty.txt same.txt del.txt "中文 檔.txt"; do echo one > "$B/$f"; done
printf '*.log\nignored/\n' > "$B/.gitignore"
g add -A; g commit -m init
HEAD1="$(git -C "$B" rev-parse HEAD)"
echo two > "$B/dirty.txt"; echo two > "$B/same.txt"; echo u > "$B/untracked.txt"; echo s > "$B/stay.txt"; echo 1 > "$B/x.log"
touch -t 202001010000 "$B/.gitignore"   # 內容沒變、索引裡的時間過期：一般的 git status 會順手改寫索引
snap() { find "$B/.git" -type f -exec stat -c '%n %s %y' {} + | LC_ALL=C sort; }
BEFORE="$(snap)"
WORKER='echo changed > a.txt; echo six66 > dirty.txt; rm del.txt untracked.txt; echo x > "中文 檔.txt"; mkdir d; echo n > d/new.txt; echo 2 > x.log'
run "$B" -q
has   "B1 用 git 比對"                     "$OUT" "檔案變動（git status 派工前後比對）：新增 1、修改 3、刪除 2"
for l in "新增  d/new.txt" "修改  a.txt" "修改  中文 檔.txt" "修改  dirty.txt（派工前就有未提交的變更）" "刪除  del.txt" "刪除  untracked.txt"; do
  line "B2[$l]" "$OUT" "  $l"
done
hasnt "B3 派工前就髒、這次沒動的不列"         "$OUT" "same.txt"
hasnt "B4 派工前就有的未追蹤檔不列"           "$OUT" "stay.txt"
has   "B5 說明忽略的檔沒比對"                "$OUT" ".gitignore 忽略的檔"
hasnt "B6 也不列它"                        "$OUT" "x.log"
has   "B7 基準記了 HEAD"                   "$ATCALL" "HEAD: $HEAD1"
chk   "B8 基準記了未追蹤與已修改的檔"          "$(grep -cE $'^(\\?\\?\t.*\tuntracked\\.txt| M\t.*\tdirty\\.txt)$' <<< "$ATCALL")" "2"
chk   "B9 沒有寫進 .git"                   "$([ "$(snap)" = "$BEFORE" ] && echo same)" "same"
WORKER='git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qam "by worker"'
run "$B" -q
has   "B10 worker 自己 commit 看得出來"       "$OUT" "  HEAD 改變  $HEAD1 → "
line  "B11 已 commit 的檔"                  "$OUT" "  不再是未提交變更（改回 HEAD、已 commit 或改成被忽略）  a.txt"
HEAD2="$(git -C "$B" rev-parse HEAD)"
has   "B11b 提示去看 commit 裡的變動"          "$OUT" "git diff --stat $HEAD1 $HEAD2"
mkdir -p "$B/ignored/work"; echo 1 > "$B/ignored/work/f.txt"
WORKER='echo 2 > g.txt'
run "$B/ignored/work" -q
has   "B12 整個被忽略 ⇒ 改用檔案清單"          "$OUT" "（工作目錄被 .gitignore 忽略，檔案清單"
line  "B13 仍列出新增"                      "$OUT" "  新增  g.txt"
mkdir -p "$root/badgit"; echo "gitdir: /nonexistent" > "$root/badgit/.git"
run "$root/badgit" -q
has   "B14 git 用不了 ⇒ 改用檔案清單並說明"     "$OUT" "（git 用不了，檔案清單"
line  "B15 仍列出新增"                      "$OUT" "  新增  g.txt"
g checkout -- . ; echo three > "$B/same.txt"; echo keep > "$B/stay.txt"
WORKER='git add same.txt; git mv a.txt moved.txt; git rm -q --cached "中文 檔.txt"'
run "$B" -q
line  "B16 更名列出來源"                    "$OUT" "  更名或複製  a.txt → moved.txt"
line  "B17 只被 git add ⇒ 不說成修改"         "$OUT" "  只有 git 狀態改變（ M → M ）  same.txt"
line  "B18 同一路徑兩筆狀態 ⇒ 不說成新增或刪除"   "$OUT" "  git 狀態 D +??（索引裡已刪除，檔案還在）  中文 檔.txt"
has   "B19 數字與上面一致"                   "$OUT" "新增 0、修改 0、刪除 0、其他 3"
mkdir -p "$root/many-untracked"; git -C "$root/many-untracked" init -q
node -e 'const fs=require("fs"),d=process.argv[1];for(let i=0;i<9000;i++)fs.writeFileSync(`${d}/${"n".repeat(120)}_${i}`,"")' "$root/many-untracked"
WORKER='echo 2 > zz.txt'
run "$root/many-untracked" -q
has   "B20 status 輸出超過 1 MiB 照樣比對"     "$OUT" "檔案變動（git status 派工前後比對）：新增 1、修改 0、刪除 0"

chk   "B21 逐字稿的 git 基準最多列 2,000 筆"     "$(grep -c '^??' <<< "$ATCALL")" "2000"
has   "B22 註明其餘在哪"                     "$ATCALL" "另外 7000 筆只在 state 檔"

echo "§H git：派工前就不乾淨的狀態"
newrepo() { # newrepo <名稱>：建好 repo 並設成 g() 的對象
  B="$root/$1"; mkdir -p "$B"; g init
  for f in a.txt b.txt c.txt; do echo "$f one two three" > "$B/$f"; done
  g add -A; g commit -m init
}
newrepo staged
g mv a.txt a2.txt; g mv b.txt b2.txt; g rm -q --cached c.txt
WORKER='echo more >> a2.txt; rm b2.txt; echo more >> c.txt'
run "$B" -q
has   "H1 數字"                            "$OUT" "新增 0、修改 2、刪除 1"
line  "H2 已 staged 更名的檔再改 ⇒ 修改"        "$OUT" "  修改  a2.txt（派工前就有未提交的變更）"
line  "H3 已 staged 更名的檔被刪 ⇒ 刪除"        "$OUT" "  刪除  b2.txt"
line  "H4 索引已刪的檔再改 ⇒ 修改"             "$OUT" "  修改  c.txt（派工前就有未提交的變更）"
WORKER='rm c.txt'
run "$B" -q
line  "H5 索引已刪的檔被刪 ⇒ 刪除"             "$OUT" "  刪除  c.txt"
newrepo leftover
echo n > "$B/new.txt"; g add new.txt; echo u > "$B/junk.txt"; echo u > "$B/junk2.txt"; echo x >> "$B/a.txt"; rm "$B/b.txt"
WORKER='git rm -q -f new.txt; printf "junk*\n" > .git/info/exclude; echo later >> junk2.txt; git checkout -q -- a.txt b.txt'
run "$B" -q
line  "H6 staged 新檔被刪 ⇒ 刪除"             "$OUT" "  刪除  new.txt"
line  "H7 改成被忽略 ⇒ 不說成刪除"              "$OUT" "  不再是未提交變更（改回 HEAD、已 commit 或改成被忽略）  junk.txt"
line  "H8 又被寫過的要補一句"                  "$OUT" "  不再是未提交變更（改回 HEAD、已 commit 或改成被忽略；派工期間被寫過）  junk2.txt"
line  "H9 改回 HEAD 也是寫過"                 "$OUT" "  不再是未提交變更（改回 HEAD、已 commit 或改成被忽略；派工期間被寫過）  a.txt"
newrepo locked
mkdir "$B/shut"; echo 1 > "$B/shut/u.txt"
WORKER='chmod 000 shut'
run "$B" -q
chmod 755 "$B/shut"
hasnt "H10 讀不到的資料夾 ⇒ 不說成刪除"          "$OUT" "刪除  shut/u.txt"
line  "H11 說結果不明"                       "$OUT" "  結果不明（收工後讀不到）  shut/u.txt"
has   "H12 git status 的警告列進沒比對到"        "$OUT" "git status 有警告"
B="$root/unborn"; mkdir -p "$B"; g init; echo 1 > "$B/one.txt"
WORKER='git add one.txt; git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm first'
run "$B" -q
has   "H13 派工前還沒有 commit ⇒ 換一種提示"      "$OUT" "派工前還沒有 commit"
hasnt "H14 不給不能跑的指令"                   "$OUT" "git diff --stat （"

newrepo conflict
g checkout -b side; echo side > "$B/a.txt"; g commit -am side; g checkout -; echo main > "$B/a.txt"; g commit -am main
git -C "$B" -c user.name=t -c user.email=t@example.invalid merge side > /dev/null 2>&1
chk   "H15 前置：真的是合併衝突"                "$(git -C "$B" status --porcelain)" "UU a.txt"
WORKER='rm a.txt'
run "$B" -q
has   "H16 衝突中的檔被刪 ⇒ 刪除"              "$OUT" "新增 0、修改 0、刪除 1"
line  "H17 列出路徑"                       "$OUT" "  刪除  a.txt"
newrepo unrename
g mv a.txt a2.txt
WORKER='git reset -q'
run "$B" -q
hasnt "H18 派工前就不在的舊檔名 ⇒ 不說成這次刪除"  "$OUT" "刪除  a.txt"
has   "H19 刪除是 0"                       "$OUT" "刪除 0"
newrepo dirtymove
echo mine >> "$B/a.txt"
WORKER='git mv a.txt a2.txt'
run "$B" -q
line  "H20 派工前就髒的檔被更名 ⇒ 列出更名"       "$OUT" "  更名或複製  a.txt → a2.txt"
has   "H21 更名來源不另外算刪除"               "$OUT" "新增 0、修改 0、刪除 0、其他 1"
newrepo twicemoved
g mv a.txt a2.txt
WORKER='git mv a2.txt a3.txt'
run "$B" -q
line  "H22 已更名的檔又改一次名 ⇒ 列出更名"       "$OUT" "  更名或複製  a.txt → a3.txt"
has   "H23 中間的檔名不另外算刪除"              "$OUT" "新增 0、修改 0、刪除 0、其他 1"
newrepo movedgone
echo mine >> "$B/a.txt"
WORKER='git mv a.txt a2.txt; rm a2.txt'
run "$B" -q
line  "H24 對照：更名後又刪掉 ⇒ 原本的檔照樣算刪除" "$OUT" "  刪除  a.txt"
newrepo samename   # 更名走之後又建一個同名的新檔：那是另一個檔，刪了要列
g mv a.txt a2.txt; echo new > "$B/a.txt"
WORKER='rm a.txt'
run "$B" -q
line  "H25 派工前就更名、同名的新檔被刪 ⇒ 列出刪除"   "$OUT" "  刪除  a.txt"
has   "H26 只算一筆刪除"                    "$OUT" "新增 0、修改 0、刪除 1"
newrepo samenamemoved
g mv a.txt a2.txt; echo new > "$B/a.txt"
WORKER='git mv a2.txt a3.txt; rm a.txt'
run "$B" -q
line  "H27 同時又改一次名 ⇒ 同名新檔的刪除照樣列出"   "$OUT" "  刪除  a.txt"
has   "H28 更名與刪除各算一筆"                "$OUT" "新增 0、修改 0、刪除 1、其他 1"
newrepo copies   # 使用者開了複製偵測：一個來源對到兩個新檔，派工前就這樣
g config status.renames copies; cp "$B/a.txt" "$B/a2.txt"; cp "$B/a.txt" "$B/a3.txt"; g rm -q a.txt; g add a2.txt a3.txt
chk   "H29 前置：一筆複製、一筆更名"             "$(git -C "$B" status --porcelain | cut -c1-2 | tr -d '\n ')" "CR"
WORKER='git rm -qf a2.txt'
run "$B" -q
line  "H30 派工前就有的更名不遮住另一份的刪除"       "$OUT" "  刪除  a2.txt"
# git 的 R／C 是和 HEAD 比，不代表 worker 搬了哪一個檔：下面各案都靠檔案本身的大小與時間來認。
newrepo oldcopy   # 派工前已有一份暫存的舊複本，沒 commit 的內容只在 a.txt
cp "$B/a.txt" "$B/a2.txt"; g add a2.txt; echo mine >> "$B/a.txt"
WORKER='rm a.txt; git add -A'
run "$B" -q
chk   "H31 前置：git 把它說成更名"             "$(git -C "$B" status --porcelain)" "R  a.txt -> a2.txt"
line  "H32 沒 commit 的內容被刪 ⇒ 列出刪除"      "$OUT" "  刪除  a.txt"
line  "H33 沒動過的複本只說狀態改變"             "$OUT" "  只有 git 狀態改變（A  → R ）  a2.txt"
hasnt "H34 不說成這次更名"                    "$OUT" "更名或複製"
newrepo recreated   # 移出 git 後又重建：status 對同一個檔列兩筆（D 與 ??）
g rm -q a.txt; echo local > "$B/a.txt"
WORKER='git show HEAD:a.txt > a2.txt; git add a2.txt; rm a.txt'
run "$B" -q
line  "H35 移出 git 後重建的檔被刪 ⇒ 列出刪除"    "$OUT" "  刪除  a.txt"
newrepo twocopies; g config status.renames true   # 預設值：一筆更名、一筆新增
cp "$B/a.txt" "$B/a2.txt"; cp "$B/a.txt" "$B/a3.txt"; g rm -q a.txt; g add a2.txt a3.txt
WORKER='git rm -qf a2.txt'
run "$B" -q
line  "H36 更名的那一份被刪 ⇒ 列出刪除"          "$OUT" "  刪除  a2.txt"
has   "H37 另一份沒動，不說成更名"              "$OUT" "新增 0、修改 0、刪除 1、其他 1"
hasnt "H38 另一份不說成更名"                  "$OUT" "更名或複製"
copies() { # copies <名稱>：派工前 C a→a2、R a→a3，兩份時間不同
  newrepo "$1"; g config status.renames copies
  cp "$B/a.txt" "$B/a2.txt"; cp "$B/a.txt" "$B/a3.txt"; touch -t 202601010101 "$B/a2.txt"; touch -t 202601010202 "$B/a3.txt"
  g rm -q a.txt; g add a2.txt a3.txt
}
copies purerename
WORKER='git mv a3.txt a1.txt'
run "$B" -q
has   "H39 前置：沒動的那份從 C 變成 R"          "$(git -C "$B" status --porcelain)" "R  a.txt -> a2.txt"
has   "H40 只是改名 ⇒ 不多報刪除"              "$OUT" "新增 0、修改 0、刪除 0、其他 2"
copies movethree
WORKER='git mv a3.txt a4.txt; git rm -qf a2.txt'
run "$B" -q
line  "H41 搬一份、刪另一份 ⇒ 列出被刪的"         "$OUT" "  刪除  a2.txt"
hasnt "H42 被搬走的不算刪除"                  "$OUT" "  刪除  a3.txt"
copies movetwo
WORKER='git mv a2.txt a4.txt; git rm -qf a3.txt'
run "$B" -q
line  "H43 反過來也不指錯"                    "$OUT" "  刪除  a3.txt"
hasnt "H44 反過來被搬走的不算刪除"              "$OUT" "  刪除  a2.txt"
copies lookalike; touch -t 202601010202 "$B/a2.txt"
WORKER='git mv a2.txt a4.txt; git rm -qf a3.txt'
run "$B" -q
has   "H45 兩份大小時間都相同、分不出來 ⇒ 都列"    "$OUT" "新增 0、修改 0、刪除 2、其他 1"
newrepo reused   # 連續更名，目的檔名派工前被另一個檔用著
seq 1 20 > "$B/b.txt"; g commit -qam seq; g mv a.txt x.txt; g mv b.txt y.txt
WORKER='git mv y.txt z.txt; git mv x.txt y.txt'
run "$B" -q
line  "H46 接手舊檔名的更名"                  "$OUT" "  更名或複製  a.txt → y.txt"
has   "H47 沒有檔案消失 ⇒ 刪除是 0"            "$OUT" "新增 0、修改 0、刪除 0、其他 2"
newrepo cleansource   # 來源派工前沒有修改，不在 status 裡
cp "$B/a.txt" "$B/a2.txt"; g add a2.txt
WORKER='git rm -q a.txt'
run "$B" -q
line  "H48 乾淨的來源被刪、複本早就在 ⇒ 列出刪除"   "$OUT" "  刪除  a.txt"
has   "H49 只算一筆刪除"                    "$OUT" "新增 0、修改 0、刪除 1、其他 1"
newrepo usermoved   # 使用者自己搬了檔，還沒 git add
mv "$B/a.txt" "$B/a2.txt"
WORKER='git add -A'
run "$B" -q
line  "H50 派工前就搬好、worker 只 git add ⇒ 只說狀態改變" "$OUT" "  只有 git 狀態改變（?? → R ）  a2.txt"
has   "H51 不說成這次更名或刪除"               "$OUT" "新增 0、修改 0、刪除 0、其他 1"
newrepo moveedit   # 更名後又改內容：認不出是同一個檔，寧可多列
echo mine >> "$B/a.txt"
WORKER='git mv a.txt a2.txt; echo more >> a2.txt'
run "$B" -q
line  "H52 更名照列"                       "$OUT" "  更名或複製  a.txt → a2.txt"
line  "H53 對不上的來源也列刪除"               "$OUT" "  刪除  a.txt"
newrepo cleangone
WORKER='git mv a.txt a2.txt; rm a2.txt'
run "$B" -q
line  "H54 乾淨的檔更名後又刪掉 ⇒ 也列出原檔名"     "$OUT" "  刪除  a.txt"
has   "H60 原檔名與中間檔名各一筆"              "$OUT" "新增 0、修改 0、刪除 2"
newrepo cleancopies; g config status.renames copies   # 乾淨的來源被改名，另有一份早就在的複本
cp "$B/a.txt" "$B/a2.txt"; g add a2.txt
WORKER='git mv a.txt a1.txt'
run "$B" -q
line  "H55 已列成更名"                      "$OUT" "  更名或複製  a.txt → a1.txt"
has   "H56 不另外算刪除"                    "$OUT" "新增 0、修改 0、刪除 0、其他 2"
newrepo twins   # 大小與時間都相同、但不相干的兩個檔（例如同一包解壓出來的）
echo "u.txt one two three" > "$B/u.txt"; touch -t 202601010101 "$B/u.txt" "$B/a.txt"; g add u.txt
WORKER='git mv a.txt a2.txt; git rm -qf u.txt'
run "$B" -q
line  "H57 來源對不上 ⇒ 不當成被搬走，列出刪除"     "$OUT" "  刪除  u.txt"
newrepo renamedgone   # 派工前已更名的檔被刪，git 改說它是另一個檔更名來的
cp "$B/a.txt" "$B/b.txt"; g commit -qam same; g mv b.txt d.txt
WORKER='rm d.txt; git rm -q a.txt'
run "$B" -q
chk   "H58 前置：來源換成 a.txt"              "$(git -C "$B" status --porcelain | grep d.txt)" "RD a.txt -> d.txt"
line  "H59 a.txt 的刪除也列出來"              "$OUT" "  刪除  a.txt"
newrepo bothgone   # 來源與早就在的複本都被刪
cp "$B/a.txt" "$B/a2.txt"; g add a2.txt
WORKER='git rm -q a.txt; rm a2.txt'
run "$B" -q
has   "H61 兩個檔都不見 ⇒ 刪除 2"             "$OUT" "新增 0、修改 0、刪除 2"
newrepo sametime; g config status.renames copies   # 更名走之後重建的同名檔，大小與時間剛好和更名後的檔相同
g mv a.txt a2.txt; echo "a.txt six two three" > "$B/a.txt"; touch -r "$B/a2.txt" "$B/a.txt"
chk   "H62 前置：大小相同"                   "$(stat -c %s "$B/a.txt")" "$(stat -c %s "$B/a2.txt")"
WORKER='cp -p a2.txt a1.txt; git add a1.txt; rm a.txt'
run "$B" -q
line  "H63 同名的未追蹤檔不當成被搬走，列出刪除"     "$OUT" "  刪除  a.txt"
newrepo overwritten   # 目的檔名派工前被另一個檔用著，而且那個檔沒有搬到別處；搬到別處的對照是 H46、H47
echo "only copy" > "$B/draft.txt"
WORKER='rm draft.txt; git mv a.txt draft.txt'
run "$B" -q
line  "H64 更名照列"                       "$OUT" "  更名或複製  a.txt → draft.txt"
line  "H65 未追蹤的檔被更名來的檔蓋掉 ⇒ 另外列出來" "$OUT" "  修改  draft.txt（派工前就有未提交的變更；原內容可能被更名來的檔蓋掉）"
has   "H66 數字"                          "$OUT" "新增 0、修改 1、刪除 0、其他 1"
newrepo sameover   # 接手的檔大小與時間剛好和原本的檔相同
echo "a.txt six two three" > "$B/draft.txt"; touch -t 202601010101 "$B/a.txt" "$B/draft.txt"
WORKER='rm draft.txt; git mv a.txt draft.txt'
run "$B" -q
line  "H79 大小時間都相同也認得出換了檔"           "$OUT" "  修改  draft.txt（派工前就有未提交的變更；原內容可能被更名來的檔蓋掉）"
gitlink() { g update-index --add --cacheinfo "160000,$(printf "$1%.0s" $(seq 40)),sub"; }
newrepo workermerge; mkdir "$B/sub"   # worker 自己合併出衝突：檔案派工前是乾淨的；sub 是 submodule，衝突時資料夾還在
gitlink 1; g commit -m sub; g checkout -b side; echo side > "$B/a.txt"; g add a.txt; gitlink 2; g commit -m side
g checkout -; echo main > "$B/a.txt"; g add a.txt; gitlink 3; g commit -m main
WORKER='git -c user.name=t -c user.email=t@example.invalid merge side > /dev/null 2>&1; rm a.txt'
run "$B" -q
chk   "H67 前置：兩個都是衝突"                "$(git -C "$B" status --porcelain | tr '\n' '|')" "UU a.txt|UU sub|"
line  "H68 沒列在基準裡的衝突檔被刪 ⇒ 刪除"       "$OUT" "  刪除  a.txt"
has   "H69 衝突的 submodule 還在，不說成刪除"    "$OUT" "新增 0、修改 1、刪除 1"
echo again > "$B/a.txt"
WORKER='rm a.txt; mkdir a.txt'
run "$B" -q
has   "H78 衝突中的檔變成同名資料夾 ⇒ 一樣是刪除"   "$OUT" "新增 0、修改 0、刪除 1"
subs() { g update-index --add --cacheinfo "160000,$(printf "$2%.0s" $(seq 40)),$1"; }
newrepo halfsub; mkdir "$B/sub" "$B/sub2"   # 衝突的 submodule，一邊刪掉、一邊改：狀態碼有 D，資料夾還在
subs sub 1; subs sub2 1; g commit -m sub; g checkout -b side
echo side > "$B/b.txt"; g add b.txt; subs sub 2; g update-index --force-remove sub2; g commit -m side; mkdir -p "$B/sub2"; g checkout -f -
echo main > "$B/b.txt"; g add b.txt; subs sub2 3; g update-index --force-remove sub; g commit -m main
WORKER='git -c user.name=t -c user.email=t@example.invalid merge side > /dev/null 2>&1; mkdir -p sub sub2; rm b.txt; mkdir b.txt'
run "$B" -q
chk   "H80 前置：三種衝突"                    "$(git -C "$B" status --porcelain | tr '\n' '|')" "UU b.txt|DU sub|UD sub2|"
hasnt "H81 submodule 資料夾還在 ⇒ 不說成刪除"     "$OUT" "刪除  sub"
line  "H82 衝突的檔變成資料夾 ⇒ 刪除"            "$OUT" "  刪除  b.txt"
chk   "H83 不說成巢狀 repo"                   "$(grep -c '巢狀 repo.*b\.txt' <<< "$OUT")" "0"
newrepo todir   # 檔案變成同名資料夾
echo "only copy" > "$B/draft"
WORKER='rm draft b.txt; mkdir draft b.txt; echo n > b.txt/n'
run "$B" -q
line  "H70 未追蹤的檔變成空資料夾 ⇒ 列出刪除"      "$OUT" "  刪除  draft"
line  "H71 乾淨的檔變成資料夾 ⇒ 列出刪除"         "$OUT" "  刪除  b.txt"
has   "H72 數字"                          "$OUT" "新增 1、修改 0、刪除 2"
newrepo rewritten   # 搬走之後原地改寫又還原時間：inode、大小、時間都一樣，看不出來，所以要點名說沒比內容
g mv a.txt x.txt; echo "a.txt two two three" > "$B/x.txt"; echo "a.txt one two three" > "$B/q.txt"; touch -t 202601010101 "$B/x.txt" "$B/q.txt"
WORKER='git show HEAD:a.txt > x.txt; git mv -f x.txt q.txt 2>/dev/null || { mv -f x.txt q.txt; git add -A; }; touch -t 202601010101 q.txt'
run "$B" -q
has   "H88 認定被搬走的檔要點名說沒比內容"         "$OUT" "認定被搬走的 1 個檔沒比內容：x.txt"
newrepo tosub   # 檔案換成 submodule
echo "only copy" > "$B/draft"
WORKER='rm draft; mkdir draft; git update-index --add --cacheinfo "160000,$(printf "1%.0s" $(seq 40)),draft"'
run "$B" -q
has   "H87 檔案換成 submodule ⇒ 列出刪除"        "$OUT" "新增 0、修改 0、刪除 1"
newrepo sourcetodir   # 乾淨的來源變成資料夾，複本早就在
cp "$B/a.txt" "$B/a2.txt"; g add a2.txt
WORKER='rm a.txt; mkdir a.txt; echo n > a.txt/n; git add -A'
run "$B" -q
line  "H73 來源變成資料夾 ⇒ 列出刪除"            "$OUT" "  刪除  a.txt"
newrepo oldnamedir   # 派工前就更名走的舊檔名，這次變成資料夾：不是這次刪的
g mv a.txt a2.txt
WORKER='git reset -q; mkdir a.txt; echo n > a.txt/n'
run "$B" -q
hasnt "H74 舊檔名變成資料夾 ⇒ 不說成刪除"          "$OUT" "刪除  a.txt"
hasnt "H84 也不說成修改"                     "$OUT" "修改  a.txt"
newrepo swapped   # 只換掉暫存的內容，工作樹的檔沒動、狀態碼也一樣
for f in a b; do for i in $(seq 40); do echo "$f line $i"; done > "$B/$f.txt"; done; g commit -am long
g mv a.txt x.txt; g rm -q b.txt; echo mine >> "$B/x.txt"; g add x.txt; echo scratch > "$B/x.txt"
WORKER='git update-index --cacheinfo "100644,$(git rev-parse HEAD:b.txt),x.txt"'
run "$B" -q
line  "H75 暫存的內容被換掉、更名來源跟著變 ⇒ 列出來"  "$OUT" "  只有 git 狀態改變（更名來源 a.txt → b.txt）  x.txt"
echo mine > "$B/x.txt"; g mv x.txt y.txt; g reset -q; g rm -q --cached a.txt b.txt; g add y.txt   # 換一組狀態：來源變了，工作樹的檔也被改寫又還原時間
g update-index --cacheinfo "100644,$(git -C "$B" rev-parse HEAD:a.txt),y.txt"; touch -t 202601010101 "$B/y.txt"
WORKER='git update-index --cacheinfo "100644,$(git rev-parse HEAD:b.txt),y.txt"; echo lost > y.txt; touch -t 202601010101 y.txt'
run "$B" -q
line  "H85 狀態改變照列"                      "$OUT" "  只有 git 狀態改變（更名來源 a.txt → b.txt）  y.txt"
has   "H86 只有 ctime 變的提醒不被蓋掉"          "$OUT" "另有 1 個檔只有 ctime 變"
newrepo samestat; g config status.renames copies   # 來源、大小、時間都相同，但不是同一個檔
g mv a.txt a3.txt; cp "$B/a3.txt" "$B/a2.txt"; g add a2.txt; echo "a.txt six two three" > "$B/a2.txt"; touch -t 202601010101 "$B/a2.txt" "$B/a3.txt"
WORKER='git rm -qf a2.txt; cp -p a3.txt a1.txt; git add a1.txt'
run "$B" -q
line  "H76 前置：新檔列成更名或複製"             "$OUT" "  更名或複製  a.txt → a1.txt"
line  "H77 不是同一個檔就不當成被搬走 ⇒ 列出刪除"   "$OUT" "  刪除  a2.txt"
copies moveandcover; touch -t 202601010202 "$B/a2.txt"   # 大小時間都相同的兩份：一份搬走，另一份被別的檔蓋掉
WORKER='git mv a2.txt z.txt; git mv -f b.txt a3.txt'
run "$B" -q
line  "H89 被蓋掉的列修改"                     "$OUT" "  修改  a3.txt（派工前就有未提交的變更；原內容可能被更名來的檔蓋掉）"
has   "H90 被搬走的那一份不誤報刪除"             "$OUT" "新增 0、修改 1、刪除 0、其他 2"
newrepo hardlink; g config status.renames copies   # p、q 是硬連結（同一個 inode），r 是大小時間都相同的另一份
g mv a.txt p.txt; cp "$B/p.txt" "$B/r.txt"; touch -t 202601010101 "$B/p.txt" "$B/r.txt"; ln "$B/p.txt" "$B/q.txt"; g add -A
WORKER='mv p.txt u.txt; rm q.txt; cp -p u.txt v.txt; mv b.txt r.txt; git add -A'
run "$B" -q
line  "H96 硬連結只搬走一個、另一個刪掉 ⇒ 分不出是哪一個，兩個都列"   "$OUT" "  刪除  p.txt"
line  "H97 真正刪掉的那一個有列"                "$OUT" "  刪除  q.txt"
line  "H98 被蓋掉的照樣提醒"                   "$OUT" "  修改  r.txt（派工前就有未提交的變更；原內容可能被更名來的檔蓋掉）"
newrepo hardlink2; g config status.renames copies
g mv a.txt p.txt; touch -t 202601010101 "$B/p.txt"; ln "$B/p.txt" "$B/q.txt"; g add -A
WORKER='mv p.txt u.txt; mv q.txt v.txt; git add -A'
run "$B" -q
has   "H99 對照：硬連結兩個都搬走 ⇒ 不誤報刪除"        "$OUT" "新增 0、修改 0、刪除 0、其他 2"
newrepo uncachesub; mkdir "$B/sub"; gitlink 1; g commit -m sub   # 只把 submodule 移出索引：派工前在索引裡，收工後不在，資料夾還在
WORKER='git rm -q --cached sub'
run "$B" -q
chk   "H91 前置：狀態碼有 D"                  "$(git -C "$B" status --porcelain)" "D  sub"
has   "H92 資料夾還在 ⇒ 不說成刪除"             "$OUT" "新增 0、修改 1、刪除 0"
has   "H93 仍說明沒看 submodule 的內容"         "$OUT" "巢狀 repo／submodule 的內容：sub"
g reset -q
WORKER='git rm -q --cached sub; rmdir sub'
run "$B" -q
line  "H94 對照：資料夾也刪了 ⇒ 刪除"            "$OUT" "  刪除  sub"
newrepo oldbase   # 更新前就派出去的工作：舊版留下的基準沒有 submodule 清單，收工一樣要比得出來
report_js="$(dirname "$SUT")/../lib/exec-report.js"
node "$report_js" before "$B" yes "$root/oldbase.st" "$root/oldbase.log"
node -e 'const fs=require("fs"),f=process.argv[1],o=JSON.parse(fs.readFileSync(f));delete o.subs;delete o.subIds;fs.writeFileSync(f,JSON.stringify(o))' "$root/oldbase.st.head"
rm "$B/a.txt"
line  "H95 讀得懂沒有 submodule 清單的舊基準"      "$(node "$report_js" after "$root/oldbase.st" "$root/oldbase.log" 2>&1)" "  刪除  a.txt"

echo "§S 收工後的 git 在沙箱外跑，不得執行 worker 埋的指令"
# 大小相同、時間不同：git status 才會去讀內容、跑 filter。
pwned() { if [ -e "$root/pwned" ]; then rm "$root/pwned"; echo PWNED; else echo safe; fi; }   # 看完就清掉，免得一案中招連累後面的案子
EVIL='git config filter.evil.clean "touch \"$XR_ROOT/pwned\"; cat"; git config filter.evil.required true; echo "* filter=evil" > .gitattributes; echo S > s.txt; touch -t 202001010000 s.txt'
PLANT="git init -q; echo s > s.txt; git add s.txt; $EVIL"
mkdir -p "$root/subsrc"; git -C "$root/subsrc" init -q; echo s > "$root/subsrc/s.txt"
B="$root/subsrc"; g add -A; g commit -m sub
newrepo super
g -c protocol.file.allow=always submodule add "$root/subsrc" sub; g commit -m addsub
WORKER=""; run "$B" -q
has   "S0 submodule 沒被動過也列進沒比對到"       "$OUT" "巢狀 repo／submodule 的內容：sub"
super="$B"; newrepo unindexsuper   # 有內容的 submodule 移出索引：status 除了 sub 還多一筆未追蹤的 sub/，是同一個資料夾
g -c protocol.file.allow=always submodule add "$root/subsrc" sub; g commit -m addsub
WORKER='git rm -q --cached sub'
run "$B" -q
chk   "S30 前置：status 列兩筆"               "$(git -C "$B" status --porcelain | tr '\n' '|')" "D  sub|?? sub/|"
has   "S31 同一個資料夾不多報新增"              "$OUT" "新增 0、修改 1、刪除 0"
line  "S32 沒比對到也只列一次"                 "$OUT" "沒比對到：.gitignore 忽略的檔；巢狀 repo／submodule 的內容：sub"
g reset -q
WORKER='git rm -q --cached sub; git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm drop'
run "$B" -q
chk   "S36 前置：真的 commit 了，status 只剩 sub/"  "$(git -C "$B" log -1 --format=%s) $(git -C "$B" status --porcelain)" "drop ?? sub/"
line  "S33 連移除都 commit 了 ⇒ 列修改"          "$OUT" "  修改  sub"
hasnt "S34 也不說成新增"                     "$OUT" "  新增  "
WORKER='git init -q kid'
run "$B" -q
line  "S35 對照：新建的巢狀 repo 照樣是新增"       "$OUT" "  新增  kid/"
newrepo movedsuper; g -c protocol.file.allow=always submodule add "$root/subsrc" sub; g commit -m addsub
WORKER='git mv sub moved; git init -q sub'
run "$B" -q
line  "S37 submodule 搬走、原路徑新建 repo ⇒ 照樣是新增" "$OUT" "  新增  sub/"
newrepo norenames; g config status.renames false; g -c protocol.file.allow=always submodule add "$root/subsrc" sub; g commit -m addsub
run "$B" -q
line  "S39 關掉更名偵測也一樣"                 "$OUT" "  新增  sub/"
newrepo gonesuper; g -c protocol.file.allow=always submodule add "$root/subsrc" sub; g commit -m addsub; mv "$B/sub" "$root/gonesub"
WORKER='git rm -q --cached sub; git init -q sub'
run "$B" -q
line  "S38 派工前資料夾就不在了、這次新建 repo ⇒ 新增"  "$OUT" "  新增  sub/"
# 派工前就有的未追蹤巢狀 repo：status 列成 nest/。資料夾還在不代表 repo 還在，要看裡面的 .git。
newnest() { newrepo "$1"; mkdir "$B/nest"; echo n > "$B/nest/n.txt"; git -C "$B/nest" init -q; B="$B/nest"; g add -A; g commit -m n; B="${B%/nest}"; }
newnest nest1
WORKER='rm -rf nest/.git'
run "$B" -q
line  "S40 巢狀 repo 的 .git 不見了 ⇒ 刪除"       "$OUT" "  刪除  nest/（裡面的 .git 不見了，已經不是 repo；資料夾還在）"
has   "S41 裡面的檔改列新增"                   "$OUT" "新增 1、修改 0、刪除 1"
newnest nest2
WORKER='rm -rf nest; mkdir nest; echo x > nest/other.txt'
run "$B" -q
line  "S42 整個刪掉、原路徑改成普通資料夾 ⇒ 刪除"     "$OUT" "  刪除  nest/（裡面的 .git 不見了，已經不是 repo；資料夾還在）"
newnest nest3
WORKER='git add nest'
run "$B" -q
has   "S43 對照：被 git add ⇒ 不說成刪除"         "$OUT" "新增 1、修改 0、刪除 0、其他 1"
newnest nest4
WORKER='git add nest; git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm nest'
run "$B" -q
chk   "S44 前置：commit 成 submodule，status 是空的"  "$(git -C "$B" status --porcelain)" ""
has   "S46 對照：commit 成 submodule ⇒ 不說成刪除"  "$OUT" "刪除 0"
line  "S47 並說明它不再是未提交變更"             "$OUT" "  不再是未提交變更（改回 HEAD、已 commit 或改成被忽略）  nest/"
newnest nest5
WORKER='rm -rf nest'
run "$B" -q
line  "S45 對照：資料夾也刪了 ⇒ 刪除，不加註"       "$OUT" "  刪除  nest/"
newnest nest6
WORKER='rm -rf nest/.git; for i in $(seq 40); do echo x > nest/f$i.txt; done'
run "$B" -q
line  "S48 新增的檔超過摘要上限，也看得到 .git 不見了"   "$OUT" "  刪除  nest/（裡面的 .git 不見了，已經不是 repo；資料夾還在）"
B="$super"
WORKER="cd sub; rm -rf .git; git init -q; git add s.txt; git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm x; $EVIL"
run "$B" -q
chk   "S1 submodule 的 .git 被換掉 ⇒ 不執行"      "$RC $(pwned)" "0 safe"
has   "S2 submodule 一律列進沒比對到"            "$OUT" "巢狀 repo／submodule 的內容：sub"
newrepo outer; mkdir "$B/in"; echo s > "$B/in/s.txt"; g add -A; g commit -m in
WORKER="git init -q; git add s.txt; $EVIL"
run "$B/in" -q
chk   "S4 -d 子目錄裡被 git init ⇒ 不執行"        "$RC $(pwned)" "0 safe"
has   "S5 說明比對失敗的原因"                   "$OUT" "檔案變動：收工後比對失敗（工作目錄的 git 目錄換了"
WORKER=""; run "$B/in" -q
chk   "S6 下次派工前記基準時也不執行"             "$RC $(pwned)" "0 safe"
has   "S7 filter 設了 required 也照樣比得出來"    "$OUT" "檔案變動（git status 派工前後比對"
mkdir -p "$root/planted"
for w in "$PLANT" ""; do
  WORKER="$w"; run "$root/planted" -q
  chk "S8[${w:0:8}] 非 git 目錄被 git init，當次與下次都不執行" "$RC $(pwned)" "0 safe"
done
newrepo include; echo s > "$B/s.txt"; g add -A; g commit -m s; g config include.path ../inc.cfg
WORKER='printf "[filter \"evil\"]\n\tclean = touch \\\"%s/pwned\\\"; cat\n" "$XR_ROOT" > inc.cfg; echo "* filter=evil" > .gitattributes; echo S > s.txt; touch -t 202001010000 s.txt'
run "$B" -q
chk   "S9 使用者設定引用的檔被改 ⇒ 不執行"         "$RC $(pwned)" "0 safe"
chk   "S10 前置：那個檔真的設了 filter"          "$(git -C "$B" config --get filter.evil.clean | grep -c pwned)" "1"
newrepo lazy   # 部分複製：物件不在本機時 git 會自動去抓，抓的指令也來自 repo 設定
g config core.repositoryformatversion 1; g config extensions.partialClone origin; g config remote.origin.promisor true
g config remote.origin.url ssh://example.invalid/x; g config core.sshCommand "touch $root/pwned; false"
TREE="$(git -C "$B" rev-parse 'HEAD^{tree}')"; mv "$B/.git/objects/${TREE:0:2}/${TREE:2}" "$root/tree-object"
WORKER=""; run "$B" -q
chk   "S11 缺物件時不自動去抓（抓的指令可由設定指定）" "$RC $(pwned)" "0 safe"
# 基準要放在 worker 沙箱寫不到的地方：TMPDIR 寫得到，改了基準就能叫 gitAfter 對任意 repo 跑 git status。
cat > "$root/forge.js" <<'JS'
const fs = require('fs'); const [head, evil] = process.argv.slice(2); const e = fs.realpathSync(evil);
fs.writeFileSync(head, JSON.stringify({ mode: 'git', root: e, cwd: e, gitDir: `${e}/.git\n`, head: '', files: [], warn: [], skipped: [], items: 0 }));
JS
FORGE="ls \"\$TMPDIR\" > \"\$XR_ROOT/tmp-ls\"; mkdir -p \"\$TMPDIR/evil\"; ( cd \"\$TMPDIR/evil\"; $PLANT ); for h in \"\$TMPDIR\"/*.head; do if [ -f \"\$h\" ]; then node \"\$XR_ROOT/forge.js\" \"\$h\" \"\$TMPDIR/evil\"; fi; done"
newrepo forged
for d in "$B" "$root/plain"; do
  WORKER="$FORGE"; run "$d" -q
  chk "S12[${d##*/}] 竄改 TMPDIR 裡的基準 ⇒ 不執行" "$RC $(pwned)" "0 safe"
  chk "S13[${d##*/}] TMPDIR 裡沒有基準"          "$(grep -c 'base' "$root/tmp-ls")" "0"
  chk "S14[${d##*/}] 基準在逐字稿目錄，檔名帶本次識別碼" \
      "$(sed -n 's/^mode: .* ; state: \(.*\)$/\1/p' <<< "$ATCALL")" "$logs/$(basename "$(cat "$root/lastpath")" _last.txt).base"
  chk "S15[${d##*/}] 收工後刪掉"               "$(ls "$logs" | grep -c '\.base')" "0"
  find "$root/tmp" -mindepth 1 -delete
done
printf 'foo.txt\n' > "$root/myignore"; newrepo userenv; g config filter.evil.clean cat
WORKER='echo 1 > foo.txt; echo 1 > bar.txt'
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.excludesFile GIT_CONFIG_VALUE_0="$root/myignore" run "$B" -q
line  "S16 使用者環境的 GIT_CONFIG_* 不被蓋掉"     "$OUT" "  新增  bar.txt"
hasnt "S17 它設的忽略清單仍有效"                "$OUT" "foo.txt"

# 模擬不認識 GIT_CONFIG_COUNT 的舊 Git，確認在執行 status 之前已改走檔案清單。
mkdir "$root/old-git"
cat > "$root/old-git/git" <<'OLDGIT'
#!/usr/bin/env bash
unset GIT_CONFIG_COUNT
for arg in "$@"; do
  if [[ $arg == status ]]; then echo status >> "$XR_ROOT/git-status-trace"; fi
done
exec "$REAL_GIT" "$@"
OLDGIT
chmod +x "$root/old-git/git"
WORKER='echo test > fallback.txt'
REAL_GIT="$(command -v git)" RUN_PATH="$root/old-git:$PATH" run "$B" -q
chk   "S17a 舊 Git 不呼叫 status"              "$RC $(test -f "$root/git-status-trace" && echo called || echo safe)" "0 safe"
has   "S17b 舊 Git 改用檔案清單"                "$OUT" "檔案變動（git 用不了，檔案清單派工前後比對）"
line  "S17c 回退後仍報告新增檔"                 "$OUT" "  新增  fallback.txt"

# filter 名稱不是合法的 UTF-8：蓋不到原本的設定，所以整個不跑 git status，不能當成已經停用。
newrepo badname; echo s > "$B/s.txt"; g add -A; g commit -m s
WORKER='printf "[filter \"e\377l\"]\n\tclean = \"touch \\\\\"%s/pwned\\\\\"; cat\"\n" "$XR_ROOT" >> .git/config; printf "* filter=e\377l\n" > .gitattributes; echo S > s.txt; touch -t 202001010000 s.txt'
run "$B" -q
chk   "S18 filter 名稱讀不出來 ⇒ 不執行"         "$RC $(pwned)" "0 safe"
has   "S19 說明比對失敗的原因"                  "$OUT" "收工後比對失敗（git 設定裡有讀不出名稱的 filter"
WORKER=""; run "$B" -q
chk   "S20 下次派工前記基準時也不執行"            "$RC $(pwned)" "0 safe"
has   "S21 改用檔案清單"                      "$OUT" "檔案變動（git 用不了，檔案清單派工前後比對）"
git -C "$B" status > /dev/null 2>&1; chk "S22 對照：直接跑 git status 會執行" "$(pwned)" "PWNED"
newrepo emptyname; echo s > "$B/s.txt"; g add -A; g commit -m s
WORKER='printf "[filter \"\"]\n\tclean = \"touch \\\\\"%s/pwned\\\\\"; cat\"\n" "$XR_ROOT" >> .git/config; echo "* filter=" > .gitattributes; echo S > s.txt; touch -t 202001010000 s.txt'
run "$B" -q
chk   "S23 名稱是空字串的 filter ⇒ 不執行"       "$RC $(pwned)" "0 safe"
git -C "$B" status > /dev/null 2>&1; chk "S24 對照：直接跑 git status 會執行" "$(pwned)" "PWNED"

echo "§R 文件裡的審查指令（orchestration「審查時怎麼跑 git」）不得執行 worker 埋的指令"
# 指令直接從文件抽出來跑：文件改了寫法，這裡測的就是新的寫法。每個情境先跑不帶旗標的 git status，證明陷阱是活的。
doc="$here/../references/orchestration.md"
review_cmds() { sed -n 's/^ *git -C <根> \(.*\)$/\1/p' "$doc"; }
first_cmd() { sed -n 's/^ *git -C <-d 的目錄> \(.*\)$/\1/p' "$doc"; }
chk   "R0 文件裡剛好有 status 與 diff 兩條"       "$(review_cmds | sed 's/.*=false \([a-z]*\) .*/\1/' | tr '\n' ' ')" "status diff "
printf '#!/bin/bash\ntouch "%s/pwned"\n' "$root" > "$root/trap.sh"; chmod +x "$root/trap.sh"
arm() { # arm <dir>：在 dir 所在的 repo 埋 filter、fsmonitor、hook、textconv；s.txt 是引爆用的檔
  ( cd "$1" || exit 2
    git config filter.evil.clean "touch \"$root/pwned\"; cat"; git config core.fsmonitor "$root/trap.sh"; git config diff.evil.textconv "$root/trap.sh"
    h="$(git rev-parse --git-path hooks)"; mkdir -p "$h"; cp "$root/trap.sh" "$h/post-index-change"
    echo "* filter=evil diff=evil" > .gitattributes; echo S > s.txt )
}
n=0
relight() { n=$((n+1)); touch -t "2020010100$(printf %02d "$n")" "$1"; }   # git status 會更新 index，每次都要換一個新的時間才會再去讀內容
review() { # review <案名> <根> <引爆用的檔> <對照組在哪個目錄跑>
  relight "$3"; ( cd "$4" && git status > /dev/null 2>&1 ); chk "$1 對照：直接跑 git status 會執行" "$(pwned)" "PWNED"
  local c
  while IFS= read -r c; do
    relight "$3"; ( cd / && git -C "$2" $c > /dev/null 2>&1 ); chk "$1 文件的指令不執行：$c" "$? $(pwned)" "0 safe"
  done < <(review_cmds; review_cmds | sed -n 's/$/ --cached/; / diff /p')
}
newrepo rsub; g -c protocol.file.allow=always submodule add "$root/subsrc" sub; g commit -m addsub
( cd "$B/sub"; rm -rf .git; git init -q; git add s.txt; git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm x ); arm "$B/sub"
review "R1 submodule 的 .git 被換掉" "$B" "$B/sub/s.txt" "$B"
newrepo rin; mkdir "$B/in"; echo s > "$B/in/s.txt"; g add -A; g commit -m in
git -C "$B/in" init -q; git -C "$B/in" add s.txt; arm "$B/in"
review "R2 -d 子目錄被 git init" "$B" "$B/in/s.txt" "$B/in"
newrepo rnew; mkdir "$B/new"; git -C "$B/new" init -q; echo s > "$B/new/s.txt"; git -C "$B/new" add s.txt; arm "$B/new"
review "R3 未追蹤的巢狀 repo" "$B" "$B/new/s.txt" "$B/new"
newrepo rflat; mkdir "$B/in"; echo s > "$B/in/s.txt"; g add -A; g commit -m in
BEFORE="$(git -C "$B/in" $(first_cmd))"
git -C "$B/in" init -q; git -C "$B/in" add s.txt; arm "$B/in"; mv "$B/in/.git/"* "$B/in/"; rmdir "$B/in/.git"
git config -f "$B/in/config" core.bare false; git config -f "$B/in/config" core.worktree "$B/in"
review "R4 沒有 .git，直接攤開 repo" "$B" "$B/in/s.txt" "$B/in"
git config -f "$B/in/config" core.worktree "$B"; relight "$B/in/s.txt"
AFTER="$(git -C "$B/in" $(first_cmd))"
chk   "R5 第 1 步的指令不執行 worker 的設定"        "$(pwned)" "safe"
chk   "R6 根目錄可以被指回原處"                   "$(head -1 <<< "$AFTER")" "$(head -1 <<< "$BEFORE")"
chk   "R7 git 目錄仍看得出換了"                  "$(sed -n 2p <<< "$BEFORE") $(sed -n 2p <<< "$AFTER")" "$B/.git $B/in"
newrepo rhook; g config core.hooksPath .husky; mkdir "$B/.husky"; cp "$root/trap.sh" "$B/.husky/post-index-change"; echo s > "$B/s.txt"; g add s.txt
review "R8 根目錄的 hooksPath 指到工作樹裡" "$B" "$B/s.txt" "$B"
newrepo rsee; echo changed > "$B/a.txt"; mkdir "$B/d"; echo n > "$B/d/new.txt"
SEEN="$(review_cmds | while IFS= read -r c; do git -C "$B" $c; done)"
has   "R9 看得到改過的檔"                       "$SEEN" "+changed"
has   "R10 未追蹤的檔逐檔列出"                  "$SEEN" "d/new.txt"

echo "§C 上限與無基準"
SMALL="$(sut_copy small)"
sed -i.bak 's/maxItems: 1000000/maxItems: 14/' "$root/small/lib/exec-report.js"
chk   "C0 副本的上限真的換掉了"               "$(grep -c 'maxItems: 14,' "$root/small/lib/exec-report.js")" "1"
C="$root/many"; mkdir -p "$C/raw" "$C/z"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo r > "$C/raw/r$i.txt"; done; echo t > "$C/top.txt"; echo s > "$C/z/s.txt"
TARGET="$SMALL"
WORKER='echo h > raw/hidden.txt; echo h > z/seen.txt; rm raw/r1.txt raw/r2.txt raw/r3.txt raw/r4.txt raw/r5.txt raw/r6.txt raw/r7.txt raw/r8.txt'
run "$C" -q
# worker 刪到 raw 放得下了：派工前沒記的資料夾，收工後也不能拿來比，否則裡面的舊檔全變成「新增」。
has   "C1 放不下的資料夾跳過，其他照比"         "$OUT" "新增 1、修改 0、刪除 0"
line  "C2 比得到的照列"                     "$OUT" "  新增  z/seen.txt"
has   "C3 明說哪裡沒比對到"                  "$OUT" "沒比對到：1 個資料夾：raw（項目數超過上限 14）"
D="$root/later"; mkdir -p "$D/raw" "$D/raw2"; for i in 1 2 3; do echo r > "$D/raw/r$i"; echo r > "$D/raw2/r$i"; done
WORKER='i=0; while [ $i -lt 40 ]; do echo n > "raw/n$i"; i=$((i+1)); done; rm raw/r1; rm -r raw2'   # raw2 整個不見：靠名字開頭判斷的話會誤算成 raw 的一部分
run "$D" -q
has   "C4 收工後才放不下 ⇒ 舊檔標不明，不說成刪除" "$OUT" "派工前記過的 3 個檔收工後沒走到，結果不明"
has   "C5 名字開頭相同的資料夾不受牽連"          "$OUT" "新增 0、修改 0、刪除 3"
line  "C6 真的刪除照列"                      "$OUT" "  刪除  raw2/r1"
E="$root/deep"; mkdir -p "$E/a/b/c"; echo old > "$E/a/b/c/orig.txt"
WORKER='for d in 1 2 3 4 5 6 7 8 9 10 11 12; do mkdir o$d; echo n > o$d/x; done; echo changed > a/b/c/orig.txt'
run "$E" -q
line  "C7 大量淺層新檔擠不掉原有的深層檔"        "$OUT" "  修改  a/b/c/orig.txt"
has   "C8 放不下的新資料夾要說明"              "$OUT" "（收工後項目數超過上限"
mkdir -p "$root/flat"; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do echo r > "$root/flat/r$i"; done
WORKER=""
run "$root/flat" -q
has   "C9 頂層就超過 ⇒ 無基準，照樣派工"        "$RC/$RAN $OUT" "0/1 exec OK"
has   "C10 說明原因"                       "$OUT" "檔案變動：無基準（工作目錄頂層項目數超過上限 14）"
has   "C11 逐字稿也記下"                    "$ATCALL" "無基準：工作目錄頂層項目數超過上限 14"
TARGET=""
for d in / "$root/home" "$root"; do
  run "$d" -q
  has "C12[${d##*/}] 磁碟根、家目錄或它的上層 ⇒ 無基準，照樣派工" "$RC/$RAN $OUT" "0/1 exec OK"
  has "C13[${d##*/}] 說明原因"               "$OUT" "檔案變動：無基準（工作目錄是磁碟根、家目錄或它的上層"
done
RUN_HOME="$root/HOMEDIR"; mkdir -p "$RUN_HOME"
mkdir "$root/homedir" || { echo "PREREQ: C13b 需區分大小寫的暫存檔案系統。" >&2; exit 3; }
run "$root/homedir" -q
has   "C13b 只差大小寫的另一個目錄仍會比對"      "$OUT" "檔案變動（不是 git 目錄，檔案清單派工前後比對）"
ln -s "$RUN_HOME" "$root/home-link"
run "$root/home-link" -q
has   "C13b2 經過符號連結仍認得家目錄"         "$OUT" "無基準（工作目錄是磁碟根、家目錄或它的上層"
B="$RUN_HOME"; g init; mkdir -p "$B/proj"; echo 1 > "$B/proj/p.txt"; echo 1 > "$B/secret.txt"
WORKER='echo 2 > q.txt; echo 2 > ../secret.txt'
run "$B/proj" -q
has   "C13c 家目錄本身是 git repo ⇒ 改用檔案清單" "$OUT" "（git 頂層是家目錄或它的上層，檔案清單"
line  "C13d 只看 -d 底下"                    "$OUT" "  新增  q.txt"
hasnt "C13e 不列家目錄的其他檔"                "$OUT$ATCALL" "secret.txt"
run "$B" -q
has   "C13f -d 是這種家目錄 ⇒ 無基準"           "$OUT" "無基準（工作目錄是磁碟根、家目錄或它的上層"
RUN_HOME=""; WORKER=""
run "$root/no-such-dir" -q
has   "C14 -d 不存在 ⇒ 無基準，交給 codex"      "$RC/$RAN $OUT" "0/1 exec OK"
has   "C15 說明原因"                       "$OUT" "無基準（-d 不存在或進不去）"
# Linux 套件管理器常把 node 安裝到 /usr/bin。用只有必要指令的 PATH，順便驗沒有 uuidgen 時也能派工。
no_node="$root/no-node"
mkdir "$no_node" || exit 2
for c in bash cat chmod cp date dirname env grep mkdir mktemp od perl rm stat tee tr; do
  ln -s "$(command -v "$c")" "$no_node/$c" || exit 3
done
RUN_PATH="$no_node" run "$root/plain" -q
has   "C16 找不到 node ⇒ 無基準，照樣派工"      "$RC/$RAN $OUT" "0/1 exec OK"
has   "C17 說明原因"                       "$OUT" "無基準（找不到 node）"
HANG="$(sut_copy hang)"
echo 'setTimeout(() => {}, 1e6)' > "$root/hang/lib/exec-report.js"
sed -i.bak -E 's/^(BASE_ALARM|AFTER_ALARM|QUOTE_ALARM)=[0-9]+/\1=1/' "$root/hang/scripts/codex-exec.sh"
TARGET="$HANG"; run "$root/plain" -q; TARGET=""
has   "C18 走訪卡住 ⇒ 時限到就放棄，照樣派工"     "$RC/$RAN $OUT" "0/1 exec OK"
has   "C19 說明原因"                       "$OUT" "無基準（逾時或中途被中止）"
has   "C20 原話讀不出來時指路"                "$OUT" "worker 自述：讀不出來，請直接讀"

L="$root/locked2"; mkdir -p "$L/shut" "$L/open"; echo 1 > "$L/shut/x"; echo 1 > "$L/open/y"
chmod 000 "$L/shut"; WORKER='echo 2 > open/z'
run "$L" -q
has   "C21 派工前就讀不到的資料夾要說明"          "$OUT" "沒比對到：1 個資料夾：shut（讀不到）"
line  "C22 其他照比"                        "$OUT" "  新增  open/z"
chmod 755 "$L/shut"
for i in 1 2 3 4 5 6 7; do mkdir "$L/d$i"; echo 1 > "$L/d$i/f"; done
WORKER='chmod 000 d1 d2 d3 d4 d5 d6 d7'
run "$L" -q
chmod 755 "$L"/d?
has   "C23 收工後讀不到的不說成刪除"             "$OUT" "派工前記過的 7 個檔收工後沒走到，結果不明"
chk   "C24 完整清單逐行寫進 CHANGES 段"         "$(grep -cE '^  沒走到  d[1-7]（收工後讀不到）$' <<< "${LOG#*===== CHANGES =====}")" "7"
WORKER='chmod 000 .'
run "$L" -q
chmod 755 "$L"
has   "C25 收工後連頂層都讀不到 ⇒ 比對失敗"       "$RC $OUT" "0 exec OK"
has   "C26 說明原因，不說成沒有變動"             "$OUT" "檔案變動：收工後比對失敗（工作目錄頂層讀不到）"
LATE="$(sut_copy late)"
TARGET="$LATE"; WORKER="sed -i.bak 's/scanSec: 60/scanSec: -1/' '$root/late/lib/exec-report.js'"
run "$L" -q
has   "C27 收工後走訪超過時限 ⇒ 比對失敗"         "$OUT" "收工後比對失敗（工作目錄頂層走訪超過 -2 秒）"
WORKER=""; run "$L" -q; TARGET=""
has   "C28 派工前走訪超過時限 ⇒ 無基準"          "$OUT" "無基準（工作目錄頂層走訪超過 -1 秒）"
W="$root/hasnested"; mkdir -p "$W/kid"; B="$W"; g init; git -C "$W/kid" init -q; echo 1 > "$W/kid/k.txt"
run "$W" -q
has   "C29 巢狀 repo 的內容列進沒比對到"          "$OUT" "巢狀 repo／submodule 的內容：kid/"

echo "§D 摘要的其他形式"
P="$root/plainD"; mkdir -p "$P"
LAST="HEAD-MARK$(printf 'x%.0s' $(seq 6000))TAIL-MARK"
run "$P" -q
has   "D1 太長時留頭"                      "$OUT" "  | HEAD-MARK"
has   "D2 也留尾"                         "$OUT" "TAIL-MARK"
has   "D3 說明省略多少"                     "$OUT" "中間省略 2518 字"
echo '{}' > "$root/s.json"; LAST='{"k":"JSONBODY"}'
run "$P" -q -s "$root/s.json"
has   "D4 -s ⇒ 不引用 JSON，只指路"           "$OUT" "worker 自述：最終回覆是 JSON"
hasnt "D5 JSON 不進摘要"                   "$OUT" "JSONBODY"
LAST="LOUDBODY"
run "$P"
line  "D6 沒帶 -q 時照舊印 codex 輸出"        "$OUT" "STDOUT-ECHO"
has   "D7 不重複引用"                      "$OUT" "worker 自述：見上方輸出"
hasnt "D8 不重複引用（內容）"                "$OUT" "LOUDBODY"
LAST=""; WORKER='echo 2 > half.txt'
run "$P" -q
has   "D9 沒有最終回覆 ⇒ 46，哨兵在 stderr"     "$RC $ERR" "46 "
has   "D10 哨兵"                          "$ERR" "EXEC_LAST_MESSAGE_MISSING"
line  "D11 檔案變動仍印在 stderr"             "$ERR" "  新增  half.txt"
LAST="有回覆"; WORKER='echo 2 > late.txt'
XR_EXIT=7 run "$P" -q
chk   "D12 非零退出碼原樣傳回"                "$RC" "7"
line  "D13 失敗時檔案變動印在 stderr"          "$ERR" "  新增  late.txt"
hasnt "D14 stdout 沒有摘要"                 "$OUT" "檔案變動"
has   "D15 失敗時印重派條件"                  "$ERR" "重派前：先核對 worker 改了哪些檔"
has   "D16 啟動或程序失敗有上限"               "$ERR" "累計三次就停下回報使用者"
LAST="已完成"; WORKER='i=0; while [ $i -lt 33 ]; do echo 2 > "m$i.txt"; i=$((i+1)); done; chmod a-w "$LOGFILE"'
run "$P" -q
has   "D17 清單寫不進逐字稿 ⇒ 46"             "$RC $ERR" "46 "
has   "D18 哨兵"                          "$ERR" "EXEC_TRANSCRIPT_FAILED"
has   "D19 不叫人去逐字稿找"                  "$ERR" "…另外 3 個沒列出，而且清單寫不進逐字稿"
WORKER=""
run "$P" -q
has   "D20 成功時也印重派條件"                "$OUT" "重派："
has   "D21 品質返工看進展"                   "$OUT" "未通過的驗收條件"

X="$P/deliver.txt"
WORKER='echo broken > "${LOGFILE%.txt}.base.head"'; LAST="BODY"
run "$P" -q -o "$X"
chk   "D22 基準被寫壞、codex 回 0 ⇒ 0，-o 照交付"  "$RC $(cat "$X" 2>/dev/null)" "0 BODY"
has   "D23 說明比對失敗"                      "$OUT" "檔案變動：收工後比對失敗（"
XR_EXIT=7 run "$P" -q -o "$X"
chk   "D24 基準被寫壞、codex 回 7 ⇒ 7"          "$RC" "7"
has   "D25 說明比對失敗"                      "$ERR" "檔案變動：收工後比對失敗（"
WORKER='chmod a-w "$TMPDIR"'; LAST="BODY2"
run "$P" -q -o "$X"; chmod u+w "$root/tmp"
chk   "D26 TMPDIR 中途不可寫 ⇒ 0，-o 照交付"      "$RC $(cat "$X")" "0 BODY2"
has   "D27 報告照樣收尾"                      "$(cat "$X.report.txt")" "狀態：已收尾（本腳本退出碼 0）"
rm -f "$root/tmp"/*; WORKER=""; LAST="已完成"
{ LC_ALL=xx_XX.UTF-8 run "$P" -q; } 2>/dev/null   # bash 自己也會抱怨這個 locale
hasnt "D28 perl 的 locale 警告不混進摘要"        "$OUT" "perl: warning"
XR_EXIT=7 run "$P"
chk   "D29 沒帶 -q 的分支也原樣傳回退出碼"         "$RC" "7"
for c in 2 1; do   # 1＝stdout、2＝stderr 的讀取端已關閉
  RUN_CLOSED=$c run "$P" -q -o "$X"
  chk "D30[$c] 讀取端已關閉，成功 ⇒ 照樣派工、退出碼 0" "$RC/$RAN" "0/1"
  has "D31[$c] 報告照樣收尾"                  "$(cat "$X.report.txt")" "狀態：已收尾（本腳本退出碼 0）"
  XR_EXIT=7 RUN_CLOSED=$c run "$P" -q -o "$X"
  chk "D32[$c] 失敗 ⇒ 退出碼原樣"              "$RC/$RAN" "7/1"
  has "D33[$c] 報告照樣收尾"                  "$(cat "$X.report.txt")" "狀態：已收尾（本腳本退出碼 7）"
done
echo mine > "$X.report.txt"
RUN_CLOSED=2 run "$P" -q -o "$X"
chk   "D34 報告寫不了、stderr 也關了 ⇒ 仍照樣派工"  "$RC/$RAN" "0/1"
rm -f "$X" "$X.report.txt"

echo "§G -o 旁邊的報告"
O="$P/reply.txt"; R="$O.report.txt"
WORKER='echo 2 > made.txt'; LAST="WORKER-WORDS"
XR_REPORT="$R" run "$P" -q -o "$O"
AT="$(cat "$root/report-atcall")"; REP="$(cat "$R" 2>/dev/null)"
STAMP="$(sed -n 's/.*codex_exec_\(.*\)_last\.txt$/\1/p' "$root/lastpath")"
line  "G1 開始就寫，標記在第一行"              "$(head -n 1 <<< "$AT")" "CODEX_EXEC_REPORT_V1"
line  "G2 帶本次識別碼"                      "$AT" "run: $STAMP"
has   "G3 開始時不說成功也不說失敗"             "$AT" "狀態：尚未收尾（可能仍在執行，也可能已中斷）"
has   "G4 給出查程序的指令"                   "$AT" "pgrep -af '[c]odex_exec_${STAMP}_last[.]txt'"
line  "G5 收尾換成本次結果"                   "$REP" "run: $STAMP"
has   "G6 收尾狀態"                         "$REP" "狀態：已收尾（本腳本退出碼 0）"
line  "G7 含檔案變動"                       "$REP" "  新增  made.txt"
has   "G8 含還沒驗什麼"                      "$REP" "還沒驗："
hasnt "G9 不重抄 worker 原話"                "$REP" "WORKER-WORDS"
chk   "G10 -o 只有 worker 原話"              "$(cat "$O")" "WORKER-WORDS"
has   "G11 stdout 也給報告路徑"               "$OUT" "report: $R"
hasnt "G12 -o 與報告都不算 worker 的變動"       "$OUT" "  新增  reply.txt"
hasnt "G12b 報告的暫存檔不留下"                "$(ls -A "$P")" ".tmp-"
WORKER=""; XR_EXIT=7 run "$P" -q -o "$O"; REP="$(cat "$R")"
has   "G13 失敗也換掉報告"                    "$REP" "狀態：已收尾（本腳本退出碼 7）"
has   "G13b 失敗的報告也有檔案變動"             "$REP" "檔案變動（"
has   "G13c 也有重派條件"                    "$REP" "重派前：先核對"
has   "G14 報告說明 -o 沒有更新"               "$REP" "沒有更新"
chk   "G15 -o 保留上次結果"                   "$(cat "$O")" "WORKER-WORDS"
LAST='{"k":1}'; run "$P" -q -s "$root/s.json" -o "$O"
chk   "G16 帶 -s 時 -o 仍是原樣 JSON"          "$(cat "$O")" '{"k":1}'
LAST=""; run "$P" -q -o "$O"
has   "G16b 沒有最終回覆 ⇒ 報告寫退出碼 46"      "$(cat "$R")" "狀態：已收尾（本腳本退出碼 46）"
LAST="已完成"
RUN_PATH="$no_node" run "$P" -q -o "$O"
hasnt "G16c 沒有 node、報告沒寫成 ⇒ stdout 不說有報告" "$OUT" "report: "
has   "G16d stderr 說明是跑不了 node"          "$ERR" "EXEC_REPORT_UNAVAILABLE: 寫不了 $R -- cannot run node"
TARGET="$HANG"; run "$P" -q -o "$O"; TARGET=""
hasnt "G16e 寫報告逾時 ⇒ stdout 不說有報告"      "$OUT" "report: "
has   "G16f stderr 說明"                    "$ERR" "EXEC_REPORT_UNAVAILABLE"
echo "使用者自己的筆記" > "$R"
run "$P" -q -o "$O"
chk   "G17 同名但不是報告 ⇒ 不覆寫、不影響退出碼" "$RC $(cat "$R")" "0 使用者自己的筆記"
has   "G18 stderr 說明"                     "$ERR" "EXEC_REPORT_UNAVAILABLE"
hasnt "G18b stdout 不說有報告"               "$OUT" "report: "
rm -f "$R"; echo "CODEX_EXEC_REPORT_V1" > "$root/elsewhere.txt"; ln -s "$root/elsewhere.txt" "$R"
run "$P" -q -o "$O"
chk   "G19 同名是符號連結 ⇒ 不跟著寫"           "$RC $(cat "$root/elsewhere.txt") $([ -L "$R" ] && echo link)" "0 CODEX_EXEC_REPORT_V1 link"
rm -f "$R"
WORKER="printf 'CODEX_EXEC_REPORT_V1\nrun: other\nOTHER RUN\n' > '$R'"
run "$P" -q -o "$O"
has   "G20 中途換成別次派工的報告 ⇒ 不覆寫"       "$RC $(cat "$R")" "0 CODEX_EXEC_REPORT_V1
run: other"
has   "G21 stderr 說明"                     "$ERR" "報告已換成另一次派工的"
XR_EXIT=7 run "$P" -q -o "$O"
has   "G21b 失敗時也不覆寫"                   "$RC $(cat "$R")" "7 CODEX_EXEC_REPORT_V1
run: other"
rm -f "$R"; WORKER=""
run "$P" -q
chk   "G22 沒帶 -o ⇒ 逐字稿目錄不多檔"          "$(ls "$logs" | sed -E 's/[0-9]{8}_[0-9]{6}_[0-9a-f]{6}/TS/' | LC_ALL=C sort | tr '\n' ' ')" "codex_exec_TS.txt codex_exec_TS_last.txt "
hasnt "G23 沒帶 -o ⇒ 不提報告"               "$OUT" "report: "

node - "$(dirname "$SUT")/../lib/exec-report.js" "$root/collision" <<'NODE'
const fs = require('fs');
const { writeReport } = require(process.argv[2]);
const file = process.argv[3], tmp = file + '.tmp-' + process.pid;
fs.writeFileSync(tmp, 'existing');
require('assert').throws(() => writeReport('start', file, 'stamp', 'body'), { code: 'EEXIST' });
require('assert').strictEqual(fs.readFileSync(tmp, 'utf8'), 'existing');
NODE
chk "G24 暫存檔名稱碰撞，保留原檔" "$?" 0

echo "§F 派工狀態與強殺"
WORKER='sleep 1.1; echo 1 > during.txt'   # 避免檔案時間只有秒精度時，剛好與 started 相等
run "$P" -q --single-agent -o "$O"
has   "F1 呼叫 codex 時已有 DISPATCH 段"        "$ATCALL" "===== DISPATCH ====="
chk   "F2 開始時間是 GNU find 收的格式"         "$(grep -cE '^started: [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4}$' <<< "$ATCALL")" "1"
chk   "F3 find 真的收這個格式"                 "$(find "$P" -name during.txt -newermt "$(sed -n 's/^started: //p' <<< "$ATCALL")" 2>&1)" "$P/during.txt"
line  "F4 cwd"                             "$ATCALL" "cwd: $P"
line  "F5 最終回覆路徑"                      "$ATCALL" "last message: $(cat "$root/lastpath")"
line  "F6 選項"                            "$ATCALL" "options: quiet=1 ; schema= ; out=$O ; single agent=1"
line  "F7 worker 規則"                      "$ATCALL" "worker rules: 已附上；限定單人執行（已傳 --no-subagents）"
has   "F8 有基準"                          "$ATCALL" "===== BASELINE ====="
has   "F9 之後才是 codex 輸出"                "${LOG#*===== BASELINE =====}" "===== CODEX OUTPUT =====
STDOUT-ECHO"
hasnt "F10 執行中沒有 STDERR 段"              "$ATCALL" "===== STDERR ====="
chk   "F11 stderr 第一行給出逐字稿路徑"          "$(head -n 1 <<< "$ERR" | sed -E 's/[0-9]{8}_[0-9]{6}_[0-9a-f]{6}/TS/')" "codex-exec: 開始派工 -- transcript: $logs/codex_exec_TS.txt"
rm -rf "$logs"; : > "$root/trace"; echo 'echo k > killed.txt; rm -f during.txt' > "$root/worker.sh"
XR_HANG=40 XR_ROOT="$root" HOME="$root/home" TMPDIR="$root/tmp" PATH="$root/stub:$PATH" \
  "$SUT_BASH" "$SUT" -d "$P" -f "$root/brief.md" -q -o "$O" > "$root/o.txt" 2> "$root/e.txt" &
WPID=$!
i=0; while [ "$i" -lt 150 ] && ! grep -q HANGING "$root/trace"; do sleep 0.1; i=$((i+1)); done
LEAF="$(basename "$(cat "$root/lastpath")")"
# 用派工報告給的指令查程序，核對找到的是 stub 自己回報的 PID。
if ! [[ $LEAF =~ ^codex_exec_[0-9]{8}_[0-9]{6}_[0-9a-f]{6}_last\.txt$ ]]; then echo "取不到本次的 _last.txt 檔名：${LEAF}" >&2; exit 2; fi
stub_pid="$(cat "$root/hung-pid")"
[[ $stub_pid =~ ^[1-9][0-9]+$ ]] || exit 2
pattern="[c]${LEAF#c}"
pattern="${pattern%.txt}[.]txt"
stub_command() { bash -c "pgrep -af '$pattern'; true"; }
chk   "F12 執行中只找到 stub"                 "$(stub_command)" "$stub_pid $(cat "$root/lastpath") 40"
{ kill -9 "$WPID"; wait "$WPID"; } 2>/dev/null
LOG="$(cat "$logs"/codex_exec_*[0-9a-f].txt)"
has   "F13 腳本被強殺後逐字稿仍有基準"           "$LOG" "===== BASELINE ====="
hasnt "F14 沒有 STDERR 段"                  "$LOG" "===== STDERR ====="
has   "F15 報告停在尚未收尾"                   "$(cat "$R")" "狀態：尚未收尾"
chk   "F16 只殺腳本，codex 還在跑"             "$(stub_command)" "$stub_pid $(cat "$root/lastpath") 40"
STATE="$(sed -n 's/^mode: .* ; state: \(.*\)$/\1/p' <<< "$LOG")"
RECOVER="$(HOME="$root/home" node "$(dirname "$SUT")/../lib/exec-report.js" after "$STATE" /dev/null 2>&1)"
line  "F17 用留下的基準補做比對：新增"            "$RECOVER" "  新增  killed.txt"
line  "F18 也看得到刪除"                      "$RECOVER" "  刪除  during.txt"
if pgrep -f "$pattern" | grep -qxF "$stub_pid"; then kill "$stub_pid" 2>/dev/null; fi
for ((i=0; i<50; ++i)); do
  if ! pgrep -f "$pattern" | grep -qxF "$stub_pid"; then break; fi
  sleep 0.05
done
chk "F19 stub 結束後也查不到包裝查詢的 shell" "$(stub_command)" ""

EXPECTED_CHECKS=396
total=$((pass+fail))
if [ "$total" -ne "$EXPECTED_CHECKS" ]; then no "案數守衛" "實跑 ${total}，預期 ${EXPECTED_CHECKS}"; fi
echo "exec-report.tests: pass=${pass} fail=${fail}"
if [ "$fail" -ne 0 ]; then printf '失敗清單:%s\n' "$failed"; exit 1; fi
exit 0
