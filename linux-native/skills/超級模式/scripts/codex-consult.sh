#!/usr/bin/env bash
# 超級模式 §3.5 advice gate: read-only adversarial second opinion from Codex.
# Codex writes nothing — it only reviews the evidence/options you give it.
# On success, writes a repo-scoped consult token so the consult-gate hook lets
# matching mutating actions through for 20 min.
# Usage:
#   codex-consult.sh -d <dir> -f <brief-file>   (THE way — brief written to scratchpad)
#   codex-consult.sh -d <dir> -p "<brief>"      (DEPRECATED stage 1: warns, still runs;
#                                                ; | & in inline briefs get gate-blocked.
#                                                -p together with -f is now a hard error.)
#   codex-consult.sh -d <dir> -n -f <brief>     (discussion mode — no consult-gate credential)
#   -s <schema.json>  optional (T2b): constrain Codex's reply to a JSON schema (--output-schema); read-only/ephemeral unchanged
# Tool timeout: 360000ms. Transcript: ~/.claude/super-mode-logs/codex_consult_<ts>.txt
# Exit 42 + CONSULT_UNAVAILABLE_QUOTA = quota/auth failure -> STOP retrying, report to user.
set -euo pipefail
# 相對 -d、schema 與腳本路徑均相對於呼叫端，不能讓 CDPATH 改變目錄或污染 pwd 輸出。
unset CDPATH
dir="" prompt="" pfile="" nocred=0 schema=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--dir) dir="${2:-}"; shift 2 ;;
    -p|--prompt) prompt="${2:-}"; shift 2 ;;
    -f|--prompt-file) pfile="${2:-}"; shift 2 ;;
    -n|--no-credential) nocred=1; shift ;;
    -s|--schema-file) schema="${2:-}"; shift 2 ;;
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
  echo "[DEPRECATED] -p/--prompt(inline) 將於未來版本改為錯誤。inline 簡報含 ; | & 等標點會被 consult-gate 的指令解析誤判成串接指令而擋下。請改用 -f <brief-file>：簡報寫進 scratchpad(gate 豁免路徑)再傳路徑。" >&2
else echo "need -f <brief-file> (preferred) or -p (deprecated)" >&2; exit 2; fi
# ⚠️ 不用 `[ -n "${p//[[:space:]]/}" ]`：bash 3.2（macOS 內建的 /bin/bash）對含空白的大字串做樣式取代
#    是平方時間——100 KB 約 5 秒，超過 1 MiB 要十幾分鐘，還沒呼叫 codex 就卡住（2026-11-18 實測）。
#    case 的樣式比對是線性的，語義相同：只有空白＝空簡報。
case "$p" in
  *[![:space:]]*) ;;
  *) echo "prompt is empty" >&2; exit 2 ;;
esac

# ── validator（憑證鑄造判準）─────────────────────────────────────────────────
# 判準是 Linux、Windows、macOS 共用的單一 node 模組 lib/consult-answer.js。這裡只負責「找到 node、
# 找到模組、確認它真的活著」——任何判準邏輯都不在這支裡（那正是要消除的副本）。
here="$(cd -- "$(dirname -- "$0")" && pwd)"
validator="$here/../lib/consult-answer.js"

resolve_node() {
  # 1) SUPER_MODE_NODE 若有設就必須有效——**不靜默退回 PATH**。設了卻壞掉是設定錯誤，
  #    默默改用別的 node 會讓使用者以為自己指定的那支在跑。
  if [ -n "${SUPER_MODE_NODE:-}" ]; then
    [ -x "$SUPER_MODE_NODE" ] || { echo "SUPER_MODE_NODE 指向不存在或不可執行的檔案: $SUPER_MODE_NODE" >&2; return 1; }
    printf '%s' "$SUPER_MODE_NODE"; return 0
  fi
  # 2) PATH 上的 node。⚠️ gate hook 走的是 settings.json 裡的**絕對路徑**，所以
  #    「hook 正常但 caller 找不到 node」是真的會發生的組合。
  if command -v node >/dev/null 2>&1; then command -v node; return 0; fi
  # 3) repo 文件明載過的可攜安裝位置（Linux CI／WSL 常見）。
  if [ -x "$HOME/.local/node/bin/node" ]; then printf '%s' "$HOME/.local/node/bin/node"; return 0; fi
  return 1
}

# 一律以 argv 呼叫（不拼字串、不過 eval）。回：VOUT / VERR / VCODE
# ⚠️ mktemp 失敗也屬「逐字稿/輸入不可用」，走 46；原本在 set -e 之下是靜默 rc 1。
# ⚠️ mk_or_46 在兩個階段都會被呼叫：呼叫 codex 之前（preflight 與各暫存檔），以及 codex 跑完後的
#    答案驗證（run_validator）。訊息照 codex_ran 分開寫——後者原本也寫「尚未呼叫 codex」，
#    呼叫端會把一次已經發生的諮詢當成沒發生（2026-11-18）。
codex_ran=0   # 0＝還沒呼叫 codex；codex 的 pipeline 結束後設成 1
mk_or_46() {  # mk_or_46 <label> <template>
  _t="$(mktemp "$2" 2>/dev/null)" || {
    if [ "$codex_ran" -eq 1 ]; then
      echo "CONSULT_TRANSCRIPT_UNAVAILABLE: 無法建立$1暫存檔（${TMPDIR:-/tmp} 不可寫？）。**codex 已執行完畢**，但回覆尚未經判準驗證，不能當成有效諮詢；未鑄造憑證，**既有憑證（若有）未被移除**。transcript: ${log:-<未知>}" >&2
    else
      echo "CONSULT_TRANSCRIPT_UNAVAILABLE: 無法建立$1暫存檔（${TMPDIR:-/tmp} 不可寫？）。**尚未呼叫 codex**，未鑄造憑證。" >&2
    fi
    exit 46   # mk_or_46
  }
  printf '%s' "$_t"
}
run_validator() {
  _vout="$(mk_or_46 '判準 stdout' "${TMPDIR:-/tmp}/consult_v_out_XXXXXX")"
  _verr="$(mk_or_46 '判準 stderr' "${TMPDIR:-/tmp}/consult_v_err_XXXXXX")"
  set +e
  "$node_exe" "$validator" --answer-file "$1" ${2:+$2} ${3:+$3} > "$_vout" 2> "$_verr"
  VCODE=$?
  set -e
  VOUT="$(cat "$_vout")"; VERR="$(cat "$_verr")"
# ⚠️ 收尾一律 `|| true`：從擷取退出碼到裁決之間**不得有任何可以中止的裸指令**，
#    而逐行判斷「這行在 capture 前還是後」正是本批反覆出錯的來源，所以一致套用。
#    TMPDIR 中途失去刪除權限就會讓 rm 非零 → set -e 中止 → rc 塌成 1、哨兵被吞。
#    （2026-08-19 Codex 第七輪抓到。）
  rm -f "$_vout" "$_verr" || true
}

# 判準跑不起來時附上 node 自己的 stderr（例如 error while loading shared libraries），否則訊息只會把人指向判準模組。
# 收成一行再截短：node 的錯誤常在前幾行的堆疊位置之後。
validator_err_note() {
  _v="$(printf '%s' "$VERR" | LC_ALL=C tr '\000-\037\177' ' ' | LC_ALL=C tr -s ' ' || true)"
  _v="${_v# }"
  [ -n "$_v" ] || return 0
  if [ "${#_v}" -gt 300 ]; then _v="${_v:0:300}…"; fi
  printf ' node 的 stderr（原文）：%s' "$_v"
}

# ⚠️ 不可只看 exit 0：空模組、被截斷的檔、被 shim 掉的 node 都會自然 exit 0。
# ⚠️ 也**不可只比前綴**：`CONSULT-ANSWER-OK-FAKE verdict ALLOW` 會通過前綴檢查
#    （2026-08-18 設計審查實測）。成功的定義是「stdout 恰好一行、且完全符合哨兵文法」。
validator_sentinel_ok() {
  [ "$(printf '%s' "$VOUT" | grep -c '[^[:space:]]')" -eq 1 ] || return 1
  printf '%s' "$VOUT" | grep -qE '^CONSULT-ANSWER-OK (discussion|json|verdict (ALLOW|BLOCK))$'
}

node_exe="$(resolve_node)" || {
  echo "CONSULT_VALIDATOR_UNAVAILABLE: 找不到 node（PATH 上沒有，未設 SUPER_MODE_NODE，也沒有 ~/.local/node/bin/node）。未鑄造憑證，**既有憑證未變**。修法：把 node 加進 PATH，或設 SUPER_MODE_NODE 指向 node 執行檔（gate hook 用的是 settings.json 裡的絕對路徑，所以 hook 正常不代表 caller 找得到 node）。" >&2
  exit 45
}
[ -f "$validator" ] || {
  echo "CONSULT_VALIDATOR_UNAVAILABLE: 找不到判準模組: ${validator}。未鑄造憑證，**既有憑證未變**。" >&2
  exit 45
}

# preflight：在燒掉一次諮詢**之前**就確認判準跑得動，而且不是「永遠放行」或「永遠拒絕」。
# 兩個探針缺一不可——只驗好樣本會放過 always-OK 的空模組，只驗壞樣本會放過 always-43。
_pf_good="$(mk_or_46 'preflight 正例' "${TMPDIR:-/tmp}/consult_pf_g_XXXXXX")"
_pf_bad="$(mk_or_46 'preflight 負例' "${TMPDIR:-/tmp}/consult_pf_b_XXXXXX")"
printf 'ALLOW: preflight\n%s\n' "$(printf 'x%.0s' $(seq 60))" > "$_pf_good"
printf 'hi' > "$_pf_bad"
run_validator "$_pf_good"
if [ "$VCODE" -ne 0 ] || ! validator_sentinel_ok; then
  rm -f "$_pf_good" "$_pf_bad" || true
  echo "CONSULT_VALIDATOR_UNAVAILABLE: 判準 preflight 失敗（好樣本 exit=$VCODE stdout='$VOUT'）。未鑄造憑證，**既有憑證未變**。$(validator_err_note)" >&2
  exit 45
fi
run_validator "$_pf_bad"
if [ "$VCODE" -ne 43 ]; then
  rm -f "$_pf_good" "$_pf_bad" || true
  echo "CONSULT_VALIDATOR_UNAVAILABLE: 判準 preflight 失敗（壞樣本沒被擋，exit=${VCODE}）—— 判準可能是空的或被替換。未鑄造憑證，**既有憑證未變**。$(validator_err_note)" >&2
  exit 45
fi
rm -f "$_pf_good" "$_pf_bad" || true

# T2b: -s 轉絕對路徑(-C 換工作根) + 啟動 codex 前先驗 JSON 可解析(fail-fast)；只約束輸出形狀，不改沙箱(read-only/ephemeral 不變)。
schema_args=()
if [ -n "$schema" ]; then
  [ -f "$schema" ] || { echo "schema not found: $schema" >&2; exit 2; }
  schema="$(cd -- "$(dirname -- "$schema")" && pwd)/$(basename -- "$schema")"
  # 走 validator 的 --check-json：用**同一支** node（resolve_node 找到的那支）、
  # 而且讓「哪個 JSON parser 說了算」只有一個入口。
  # （Windows 那邊還多一個理由：WinPS 5.1 會弄壞 `-e` 的內嵌腳本引號。三平台統一用同一條路。）
  "$node_exe" "$validator" --check-json "$schema" \
    || { echo "schema is not valid JSON (strict, node): $schema" >&2; exit 2; }
  schema_args=(--output-schema "$schema")
fi

# 專案指示根（2026-10-20）：與 codex-exec.sh 同一段，理由見該檔。只決定帶不帶單次
# project_root_markers 覆寫；-C 仍是 -d、唯讀/ephemeral 不變。
# ⚠️ 本支用 --ephemeral，不留 rollout：不能拿「沒有 rollout」判定 AGENTS.md 漏載。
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
  instr_root="$git_dir"
  if [ "${#marker_dir}" -gt "${#instr_root}" ]; then instr_root="$marker_dir"; fi
  if [ -z "$instr_root" ]; then instr_root="none (cwd only)"; fi
fi
root_note=" ; cwd: ${cwd_abs:-$dir} ; instructions root: ${instr_root} ; project_root_markers override: ${root_override}"

logdir="$HOME/.claude/super-mode-logs"
# 舊版可能留下 0755 目錄。只收緊專用目錄，不跟隨連結改別處權限，也不改 Codex 的 umask。
if ! ( umask 077 && mkdir -p -m 700 -- "$logdir" &&
       [[ ! -L "$logdir" && -O "$logdir" ]] && chmod go-rwx -- "$logdir" ) 2>/dev/null; then
  echo "CONSULT_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿目錄或限制其存取權限 ${logdir}。**尚未呼叫 codex**，未鑄造憑證。" >&2
  exit 46
fi
# GNU od 直接讀三個隨機位元組，與 codex-exec 使用相同格式，不依賴 uuidgen。
# 保留 consult 在亂數來源不可用時用 PID 的行為，cleanup 也認得這類檔名。
if ! rand6="$(od -An -tx1 -N3 /dev/urandom 2>/dev/null | tr -d ' \n')" || ! [[ $rand6 =~ ^[0-9a-f]{6}$ ]]; then
  rand6="$$"
fi
stamp="$(date +%Y%m%d_%H%M%S)_${rand6}"
log="$logdir/codex_consult_${stamp}.txt"
# 先建立私有空檔再交給 tee。遇到名稱碰撞就停止，避免截斷既有檔案。
if ! ( umask 077 && set -C && [[ ! -e "$log" && ! -L "$log" ]] &&
       : > "$log" && chmod 600 -- "$log" ) 2>/dev/null ||
   ! exec {log_fd}< "$log" || [[ ! "$log" -ef "/proc/self/fd/$log_fd" ]]; then
  echo "CONSULT_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿 ${log}。**尚未呼叫 codex**，未鑄造憑證。" >&2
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
brief_tmp="$(mk_or_46 '簡報' "${TMPDIR:-/tmp}/codex_brief_XXXXXX")"
err_tmp="$(mk_or_46 'stderr' "${TMPDIR:-/tmp}/codex_err_XXXXXX")"
# codex 的 **stdout 專用**副本，餵給判準用。⚠️ 不能拿 $log 代替：log 事後會被接上
# "===== STDERR =====" 區段，把 stderr 一起送進判準會改變裁決（schema 模式的 JSON 解析尤其）。
ans_tmp="$(mk_or_46 'answer' "${TMPDIR:-/tmp}/codex_answer_XXXXXX")"
# ⚠️ mk_or_46 只證明「建得出空檔」；真正的寫入仍可能失敗（滿碟／配額／權限中途改變）。
#    寫不進去 = codex 收不到輸入，屬「尚未呼叫 codex」的 46，不是靜默 rc 1。
if ! printf '%s' "$p" > "$brief_tmp" 2>/dev/null; then
  echo "CONSULT_TRANSCRIPT_UNAVAILABLE: 無法寫入暫存簡報 ${brief_tmp}。**尚未呼叫 codex**，未鑄造憑證。" >&2
  exit 46
fi
# 憑證的 brief_sha256 在這裡就從暫存簡報算好（2026-11-18）：
#   - ${brief_tmp} 在裁決之前就會被刪；算不出來也要在燒掉一次諮詢**之前**失敗。
#   - 只把檔案路徑交給 node、不經環境變數傳簡報內容。舊版把整份簡報放進 CONSULT_BRIEF，
#     Linux 對單一環境字串有長度限制，大簡報會讓 exec 失敗，諮詢跑完才 exit 44。
#   - 內容與舊版相同：${brief_tmp} 就是 printf '%s' "$p" 的位元組。討論模式（-n）不鑄證，不算。
brief_sha=""
if [ "$nocred" -ne 1 ]; then
  brief_sha="$("$node_exe" -e 'process.stdout.write(require("crypto").createHash("sha256").update(require("fs").readFileSync(process.argv[1])).digest("hex"))' "$brief_tmp" 2>/dev/null)" || brief_sha=""
  if ! [[ $brief_sha =~ ^[0123456789abcdef]{64}$ ]]; then
    rm -f "$brief_tmp" "$err_tmp" "$ans_tmp" || true
    echo "CONSULT_TRANSCRIPT_UNAVAILABLE: 無法從暫存簡報 ${brief_tmp} 算出 brief_sha256（檔案讀不回來，或 node 執行失敗）。**尚未呼叫 codex**，未鑄造憑證。" >&2
    exit 46
  fi
fi

# 簡報走 stdin(< file)避開引號/長度/word-split；stderr 導獨立檔再併 log，絕不 2>&1。
# --ephemeral：短命唯讀諮詢不留 codex session 檔。
set +e
# memories 隔離(2026-07-10)：Codex 全域 config 開了 [memories]，會把過往記憶注入 session。
# consult 要當「獨立第二意見」→ use_memories=false 斷讀入(否則反方審查被過往記憶污染)、
# generate_memories=false 斷寫出(否則簡報進全域 memories，下次 consult 又讀到，自我強化閉環)。
# 審核者固定 user（2026-12-23）：0.180.0 對 read-only 的預設本來就是人工審核；寫明是防 config.toml 日後設成自動審查，
# 讓唯讀諮詢跟著能在沙箱外執行。用 -c 的理由見 codex-exec.sh。
# 0.144.1(Windows 實測)：關掉後 NO_MEMORIES_VISIBLE、exit 0、MCP 工具面/沙箱邊界皆不受影響。
codex exec --sandbox read-only --ephemeral --skip-git-repo-check \
  -c approvals_reviewer=user -c memories.use_memories=false -c memories.generate_memories=false \
  ${root_args[@]+"${root_args[@]}"} -C "$dir" \
  ${schema_args[@]+"${schema_args[@]}"} \
  < "$brief_tmp" {log_fd}<&- 2> "$err_tmp" | tee -a "$log_ref" | tee "$ans_tmp"
# ⚠️ PIPESTATUS 必須在**同一個語句**整包複製：任何 simple command（包含
#    `code=${PIPESTATUS[0]}` 這種賦值）都會把它重設成單元素陣列，
#    下一行再讀 ${PIPESTATUS[1]} 在 set -u 之下就是 unbound variable → rc 1。
pipe_rc=("${PIPESTATUS[@]}")
set -e
code=${pipe_rc[0]}
log_tee_rc=${pipe_rc[1]:-0}
ans_tee_rc=${pipe_rc[2]:-0}
codex_ran=1
# tee 失敗＝逐字稿殘缺。原本完全被忽略，於是「log 寫不出去」照樣回報成功並鑄證。
if [ "$log_tee_rc" -ne 0 ]; then transcript_error="逐字稿寫入失敗 (tee rc=$log_tee_rc)"; fi
if [ "$ans_tee_rc" -ne 0 ]; then
  [ -n "$transcript_error" ] || transcript_error="判準用 answer 暫存檔寫入失敗 (tee rc=$ans_tee_rc)"
fi

# ⚠️ 先把 raw stderr 讀進變數，**之後**才准刪 temp。裁決只吃這份副本，不回頭讀 $log
#    ——把「分類正確性」綁在磁碟寫入成功上，正是最需要正確分類時最會失手的設計。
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
# 逐字稿的 stderr 區段：best-effort。原本這一行在 set -e 之下失敗就中止，
# 而它就在擷取 code 之後、裁決之前 → rc 塌成 1、哨兵消失（與 Windows 同型）。
# ⚠️ 必須用子 shell：`{ ...; } >> file` 在**重導向失敗**時複合命令的退出碼仍是 0，
#    守衛會變成永遠不觸發的空殼（bash 5.3 實測）。`( ... )` 才會回非零。
if transcript_current && ! ( { echo "===== STDERR ====="; printf '%s\n' "$stderr_text"; } >> "$log_ref" ) 2>/dev/null; then
  [ -n "$transcript_error" ] || transcript_error="逐字稿 stderr 區段寫入失敗"
fi
rm -f "$brief_tmp" "$err_tmp" || true

if [ "$code" -eq 0 ]; then
  if [ -z "$transcript_error" ]; then
    v_nocred=""; [ "$nocred" -eq 1 ] && v_nocred="--no-credential"
    v_schema=""; [ -n "$schema" ] && v_schema="--schema"
    run_validator "$ans_tmp" "$v_nocred" "$v_schema"
  fi
  rm -f "$ans_tmp" || true
  # codex 成功但逐字稿寫壞 → 不得鑄證。憑證是「這次諮詢真的發生過」的收據，
  # 逐字稿是它唯一的稽核痕跡；沒有痕跡就不該發收據。
  if [ -n "$transcript_error" ] || ! transcript_current; then
    echo "CONSULT_TRANSCRIPT_FAILED: codex 成功 (exit 0)，但逐字稿寫入失敗 -- $transcript_error 未鑄造憑證，**既有憑證（若有）未被移除**。transcript(可能不完整): $log" >&2
    exit 46
  fi
  # ⚠️ 2026-08-18：codex exit 0 **不再等於**可以鑄證。舊行為讓 codex 回空字串或幾個字
  #    也照樣解鎖 gate 20 分鐘，而那種情況通常正代表諮詢其實沒送到。
  #    判準本體在 Linux、Windows、macOS 共用的 lib/consult-answer.js，這裡只負責叫它並看結果。
  if [ "$VCODE" -eq 43 ]; then
    echo "$VERR transcript: $log" >&2
    echo "（未鑄造新憑證；**既有憑證（若有）未被移除**，其原本的有效期不受本次影響。）" >&2
    exit 43
  fi
  if [ "$VCODE" -ne 0 ] || ! validator_sentinel_ok; then
    # exit 0 但沒有哨兵 = 判準沒真的跑（空模組／被截斷／被 shim 掉的 node 都會自然 exit 0）。
    echo "CONSULT_VALIDATOR_UNAVAILABLE: 判準回了 exit $VCODE 但沒有預期的成功哨兵（stdout='$VOUT'）。未鑄造憑證，**既有憑證未變**。transcript: ${log}$(validator_err_note)" >&2
    exit 45
  fi

  if [ "$nocred" -eq 1 ]; then
    # discussion-partner mode: read-only consult without minting the gate credential
    echo "consult OK -- no credential (discussion mode); transcript: ${log}${root_note}"
    exit 0
  fi
  repo="$(cd -- "$dir" 2>/dev/null && pwd || echo "$dir")"
  # 憑證改成「同目錄暫存 → 寫入並 fsync → 讀回驗證 → 單一 rename」。
  # ⚠️ 失敗時**刻意不刪除舊憑證**：那可能是另一個 session 還在用的合法收據，刪它等於
  #    引進撤銷語義（那是「動作授權」那批的事）。改成訊息誠實交代。
  # 2026-11-18：改用開頭就 preflight 過的 ${node_exe}（原本是 python3，但沒有人預檢它：缺 python3
  #    要等幾分鐘諮詢跑完才 exit 44）。欄位不變；腳本走 -e、值走環境變數——不建 here-document
  #    暫存檔，環境裡也只有路徑與雜湊，沒有簡報內容（brief_sha256 在呼叫 codex 前已算好）。
  # ⚠️ mint_js 整段包在 bash 單引號裡：JS 內**不得出現單引號**。
  mint_js='
const fs = require("fs");
const target = process.env.CONSULT_TOKEN_PATH || "";
const sha = process.env.CONSULT_BRIEF_SHA256 || "";
const tmp = target + ".tmp-" + process.pid;
const pad = (n) => String(n).padStart(2, "0");
const d = new Date();
const off = -d.getTimezoneOffset();
// ts 與舊版 time.strftime("%Y-%m-%dT%H:%M:%S%z") 同形：本地時間 + 不帶冒號的時區位移。
// 只供稽核顯示（gate 看的是 repo 與檔案 mtime）。TZ 設成 POSIX 規則字串（如 NPT-5:45）時 node 不認，
// 會退回系統時區，顯示的本地時間與舊版不同；epoch 不受影響。IANA 名稱（Asia/Taipei）兩版一致。
const ts = d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate()) + "T" +
  pad(d.getHours()) + ":" + pad(d.getMinutes()) + ":" + pad(d.getSeconds()) +
  (off < 0 ? "-" : "+") + pad(Math.floor(Math.abs(off) / 60)) + pad(Math.abs(off) % 60);
const payload = JSON.stringify({
  epoch: Math.floor(d.getTime() / 1000),
  ts: ts,
  repo: process.env.CONSULT_REPO || "",
  brief_sha256: sha,
  session: process.env.CONSULT_SESSION || "unknown",
});
let created = false;
try {
  if (!target) throw new Error("CONSULT_TOKEN_PATH 是空的");
  if (!/^[0-9a-f]{64}$/.test(sha)) throw new Error("CONSULT_BRIEF_SHA256 不是 sha256");
  const fd = fs.openSync(tmp, "wx", 0o600);
  created = true;
  try { fs.writeFileSync(fd, payload, "utf8"); fs.fsyncSync(fd); } finally { fs.closeSync(fd); }
  if (fs.readFileSync(tmp, "utf8") !== payload) throw new Error("暫存檔讀回內容與寫入不符");
  fs.renameSync(tmp, target);   // 同目錄單一 rename；內容在成為目標檔之前就已寫完並驗過
} catch (e) {
  if (created) try { fs.unlinkSync(tmp); } catch (e2) { /* 暫存檔本來就不在 */ }
  process.stderr.write(String((e && e.message) || e) + "\n");
  process.exit(1);
}
'
  if ! CONSULT_TOKEN_PATH="$HOME/.claude/.super-mode-consult-ok" CONSULT_REPO="$repo" \
       CONSULT_BRIEF_SHA256="$brief_sha" CONSULT_SESSION="${CLAUDE_SESSION_ID:-unknown}" \
       "$node_exe" -e "$mint_js"
  then
    echo "CONSULT_TOKEN_WRITE_FAILED: 諮詢完成且回覆合格，但憑證寫入失敗。**既有憑證（若有）未被移除**。請檢查 ~/.claude/.super-mode-consult-ok 的權限後重跑。transcript: $log" >&2
    exit 44
  fi
  case "$VOUT" in
    *" BLOCK") echo "consult OK -- credential written (repo=$repo ttl=20m), but Codex 裁決為 BLOCK：被否決的動作與依賴它的後續動作不得執行，先向使用者回報；哪些可以繼續、何時重問見 orchestration §3.5。transcript: ${log}${root_note}" ;;
    *) echo "consult OK -- credential written (repo=$repo ttl=20m); transcript: ${log}${root_note}" ;;
  esac
  exit 0
fi
rm -f "$ans_tmp" || true

# 額度/認證 fail-fast：stderr 已併入 log 後才掃（樣式集中在這一條，codex 改字樣只改這裡）
# ══ 配額/認證分類器（兩層）══════════════════════════════════════════════
# 判準來源是記憶體裡的 stderr，不回頭讀 ${log}（與 Windows 對齊）。
#
# ⚠️ 為什麼不能在整段 stderr 找子字串（2026-08-19 實證，88 份真實逐字稿）：
#    codex 把推理軌跡與工具輸出寫進 stderr，裡面充滿 grep 行號前綴（`…md:401:`）與
#    本 repo 原始碼裡的 CONSULT_UNAVAILABLE_QUOTA 字串；47 份「只在 stderr 命中」的
#    逐字稿幾乎全是**成功**的諮詢。真正的致命錯誤長成「行首 ERROR:、出現在尾端」。
#
# ⚠️ 沒有任何「真的配額耗盡」的樣本 ⇒ 寫不出有證據支撐的精確正例。
#    Tier 1（錯誤行 ∧ 配額字樣）才 fail-fast；Tier 2 只提示、不下判斷。
# ⚠️ 數字用 [^0-9] 圍界而不用 \b：BSD 與 GNU 的 ERE 對 \b 支援不一致。
# ⚠️ 與 Windows 版**語意等價**（repo 規約）：數字兩側用「非英數」圍界。
#    只用 [^0-9] 的話 `auth401beta` 會命中，但 Windows 的 \b401\b 不會 —— 判準就漂了。
quota_re='usage limit|rate limit|spend limit|spend cap|out of credits|(^|[^0-9A-Za-z])429([^0-9A-Za-z]|$)|quota|not logged in|unauthorized|(^|[^0-9A-Za-z])401([^0-9A-Za-z]|$)'
# 錯誤行 = 行首（可有空白）接 ERROR，後面是非英數或行尾。ERRORS 不算、ERROR- 算。
err_line_re='^[[:space:]]*[Ee][Rr][Rr][Oo][Rr]([^0-9A-Za-z]|$)'
# ⚠️ **不要用 `printf … | grep -q`**：`set -o pipefail` 之下，grep -q 命中就立刻結束、
#    關掉管線，printf 收到 SIGPIPE 得 141 ⇒ 整條 pipeline 非零 ⇒ if 判成 false ⇒
#    **明明命中卻被當成沒命中**。小輸入塞得進 pipe buffer 看不出來，大逐字稿才會炸。
#    here-string 不開管線，沒有這個問題（bash 3.2 起支援）。
tail_txt="$(tail -n 40 <<< "$stderr_text" || true)"
err_lines="$(grep -E "$err_line_re" <<< "$tail_txt" || true)"
if grep -qiE "$quota_re" <<< "$err_lines"; then
  # head 也會提早關管線 → 一樣要 || true。
  first_err="$(grep -iE "$quota_re" <<< "$err_lines" | head -n 1 || true)"
  # 討論模式不提 off：旗標與憑證是全機共用的單一檔，沒開超級模式的 session 照做會中斷別的 session，還會清掉舊逐字稿。
  if [ "$nocred" -eq 1 ]; then next_step="本輪以純 Claude 結論交付"
  else next_step="超級模式若是本 session 開的，經使用者同意並先保全逐字稿後，才可跑 super-mode.sh off 降級為一般模式；不是本 session 開的就不要關"; fi
  echo "CONSULT_UNAVAILABLE_QUOTA: 疑似 codex 配額/認證失敗（未確證，exit ${code}）。判準：逐字稿尾端的 codex 錯誤行命中配額/認證字樣 -- $first_err 。停止重試諮詢，向使用者回報；${next_step}。transcript: $log$(transcript_note)" >&2
  exit 42
fi
hint=""
if grep -qiE "$quota_re" <<< "$tail_txt"; then
  hint=" （附註：逐字稿尾端出現配額/認證相關字樣，但不在 codex 的錯誤行上，故未據此判定；若你懷疑真的是額度問題，請自行檢視逐字稿。）"
fi
echo "codex-consult: codex exited [$code] -- no credential written. transcript: $log$(transcript_note)$hint$(codex_error_note "$stderr_text")" >&2
exit "$code"
