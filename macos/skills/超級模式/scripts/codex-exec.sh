#!/usr/bin/env bash
# 超級模式 §3 dispatch: hand a task brief to Codex to execute (workspace-write).
# After it returns, Claude MUST review (SKILL 核心規則第 6 條): _last.txt + git status (untracked and
# staged files included) + the full change set. Read the full log only when that evidence is not enough.
# Usage:
#   codex-exec.sh -d <dir> -f <brief-file> [-q] [-o <out>] [-s <schema.json>]
#   codex-exec.sh -d <dir> -p "<brief>"   (DEPRECATED stage 1: warns, still runs;
#                                          -p together with -f is now a hard error)
#   -q  quiet: stdout 只印一行摘要（配 run_in_background 派工建議一律帶）
#   -o  派工成功時，最終回覆另存一份到這個路徑。codex 一律先寫本次專屬的
#       ~/.claude/super-mode-logs/codex_exec_<ts>_last.txt（--output-last-message），exit 0、逐字稿完整、
#       確認有內容才複製過去；失敗時這個檔不動，本次回覆只留在 _last.txt。
#   codex 回 0 但沒有本次最終回覆 → exit 46 + EXEC_LAST_MESSAGE_MISSING；複製到 -o 失敗 → exit 46 + EXEC_OUTFILE_FAILED。
#   -s  JSON schema 檔路徑(--output-schema, opt-in)：讓最終回覆符合固定結構、好機器驗收
# 派工一律 run_in_background:true（重任務常超過前景時限）。gate 不無條件放行本腳本(I4)。
set -euo pipefail
dir="" prompt="" pfile="" outfile="" quiet="0" schema=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--dir) dir="${2:-}"; shift 2 ;;
    -p|--prompt) prompt="${2:-}"; shift 2 ;;
    -f|--prompt-file) pfile="${2:-}"; shift 2 ;;
    -o|--out) outfile="${2:-}"; shift 2 ;;
    -q|--quiet) quiet="1"; shift ;;
    -s|--schema-file) schema="${2:-}"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
[ -n "$dir" ] || { echo "need -d <dir>" >&2; exit 2; }
# C5 stage 1：舊行為是兩個都給就靜默採用 -f(呼叫端不會發現自己的 inline 被丟掉) → fail-fast。
if [ -n "$pfile" ] && [ -n "$prompt" ]; then
  echo "同時給了 -p 與 -f：語意不明確(舊行為靜默採用 -f)，拒絕執行。請只給 -f <brief-file>。" >&2; exit 2
fi
if   [ -n "$pfile" ]; then p="$(cat "$pfile")"
elif [ -n "$prompt" ]; then
  p="$prompt"
  echo "[DEPRECATED] -p/--prompt(inline) 將於未來版本改為錯誤。inline 簡報含 ; | & 等標點會被 consult-gate 的指令解析誤判成串接指令而擋下。請改用 -f <brief-file>：簡報寫進 scratchpad(gate 豁免路徑)再傳路徑。" >&2
else echo "need -f <brief-file> (preferred) or -p (deprecated)" >&2; exit 2; fi
# ⚠️ 不用 `[ -n "${p//[[:space:]]/}" ]`：bash 3.2（macOS 內建的 /bin/bash）在 UTF-8 locale 下對含空白的
#    大字串做樣式取代是平方時間——19.5 KB 中文簡報實測 47 秒，還沒呼叫 codex 就卡住（2026-12-15 實測；
#    codex-consult.sh 同一段在 2026-11-18 已改）。case 的樣式比對是線性的，語義相同：只有空白＝空簡報。
case "$p" in
  *[![:space:]]*) ;;
  *) echo "brief is empty" >&2; exit 2 ;;
esac

# -o：目標在呼叫 codex **之前**就驗（2026-11-18）。等派工跑完才發現寫不進去，worker 已經改完檔了。
# 相對路徑以呼叫端的 cwd 解析（交付由本腳本做，不再交給 codex 配合 -C 解讀）。
if [ -n "$outfile" ]; then
  [ ! -d "$outfile" ] || { echo "-o 必須是檔案路徑，這是目錄: ${outfile}" >&2; exit 2; }
  out_dir="$(dirname "$outfile")"
  [ -d "$out_dir" ] || { echo "-o 的目錄不存在: ${out_dir}" >&2; exit 2; }
fi

# -s：轉絕對路徑(-C 會換工作根) + 啟動 codex 前先驗 JSON 可解析(fail-fast)
schema_args=()
if [ -n "$schema" ]; then
  [ -f "$schema" ] || { echo "schema not found: $schema" >&2; exit 2; }
  schema="$(cd "$(dirname "$schema")" && pwd)/$(basename "$schema")"
  node -e 'JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))' "$schema" \
    || { echo "schema is not valid JSON: $schema" >&2; exit 2; }
  schema_args=(--output-schema "$schema")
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
cwd_abs="$(cd "$dir" 2>/dev/null && pwd -P || true)"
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
if ! mkdir -p "$logdir" 2>/dev/null; then
  echo "EXEC_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿目錄 ${logdir}。**尚未呼叫 codex**。" >&2
  exit 46
fi
stamp="$(date +%Y%m%d_%H%M%S)_$(uuidgen | tr 'A-Z' 'a-z' | tr -d '-' | cut -c1-6)"
log="$logdir/codex_exec_${stamp}.txt"
# 在呼叫 codex 之前先建 log：此刻中止安全，還沒有退出碼要保。
if ! : > "$log" 2>/dev/null; then
  echo "EXEC_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿 ${log}。**尚未呼叫 codex**。" >&2
  exit 46
fi
# 逐字稿寫入錯誤只記**第一個**，且**絕不中止**——中止就抓不到 codex 的退出碼。
transcript_error=""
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
last_run="$logdir/codex_exec_${stamp}_last.txt"
out="${outfile:-$last_run}"
has_text() {  # has_text <file>：檔案存在且含非空白字元
  [ -f "$1" ] && grep -q '[^[:space:]]' "$1" 2>/dev/null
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
    ${root_args[@]+"${root_args[@]}"} -C "$dir" \
    ${schema_args[@]+"${schema_args[@]}"} --output-last-message "$last_run" \
    < "$brief_tmp" 2> "$err_tmp" | tee -a "$log" > /dev/null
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
    ${root_args[@]+"${root_args[@]}"} -C "$dir" \
    ${schema_args[@]+"${schema_args[@]}"} --output-last-message "$last_run" \
    < "$brief_tmp" 2> "$err_tmp" | tee -a "$log"
  # ⚠️ 同一語句整包複製 PIPESTATUS —— 賦值本身會重設它（見 codex-consult.sh 同段註解）。
  pipe_rc=("${PIPESTATUS[@]}")
  code=${pipe_rc[0]}
  log_tee_rc=${pipe_rc[1]:-0}
  if [ "$log_tee_rc" -ne 0 ]; then transcript_error="逐字稿寫入失敗 (tee rc=$log_tee_rc)"; fi
fi
set -e
stderr_text=""
if [ -f "$err_tmp" ]; then
  # ⚠️ cat 失敗不得靜默吞掉（2026-08-28）：讀不到 stderr ⇒ (a) 配額分類器看不到訊息、
  #    會回原始 rc 而不是 42；(b) code=0 時仍會鑄證，違反「逐字稿壞掉不得鑄證」。
  #    Windows 版一直有 catch（→ transcriptErrors → 不鑄證），POSIX 這側原本沒有＝三平台不等價。
  #    用 `if !` 取代 `|| true`：條件語境不觸發 set -e，又能真的看見失敗。
  if ! stderr_text="$(cat "$err_tmp" 2>/dev/null)"; then
    stderr_text=""
    [ -n "$transcript_error" ] || transcript_error="讀取 stderr 暫存檔失敗"
  fi
fi
# 原本這一行在 set -e 之下失敗就中止，而它在擷取 code 之後、裁決之前 → rc 塌成 1。
# ⚠️ 必須用子 shell：`{ ...; } >> file` 在**重導向失敗**時複合命令的退出碼仍是 0，
#    守衛會變成永遠不觸發的空殼（bash 5.3 實測）。`( ... )` 才會回非零。
if ! ( { echo "===== STDERR ====="; printf '%s\n' "$stderr_text"; } >> "$log" ) 2>/dev/null; then
  [ -n "$transcript_error" ] || transcript_error="逐字稿 stderr 區段寫入失敗"
fi
# ⚠️ 收尾一律 `|| true`：從擷取退出碼到裁決之間**不得有任何可以中止的裸指令**，
#    而逐行判斷「這行在 capture 前還是後」正是本批反覆出錯的來源，所以一致套用。
#    TMPDIR 中途失去刪除權限就會讓 rm 非零 → set -e 中止 → rc 塌成 1、哨兵被吞。
#    （2026-08-19 Codex 第七輪抓到。）
rm -f "$brief_tmp" "$err_tmp" || true

# 本次最終回覆：有內容才算數；有 -o 而且派工成功才交付過去。失敗也交付的話，會蓋掉同一路徑上次成功的結果。
# ⚠️ 這一段在擷取 code 之後、裁決之前：一律用 `if` 包，不得有可以中止的裸指令（理由見上方 rm 的註解）。
last_ok=0
if has_text "$last_run"; then last_ok=1; fi
deliver_err=""
if [ "$last_ok" -eq 1 ] && [ -n "$outfile" ] && [ "$code" -eq 0 ] && [ -z "$transcript_error" ]; then
  if deliver_err="$(cp -f -- "$last_run" "$outfile" 2>&1)"; then
    deliver_err=""
  elif [ -z "$deliver_err" ]; then
    deliver_err="cp 失敗（無訊息）"
  fi
fi
# 錯誤訊息裡的「本次最終回覆在哪」：只指向確實是本次產物的檔，免得主線去讀不存在的檔或 -o 的舊檔。
last_note="$last_run"
if [ "$last_ok" -ne 1 ]; then last_note="（本次沒有產生）"; fi
stale_note=""
if [ -n "$outfile" ]; then stale_note=" -o 目標 ${outfile} 沒有更新；裡面若有內容，是先前留下的。"; fi

if [ "$code" -eq 0 ]; then
  # codex 成功但逐字稿寫壞 → 不得回報成功：派工的逐字稿是後續驗收的唯一依據。
  if [ -n "$transcript_error" ]; then
    echo "EXEC_TRANSCRIPT_FAILED: codex 成功 (exit 0)，但逐字稿寫入失敗 -- $transcript_error transcript(可能不完整): $log ; last message: ${last_note}${stale_note}" >&2
    exit 46
  fi
  # codex 成功但沒有本次的最終回覆 → 不得回報成功：它是主線收工審查的第一份輸入（SKILL 核心規則第 6 條），缺件等於少了驗收材料。
  if [ "$last_ok" -ne 1 ]; then
    echo "EXEC_LAST_MESSAGE_MISSING: codex 成功 (exit 0)，但沒有產生本次的最終回覆（${last_run} 不存在或只有空白）。worker 可能已經改檔：先核對 git status／git diff 與逐字稿，不要直接重派。${stale_note} transcript: ${log}" >&2
    exit 46
  fi
  if [ -n "$deliver_err" ]; then
    echo "EXEC_OUTFILE_FAILED: codex 成功 (exit 0)，本次最終回覆在 ${last_run}，但寫不進 -o 目標 ${outfile} -- ${deliver_err} 。${outfile} 若有內容，是先前留下的。transcript: ${log}" >&2
    exit 46
  fi
  echo "exec OK -- transcript: $log ; last message: ${out}${root_note}"
else
  # 非零：原樣傳回退出碼，並附上本次有沒有最終回覆，以及 codex 自己的錯誤行。
  echo "codex-exec: codex exited [$code]. transcript: $log$(transcript_note) ; last message: ${last_note}${stale_note}$(codex_error_note "$stderr_text")" >&2
fi
exit "$code"
