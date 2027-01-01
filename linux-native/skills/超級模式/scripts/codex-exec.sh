#!/usr/bin/env bash
# 超級模式 §3 派工：把任務簡報交給 Codex 執行（workspace-write 沙箱）。
# 用法（一律 run_in_background:true；重任務常超過前景時限。gate 不無條件放行本腳本）：
#   codex-exec.sh -d <dir> -f <brief-file> -q -o <本次專用的路徑> [-s <schema.json>] [--single-agent] [--no-worker-rules]
#
# 收工後先讀 <-o>.report.txt，再讀 -o：
#   `exec OK` 與退出碼 0 只代表程序跑完，worker 說沒完成也一樣。報告裡有派工前後的檔案變動、沒比對到的範圍、還沒驗的項目、
#   何時可以重派。背景通知不會帶到這些內容。接著打開變動的檔逐條驗收（SKILL 核心規則第 6 條）。
#   報告一開始就寫成「尚未收尾」；沒等到完成通知時照它給的指令查 codex 還在不在，確認停了再決定要不要重派。
#   每次派工用不同的 -o；兩次共用同一個，回覆與報告會互相覆蓋。沒帶 -o 就沒有報告檔，同樣的內容在 stdout。
#
# 寫簡報前：預設沙箱裡，worker 可能無法綁定本機連接埠（含 127.0.0.1）、啟動瀏覽器或其他圖形程式、查程序（ps），
#   也不能寫 -d 以外的位置。需要這些的步驟由主線先做或事後補驗，不要寫成驗收條件。
#
#   -d  工作目錄（專案根）
#   -f  簡報檔。-p "<brief>" 已 deprecated：會警告但仍執行，和 -f 一起給是錯誤。
#   -q  quiet：stdout 只印摘要、不回灌逐字稿
#   -o  派工成功時，最終回覆另存一份到這個路徑。codex 一律先寫本次專屬的
#       ~/.claude/super-mode-logs/codex_exec_<ts>_last.txt（--output-last-message），exit 0、逐字稿完整、
#       確認有內容才原子替換一般檔案。失敗時保留原檔，本次回覆只留在 _last.txt。
#   -s  JSON schema 檔路徑（--output-schema）：讓最終回覆符合固定結構、好機器驗收
#   --single-agent     限定 worker 單人執行（傳 --no-subagents）；CLI 不認得這個旗標就停下、不派工
#   --no-worker-rules  不自動附 references/worker-rules.md（角色、寫入範圍、動作安全、分工、沙箱限制）。
#                      這時簡報要自己寫動作安全，例如不得 commit、不得刪除既有資料。
#
# 逐字稿 ~/.claude/super-mode-logs/codex_exec_<ts>.txt 的段落依序是 DISPATCH、BASELINE（呼叫 codex 之前就寫好）、
# CODEX OUTPUT、STDERR（codex 結束後才寫）、CHANGES（派工前後的檔案差異）。
# 退出碼：原樣傳回 codex 的退出碼。46＝逐字稿或暫存 I/O 有問題（EXEC_TRANSCRIPT_*）、codex 回 0 但沒有本次最終回覆
# （EXEC_LAST_MESSAGE_MISSING）、-s 回覆無法解析（EXEC_LAST_MESSAGE_INVALID_JSON），或寫不進 -o（EXEC_OUTFILE_FAILED）。2＝參數不合，沒有呼叫 codex。
# stderr 沒有「開始派工」那一行，就代表沒有呼叫 codex（簡報檔不存在、選項缺值時退出碼是 1）。
set -euo pipefail
unset CDPATH   # 解析 -d、-s 與腳本的相對路徑時，一律以當前目錄為準
# 印一行到 stderr 後繼續跑的地方一律用它。讀取端提早關閉（例如 `2>&1 | head -1`）時，寫入會收到 SIGPIPE：
# 包在子 shell 裡只死那個子 shell，整支腳本不會以 141 結束。
say_err() { ( printf '%s\n' "$1" >&2 ) || true; }
dir="" prompt="" pfile="" outfile="" quiet="0" schema="" no_rules="0" single="0"
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--dir) dir="${2:-}"; shift 2 ;;
    -p|--prompt) prompt="${2:-}"; shift 2 ;;
    -f|--prompt-file) pfile="${2:-}"; shift 2 ;;
    -o|--out) outfile="${2:-}"; shift 2 ;;
    -q|--quiet) quiet="1"; shift ;;
    -s|--schema-file) schema="${2:-}"; shift 2 ;;
    --no-worker-rules) no_rules="1"; shift ;;
    --single-agent) single="1"; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$dir" ] || { echo "need -d <dir>" >&2; exit 2; }
# C5 stage 1：舊行為是兩個都給就靜默採用 -f(呼叫端不會發現自己的 inline 被丟掉) → fail-fast。
if [ -n "$pfile" ] && [ -n "$prompt" ]; then
  echo "同時給了 -p 與 -f：語意不明確(舊行為靜默採用 -f)，拒絕執行。請只給 -f <brief-file>。" >&2; exit 2
fi
if   [ -n "$pfile" ]; then p="$(cat -- "$pfile")"
elif [ -n "$prompt" ]; then
  p="$prompt"
  say_err "[DEPRECATED] -p/--prompt(inline) 將於未來版本改為錯誤。inline 簡報含 ; | & 等標點會被 consult-gate 的指令解析誤判成串接指令而擋下。請改用 -f <brief-file>：簡報寫進 scratchpad(gate 豁免路徑)再傳路徑。"
else echo "need -f <brief-file> (preferred) or -p (deprecated)" >&2; exit 2; fi
# 同 codex-consult.sh，用 case 找非空白字元，避免為了檢查空簡報對大字串做全域取代。
case "$p" in
  *[![:space:]]*) ;;
  *) echo "brief is empty" >&2; exit 2 ;;
esac

# 固定的 worker 規則接在簡報前面（2026-12-25）：實際派工的簡報常沒照範本寫，規則放在範本裡送不到 worker。
# 規則檔讀不到只警告、照原簡報派工。
rules_state="關閉（--no-worker-rules）"
if [ "$no_rules" != "1" ]; then
  rules_file="$(cd -- "$(dirname -- "$0")" && pwd)/../references/worker-rules.md"
  rules="$(cat "$rules_file" 2>/dev/null || true)"
  case "$rules" in
    *[![:space:]]*)
      if [ "$single" = "1" ]; then rules="${rules}"$'\n'"- **本次限定單人執行**：不開子代理，全部自己做。"; fi
      p="${rules}"$'\n\n---\n\n'"${p}"
      rules_state="已附上" ;;
    *)
      rules_state="沒附上（找不到或讀不到規則檔）"
      say_err "EXEC_WORKER_RULES_MISSING: 讀不到 ${rules_file}，改用原簡報派工（worker 不會收到固定規則）。" ;;
  esac
fi

# -o：目標在呼叫 codex **之前**就驗（2026-11-18）。等派工跑完才發現寫不進去，worker 已經改完檔了。
# 相對路徑以呼叫端的 cwd 解析（交付由本腳本做，不再交給 codex 配合 -C 解讀）。
if [ -n "$outfile" ]; then
  if [[ "$outfile" == */ || -L "$outfile" || ( -e "$outfile" && ! -f "$outfile" ) ]]; then
    echo "-o 只接受一般檔案路徑: ${outfile}" >&2; exit 2
  fi
  out_dir=.
  if [[ "$outfile" == */* ]]; then out_dir="${outfile%/*}"; out_dir="${out_dir:-/}"; fi
  if [[ ! -d "$out_dir" ]] || ! out_dir_id="$(stat -Lc '%d:%i' -- "$out_dir")"; then
    echo "-o 的目錄不存在或無法讀取: ${out_dir}" >&2; exit 2
  fi
fi

# -s：轉絕對路徑(-C 會換工作根) + 啟動 codex 前先驗 JSON 可解析(fail-fast)
schema_args=()
if [ -n "$schema" ]; then
  [ -f "$schema" ] || { echo "schema not found: $schema" >&2; exit 2; }
  schema="$(cd -- "$(dirname -- "$schema")" && pwd)/$(basename -- "$schema")"
  node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))' "$schema" \
    || { echo "schema is not valid JSON: $schema" >&2; exit 2; }
  schema_args=(--output-schema "$schema")
fi

# --single-agent：Codex CLI 0.179.0 起才有 --no-subagents，舊版會直接報參數錯誤。先問 --help；不支援或問不到就停，
# 不默默改成可開子代理的派工。⚠️ 用 here-string，不接 `| grep -q`：pipefail 之下命中反而可能被判成沒命中。
solo_args=()
if [ "$single" = "1" ]; then
  codex_help="$(codex exec --help 2>/dev/null < /dev/null || true)"
  if ! grep -qE '^[[:space:]]*--no-subagents([^-0-9A-Za-z]|$)' <<< "$codex_help"; then
    echo "--single-agent：從 codex exec --help 查不到 --no-subagents（0.179.0 起才有；也可能是 codex 跑不起來），無法限定單人執行。**尚未呼叫 codex**。請更新 CLI，或拿掉 --single-agent。" >&2
    exit 2
  fi
  solo_args=(--no-subagents)
  rules_state="${rules_state}；限定單人執行（已傳 --no-subagents）"
fi

# 專案指示根（2026-10-20）：非 git 專案以子目錄當 -d 時，codex 找不到 project root（預設標記
# 只有 .git），只載入 cwd 的 AGENTS.md，專案根的規則整個漏掉、外表看不出差別（rollout 實證）。
# 專案根放空檔 .codex-project-root；從 -d 往上找得到它，就以**單次** -c 把它加進
# project_root_markers。-C 仍是 -d（cwd 與可寫範圍不變），不改 ~/.codex/config.toml。
# 這裡只決定帶不帶覆寫、並預告指示根給摘要；AGENTS.md 的實際載入仍由 codex 做，驗收看 rollout。
# ⚠️ find_up 找不到回 1，`$(…)` 在 set -e 之下會中止 → 呼叫端一律 `|| true`。
find_up() {  # find_up <start> <name>：start 起往上第一個含 name 的目錄
  _d="$1"
  while :; do
    if [ -e "$_d/$2" ]; then printf '%s' "$_d"; return 0; fi
    if [ "$_d" = "/" ]; then return 1; fi
    _d="$(dirname "$_d")"
  done
}
root_args=() root_override="no" instr_root="unknown"
cwd_abs="$(cd -- "$dir" 2>/dev/null && pwd -P || true)"
if [ -n "$cwd_abs" ]; then
  marker_dir="$(find_up "$cwd_abs" .codex-project-root || true)"
  git_dir="$(find_up "$cwd_abs" .git || true)"
  if [ -n "$marker_dir" ]; then
    root_override="yes"
    root_args=(-c 'project_root_markers=[".git",".codex-project-root"]')
  fi
  # codex 取 cwd 往上最近的標記目錄；兩者都是 cwd 的祖先，路徑較長者較近。
  instr_root="$git_dir"
  if [ "${#marker_dir}" -gt "${#instr_root}" ]; then instr_root="$marker_dir"; fi
  if [ -z "$instr_root" ]; then instr_root="none (cwd only)"; fi
fi
root_note=" ; cwd: ${cwd_abs:-$dir} ; instructions root: ${instr_root} ; project_root_markers override: ${root_override}"

logdir="$HOME/.claude/super-mode-logs"
# 舊版可能留下 0755 目錄。只收緊專用目錄，不跟隨連結改別處權限，也不改 Codex 的 umask。
if ! ( umask 077 && mkdir -p -m 700 -- "$logdir" &&
       [[ ! -L "$logdir" && -O "$logdir" ]] && chmod go-rwx -- "$logdir" ) 2>/dev/null; then
  echo "EXEC_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿目錄或限制其存取權限 ${logdir}。**尚未呼叫 codex**。" >&2
  exit 46
fi
# 精簡的 Linux 環境不一定有 uuidgen。取 3 個隨機位元組，保持 cleanup 認得的 6 位十六進位後綴。
if ! rand6="$(od -An -tx1 -N3 /dev/urandom | tr -d ' \n')" || ! [[ $rand6 =~ ^[0-9a-f]{6}$ ]]; then
  echo "EXEC_TRANSCRIPT_UNAVAILABLE: 無法產生本次逐字稿的識別碼。**尚未呼叫 codex**。" >&2
  exit 46
fi
stamp="$(date +%Y%m%d_%H%M%S)_${rand6}"
log="$logdir/codex_exec_${stamp}.txt"
last_run="$logdir/codex_exec_${stamp}_last.txt"
# 先建立私有空檔，再交給 tee 與 Codex。遇到名稱碰撞就停止，避免截斷既有檔案。
if ! ( umask 077 && set -C &&
       [[ ! -e "$log" && ! -L "$log" && ! -e "$last_run" && ! -L "$last_run" ]] &&
       : > "$log" && : > "$last_run" && chmod 600 -- "$log" "$last_run" ) 2>/dev/null ||
   ! exec {log_fd}< "$log" || [[ ! "$log" -ef "/proc/self/fd/$log_fd" ]]; then
  echo "EXEC_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿 ${log} 或最終回覆檔 ${last_run}。**尚未呼叫 codex**。" >&2
  exit 46
fi
# 逐字稿寫入錯誤只記**第一個**，且**絕不中止**——中止就抓不到 codex 的退出碼。
transcript_error=""
# 用開啟的檔案固定這次的 inode，避免重開路徑時誤寫替代檔，或在刪除後重建空殼。
log_ref="/proc/self/fd/$log_fd"
transcript_current() {
  [[ ! -L "$logdir" && ! -L "$log" && "$log" -ef "$log_ref" ]] && return 0
  [ -n "$transcript_error" ] || transcript_error="逐字稿已移動、遺失或被替換"
  return 1
}
transcript_note() {
  if [ -n "$transcript_error" ]; then
    printf ' 逐字稿不完整（%s）。' "$transcript_error"
  fi
}
# 一般失敗時附上 codex 自己的錯誤行原文，不下原因判斷。取 stderr 尾 40 行裡**最後一條**行首 ERROR：前面常有
# 多行 `ERROR: Reconnecting… n/5`；分大小寫，才不會抓到 worker 跑 git／編譯器印的 `error: …`。沒有 ERROR 行時，只有沒看到啟動橫幅（例如 PATH 上找不到 codex）才退回
# stderr 第一行（略過 warning: 行：棄用警告印在真正的錯誤之前）；啟動過的話尾端多半是推理軌跡，附上去只會誤導。codex-consult.sh 與 codex-exec.sh 各一份，要一起改。
# ⚠️ pipefail 之下不接 `| head`：head 提早關管線會讓上游收 SIGPIPE。`| tail -n 1` 會讀完輸入，`grep -m 1` 直接讀 here-string。
codex_error_note() {  # codex_error_note <stderr 全文>
  _label="codex 最後的錯誤行（原文）"
  _tail="$(tail -n 40 <<< "$1" || true)"
  _line="$(grep -E '^[[:space:]]*ERROR([^0-9A-Za-z]|$)' <<< "$_tail" | tail -n 1 || true)"
  if [ -z "$_line" ] && ! grep -q '^OpenAI Codex v' <<< "$1"; then
    _label="stderr 沒有 codex 啟動橫幅，第一行（原文）"
    _line="$(grep -m 1 -vE '^[[:space:]]*(Reading prompt from stdin.*|[Ww][Aa][Rr][Nn][Ii][Nn][Gg]:.*|tokens used|[0-9,.[:space:]]*)$' <<< "$1" || true)"
  fi
  _line="$(printf '%s' "$_line" | LC_ALL=C tr '\000-\037\177' ' ' || true)"
  [ -n "$_line" ] || return 0
  if [ "${#_line}" -gt 300 ]; then _line="${_line:0:300}…"; fi
  printf ' %s：%s' "$_label" "$_line"
}
# 本次專屬的最終回覆檔：codex 一律寫這裡（檔名帶本次 stamp，不可能是舊檔），確認有內容後才交付到 -o。
# ⚠️ 不讓 codex 直接寫 -o（2026-11-18）：-o 指到既有檔而 codex 這次沒寫時，舊內容會被當成本次結果。
out="${outfile:-$last_run}"
has_text() {  # has_text <file>：檔案存在且含非空白字元
  [[ -f "$1" && ! -L "$1" ]] && grep -q '[^[:space:]]' "$1" 2>/dev/null
}
# ⚠️ mktemp 失敗屬「逐字稿/輸入不可用」，走 46；原本在 set -e 之下是靜默 rc 1。
mk_or_46() {  # mk_or_46 <label> <template>
  _t="$(mktemp "$2" 2>/dev/null)" || {
    echo "EXEC_TRANSCRIPT_UNAVAILABLE: 無法建立$1暫存檔（${TMPDIR:-/tmp} 不可寫？）。**尚未呼叫 codex**。" >&2
    exit 46
  }
  printf '%s' "$_t"
}
brief_tmp="$(mk_or_46 '簡報' "${TMPDIR:-/tmp}/codex_brief_XXXXXX")"
err_tmp="$(mk_or_46 'stderr' "${TMPDIR:-/tmp}/codex_err_XXXXXX")"
# ⚠️ 同 codex-consult：寫入失敗屬「尚未呼叫 codex」的 46，不是靜默 rc 1。
if ! printf '%s' "$p" > "$brief_tmp" 2>/dev/null; then
  echo "EXEC_TRANSCRIPT_UNAVAILABLE: 無法寫入暫存簡報 ${brief_tmp}。**尚未呼叫 codex**。" >&2
  exit 46
fi

# ── 派工資訊、報告與基準（2026-12-25）── 都在呼叫 codex **之前**寫好：程序被強殺時才留得住。只供人核對，任何失敗都不擋派工。
# 比對用 node（lib/exec-report.js）：主要的派工目錄不是 git、約 30 萬個檔，也有刪除與保留舊時間的複製要認得出來。
report_js="$(cd -- "$(dirname -- "$0")" && pwd)/../lib/exec-report.js"
# 秒；node 卡在檔案系統呼叫時的保底，平常由它自己的時限先到。
BASE_ALARM=90
AFTER_ALARM=180
QUOTE_ALARM=20
# ⚠️ stdout 與 stderr 合流：成功時 stderr 是空的，失敗時它就是原因。exec 讓 $(…) 的子 shell 直接變成被 alarm 收掉的那個程序，bash 才不會多印一行 Alarm clock。
report_node() {  # report_node <秒> <子命令…>
  # perl 的 exec 失敗只會往下走，不補退出碼就會回 0，被當成成功。PERL_BADLANG=0：locale 設錯時 perl 會往 stderr 印警告，混進內容。
  exec env PERL_BADLANG=0 perl -e 'alarm shift; exec @ARGV; print STDERR "cannot run $ARGV[0]: $!\n"; exit 127' \
    "$1" node "$report_js" "${@:2}" 2>&1
}
report_file=""
if [ -n "$outfile" ]; then report_file="${outfile}.report.txt"; fi
report_ok=0   # 最近一次寫報告成功了沒；不能看訊息是不是空的，逾時就沒有訊息
write_report() {  # write_report <start|end> <內容>
  report_ok=0
  [ -n "$report_file" ] || return 0
  if [[ "$(stat -Lc '%d:%i' -- "$out_dir" 2>/dev/null)" != "$out_dir_id" ]]; then
    say_err "EXEC_REPORT_UNAVAILABLE: -o 的目錄已變更，略過 $report_file"
    return 0
  fi
  if _err="$(report_node "$QUOTE_ALARM" report "$1" "$report_file" "$stamp" <<< "$2")"; then report_ok=1; return 0; fi
  say_err "EXEC_REPORT_UNAVAILABLE: 寫不了 ${report_file} -- ${_err:-逾時或中途被中止}。那裡若有檔案，不代表本次結果；本次摘要在 stdout／stderr。"
}
started="$(date +%Y-%m-%dT%H:%M:%S%z)"   # 供 find -newermt 補查派工後異動的檔案
dispatch_text="started: ${started}
cwd: ${cwd_abs:-$dir}
transcript: ${log}
last message: ${last_run}
options: quiet=${quiet} ; schema=${schema} ; out=${outfile} ; single agent=${single}
worker rules: ${rules_state}"
# 走 stderr：stdout 留給摘要。主線沒等到完成通知時，靠這一行的時間戳查 codex 還在不在（orchestration「失敗 runbook」）。
say_err "codex-exec: 開始派工 -- transcript: ${log}"
( printf '===== DISPATCH =====\n%s\n' "$dispatch_text" >> "$log_ref" ) 2>/dev/null || true
write_report start "狀態：尚未收尾（可能仍在執行，也可能已中斷）
查 codex 還在不在（單獨跑這一條）：pgrep -af '[c]odex_exec_${stamp}_last[.]txt'
${dispatch_text}" || true
# ⚠️ 基準放逐字稿目錄，不放 TMPDIR：預設沙箱寫得到 TMPDIR，worker 改掉基準，就能叫收工後的比對去對它指定的 repo 跑 git（沙箱外）。
#    正常收尾就刪；中途被殺留下的由 super-mode.sh off／cleanup 依 14 天清掉（TRANSCRIPT_RE 要認得這兩個檔名）。
base_state="$logdir/codex_exec_${stamp}.base"
base_err=""
if [ -z "$cwd_abs" ]; then base_err="-d 不存在或進不去"
elif ! command -v node >/dev/null 2>&1; then base_err="找不到 node"
elif ! base_err="$(report_node "$BASE_ALARM" before "$cwd_abs" "$([ -n "${git_dir:-}" ] && echo yes || echo no)" "$base_state" "$log_ref")"; then
  base_err="${base_err:-逾時或中途被中止}"
else base_err=""; fi
if [ -n "$base_err" ]; then ( printf '===== BASELINE =====\n無基準：%s\n' "$base_err" >> "$log_ref" ) 2>/dev/null || true; fi
( echo "===== CODEX OUTPUT =====" >> "$log_ref" ) 2>/dev/null || true

# 簡報走 stdin(< file)；stderr 導獨立檔再併 log，絕不 2>&1。
# 注意 bash 3.2：set -u 下空陣列要用 ${arr[@]+"${arr[@]}"} 展開。
# memories 隔離(2026-07-10)：派工關掉 memories 讀寫 → (a)可重現：worker 只依本簡報行事、不受過往
# 記憶漂移影響；(b)斷閉環：不把本專案實作細節寫進全域 memories(否則下次同專案 consult 讀到→反方獨立性被污染)。
# 審核者固定 user（2026-12-23）：Codex 0.180.0 起 workspace-write 沒指定審核者時預設自動審查，可能核准 worker 在
# 沙箱外執行（Windows 實測檔案寫到 -Dir 之外）。headless 沒有人可按，固定 user ＝ 這類請求立即被拒，與 0.179.0 以前相同。
# 用 -c 不用 --approvals-reviewer：舊版 CLI 不認得新旗標會直接失敗；-c 新舊都行，只多印一行棄用警告。
set +e
if [ "$quiet" = "1" ]; then
  codex exec --sandbox workspace-write --disable remote_plugin --skip-git-repo-check \
    -c approvals_reviewer=user -c memories.use_memories=false -c memories.generate_memories=false \
    ${solo_args[@]+"${solo_args[@]}"} ${root_args[@]+"${root_args[@]}"} -C "$dir" \
    ${schema_args[@]+"${schema_args[@]}"} --output-last-message "$last_run" \
    < "$brief_tmp" {log_fd}<&- 2> "$err_tmp" | tee -a "$log_ref" > /dev/null
  # ⚠️ quiet 分支原本是 `>> "$log"` 直送：log 開檔/寫入失敗時，失敗會**冒充成 codex 的
  #    退出碼**（甚至 codex 根本沒被啟動），而且不保證 drain —— 與非 quiet 分支不等價。
  #    改成同一條 pipeline + PIPESTATUS，兩個分支的 transport 語義才一致。
  #    （2026-08-19 Codex 指出這是「建議的背景派工路徑，不是罕用旁支」，我接受。）
  pipe_rc=("${PIPESTATUS[@]}")
  code=${pipe_rc[0]}
  log_tee_rc=${pipe_rc[1]:-0}
  if [ "$log_tee_rc" -ne 0 ]; then transcript_error="逐字稿寫入失敗 (tee rc=$log_tee_rc)"; fi
else
  codex exec --sandbox workspace-write --disable remote_plugin --skip-git-repo-check \
    -c approvals_reviewer=user -c memories.use_memories=false -c memories.generate_memories=false \
    ${solo_args[@]+"${solo_args[@]}"} ${root_args[@]+"${root_args[@]}"} -C "$dir" \
    ${schema_args[@]+"${schema_args[@]}"} --output-last-message "$last_run" \
    < "$brief_tmp" {log_fd}<&- 2> "$err_tmp" | tee -a "$log_ref"
  # ⚠️ 同一語句整包複製 PIPESTATUS —— 賦值本身會重設它（見 codex-consult.sh 同段註解）。
  pipe_rc=("${PIPESTATUS[@]}")
  code=${pipe_rc[0]}
  log_tee_rc=${pipe_rc[1]:-0}
  if [ "$log_tee_rc" -ne 0 ]; then transcript_error="逐字稿寫入失敗 (tee rc=$log_tee_rc)"; fi
fi
set -e
stderr_text=""
if [[ -f "$err_tmp" && ! -L "$err_tmp" ]]; then
  # ⚠️ cat 失敗不得靜默吞掉（2026-08-28）：讀不到 stderr ⇒ (a) 配額分類器看不到訊息、
  #    會回原始 rc 而不是 42；(b) code=0 時仍會鑄證，違反「逐字稿壞掉不得鑄證」。
  #    Windows 版一直有 catch（→ transcriptErrors → 不鑄證），POSIX 這側原本沒有＝三平台不等價。
  #    用 `if !` 取代 `|| true`：條件語境不觸發 set -e，又能真的看見失敗。
  if ! stderr_text="$(cat "$err_tmp" 2>/dev/null)"; then
    stderr_text=""
    [ -n "$transcript_error" ] || transcript_error="讀取 stderr 暫存檔失敗"
  fi
else
  [ -n "$transcript_error" ] || transcript_error="stderr 暫存檔遺失或不是一般檔案"
fi
# 原本這一行在 set -e 之下失敗就中止，而它在擷取 code 之後、裁決之前 → rc 塌成 1。
# ⚠️ 必須用子 shell：`{ ...; } >> file` 在**重導向失敗**時複合命令的退出碼仍是 0，
#    守衛會變成永遠不觸發的空殼（bash 5.3 實測）。`( ... )` 才會回非零。
if transcript_current && ! ( { echo "===== STDERR ====="; printf '%s\n' "$stderr_text"; } >> "$log_ref" ) 2>/dev/null; then
  [ -n "$transcript_error" ] || transcript_error="逐字稿 stderr 區段寫入失敗"
fi
# ⚠️ 收尾一律 `|| true`：從擷取退出碼到裁決之間**不得有任何可以中止的裸指令**，
#    而逐行判斷「這行在 capture 前還是後」正是本批反覆出錯的來源，所以一致套用。
#    TMPDIR 中途失去刪除權限就會讓 rm 非零 → set -e 中止 → rc 塌成 1、哨兵被吞。
#    （2026-08-19 Codex 第七輪抓到。）
rm -f "$brief_tmp" "$err_tmp" || true

# 收工後與基準比對。逐字稿路徑已變時不再附加摘要，比對本身的失敗只影響摘要文字。
# 要排在交付 -o 之前，免得 -o 被列成變動。只對 -o 成立：-d 若包含 super-mode-logs 或暫存目錄，本腳本的逐字稿與暫存檔仍會列出。
changes="檔案變動：無基準（${base_err}），請自行核對。"
if ! transcript_current; then
  changes="檔案變動：逐字稿已移動、遺失或被替換，請自行核對。"
elif [ -z "$base_err" ]; then
  if changes="$(report_node "$AFTER_ALARM" after "$base_state" "$log_ref")"; then
    changes="${changes}"$'\n'"（只看派工前後的差異，分不出是誰改的：同步軟體、別的程序同時在改也會列進來。）"
  else changes="檔案變動：收工後比對失敗（${changes:-逾時或中途被中止}），請自行核對。"; fi
fi
rm -f "$base_state" "${base_state}.head" || true

# 本次最終回覆：有內容才算數；有 -o 而且派工成功才交付過去。失敗也交付的話，會蓋掉同一路徑上次成功的結果。
# ⚠️ 這一段在擷取 code 之後、裁決之前：一律用 `if` 包，不得有可以中止的裸指令（理由見上方 rm 的註解）。
last_ok=0
if has_text "$last_run"; then last_ok=1; fi
# 先進入交付目錄並核對派工前的身分。以專屬檔柄寫完再 rename，
# 不跟隨目標連結，也不會把半份回覆留在 -o。即使 node 不可用仍能交付。
deliver_output() {
  PERL_BADLANG=0 perl -Mstrict -MFile::Temp -MFile::Copy=copy -e '
    my ($dir, $id, $name) = @ARGV;
    chdir $dir or die "chdir: $!\n";
    my @dir = stat(".");
    die "output directory changed\n" unless @dir && "$dir[0]:$dir[1]" eq $id;
    my $tmp = File::Temp->new(DIR => ".", TEMPLATE => ".codex-out-XXXXXXXX");
    copy(\*STDIN, $tmp) or die "copy: $!\n";
    close $tmp or die "close: $!\n";
    die "output must be a regular file\n" if -l $name || (-e $name && !-f $name);
    rename $tmp->filename, $name or die "rename: $!\n";
    $tmp->unlink_on_destroy(0);
  ' -- "$out_dir" "$out_dir_id" "${outfile##*/}" < "$last_run"
}
# 錯誤訊息裡的「本次最終回覆在哪」：只指向確實是本次產物的檔，免得主線去讀不存在的檔或 -o 的舊檔。
last_note="$last_run"
if [ "$last_ok" -ne 1 ]; then last_note="（本次沒有產生）"; fi
stale_note=""
if [ -n "$outfile" ]; then stale_note=" -o 目標 ${outfile} 沒有更新；裡面若有內容，是先前留下的。"; fi

# 重派條件印在這裡：派工的對話多半沒載入 skill，寫在 orchestration 裡讀不到。計次由主線自己記，本腳本不做計數器。
redo_failed="重派前：先核對 worker 改了哪些檔，寫出這次為什麼失敗、下次改了什麼；原因沒變就不重派（容量不足、登入失效這類暫時性失敗可原樣重試一次）。同一個步驟的啟動或程序失敗累計三次就停下回報使用者。"
redo_ok="重派：驗收沒過才重派，先寫出沒過的原因與下次改了什麼；未通過的驗收條件沒有比先前最少的那次更少，就停下回報使用者。"
# 派工失敗的收場：訊息、檔案變動與重派條件印在 stderr，同一份寫進報告。
fail_out() {  # fail_out <退出碼> <訊息>
  _body="$2
${changes}
worker 規則：${rules_state}
${redo_failed}"
  # 報告先寫：stderr 就算壞了（呼叫端提早關管線），報告仍然完整。
  write_report end "狀態：已收尾（本腳本退出碼 ${1}）
${dispatch_text}
${_body}" || true
  say_err "$_body"
  exit "$1"
}

if [ "$code" -ne 0 ]; then
  # 非零：原樣傳回退出碼，並附上本次有沒有最終回覆，以及 codex 自己的錯誤行。
  fail_out "$code" "codex-exec: codex exited [$code]. transcript: $log$(transcript_note) ; last message: ${last_note}${stale_note}$(codex_error_note "$stderr_text")"
fi
# codex 成功但逐字稿寫壞 → 不得回報成功：派工的逐字稿是後續驗收的唯一依據。
if [ -n "$transcript_error" ] || ! transcript_current; then
  fail_out 46 "EXEC_TRANSCRIPT_FAILED: codex 成功 (exit 0)，但逐字稿寫入失敗 -- $transcript_error transcript(可能不完整): $log ; last message: ${last_note}${stale_note}"
fi
# codex 成功但沒有本次的最終回覆 → 不得回報成功：它是主線收工審查的第一份輸入（SKILL 核心規則第 6 條），缺件等於少了驗收材料。
if [ "$last_ok" -ne 1 ]; then
  fail_out 46 "EXEC_LAST_MESSAGE_MISSING: codex 成功 (exit 0)，但沒有產生本次的最終回覆（${last_run} 不存在或只有空白）。worker 可能已經改檔：先核對檔案變動與逐字稿，不要直接重派。${stale_note} transcript: ${log}"
fi
# schema 約束由 CLI 執行。先確認回覆可以解析，避免用文字或截斷的 JSON 取代舊檔。
if [[ -n "$schema" ]] && ! node -e '
  const data = require("fs").readFileSync(process.argv[1]);
  // 保留 BOM 給 JSON.parse 判定，和 consult-answer.js --check-json 一致。
  JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(data));
' "$last_run" 2>/dev/null; then
  fail_out 46 "EXEC_LAST_MESSAGE_INVALID_JSON: 無法將本次 -s 回覆解析為 JSON，請核對 ${last_run}。${stale_note} transcript: ${log}"
fi
if [[ -n "$outfile" ]] && ! deliver_err="$(deliver_output 2>&1)"; then
  fail_out 46 "EXEC_OUTFILE_FAILED: codex 成功 (exit 0)，本次最終回覆在 ${last_run}，但寫不進 -o 目標 ${outfile} -- ${deliver_err:-交付失敗} 。請核對原路徑。transcript: ${log}"
fi

# 成功。分段講：程序跑完了、worker 自己怎麼說、檔案實際變了什麼、還沒驗什麼。不判讀 worker 的話。
head_text="exec OK -- transcript: $log ; last message: ${out}${root_note}
程序：codex 已結束，退出碼 0。這只代表程序跑完，不代表任務完成。"
foot_text="${changes}
worker 規則：${rules_state}
還沒驗：驗收條件、測試結果，以及 worker 的說法是否屬實。本腳本都沒有檢查。
${redo_ok}"
if [ -n "$schema" ]; then said="worker 自述：最終回覆是 JSON（-s），請讀 last message 檔。"
elif [ "$quiet" != "1" ]; then said="worker 自述：見上方輸出，未經核對。"
elif said="$(report_node "$QUOTE_ALARM" quote "$last_run")"; then
  said="worker 自述（原文，未經核對；開頭寫已完成，後面仍可能有缺項）：
${said}"
else said="worker 自述：讀不出來，請直接讀 last message 檔。"; fi
write_report end "狀態：已收尾（本腳本退出碼 0）
${dispatch_text}
${head_text}
worker 自述：見 last message 檔，未經核對。
${foot_text}" || true
if [ "$report_ok" -eq 1 ]; then foot_text="${foot_text}
report: ${report_file}"; fi
# 子 shell 的理由同 say_err：派工已經成功，摘要沒人讀不該讓退出碼變成 141。
( printf '%s\n' "$head_text" "$said" "$foot_text" ) || true
exit 0
