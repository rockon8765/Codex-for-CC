#!/usr/bin/env bash
# 超級模式 §3 dispatch preflight: Codex CLI version check + read-only smoke test + 能力面 baseline diff.
# 24h 快取存 ~/.claude/.codex-check-last（-f/--force 強制重查）。
# smoke 失敗會刪除快取，刪不掉時嘗試讓它過期；兩者都失敗時警告使用者改用 -f。
# 能力面 baseline（~/.claude/.codex-check-baseline）：不自動建立——無 baseline 時警示 NO_BASELINE，
# 以 -u/--update-baseline 建立/更新（唯一支援途徑；先過盤點檢查、等 smoke 通過才落檔）。結果以輸出行
# UPDATE_BASELINE=OK / REFUSED / NOT_APPLIED 為權威訊號（被拒回 exit 2，但 smoke 失敗 passthrough 也可能
# 是 2，automation 勿只看 exit code）。唯一有問題的段是 hooks 無法判定、而且已有 baseline 時，其他段照常更新，
# hooks 沿用舊值並寫入 hooks_unconfirmed=<該值最後接受的時間>，哨兵為 `UPDATE_BASELINE=OK（hooks 未確認…）`。姿態 A：漂移只警示、不影響 exit code；依賴旗標缺失時不寫也不採信
# smoke 快取（不讓 24h 快取蓋掉不相容訊號）。
# Tool timeout: 360000ms — smoke test 走 Codex 推理，常超過 2 分鐘預設。
# Linux 版用 GNU stat 讀快取時間；查詢逾時由 Perl 管理行程群組。
set -euo pipefail
# 診斷輸出（CODEX-CHECK-SH-STDERR，2026-10-18；與 Windows codex-check.ps1 的 Write-Diag 等價）：
# - best-effort 寫 stderr：stderr 被關閉、寫入失敗，或讀端已關（SIGPIPE）都吞掉，不得擋住失敗狀態。
#   舊版直接 `echo … >&2`：在 set -e 之下寫入失敗就整支中止（rc 塌成 1、快取沒刪、哨兵消失）；
#   讀端已關時主 shell 會被 SIGPIPE 直接殺掉，連 set +e 的段落也躲不掉。
# - 在子 shell 裡寫：SIGPIPE 只殺掉子 shell，主 shell 拿到非零再被 `|| true` 吞掉
#   （只寫 `echo … >&2 || true` 擋不住 SIGPIPE）。
# - 呼叫端一律**先**完成失敗狀態（刪快取、定退出碼、印 UPDATE_BASELINE=* 哨兵），診斷排在最後。
diag() { ( printf '%s\n' "$1" >&2 ) || true; }
force="0"; update_baseline="0"
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--force) force="1" ;;
    -u|--update-baseline) update_baseline="1" ;;
    *) diag "unknown arg: $1"; exit 2 ;;
  esac
  shift
done

cache="$HOME/.claude/.codex-check-last"
cache_format="format=3"
baseline_file="$HOME/.claude/.codex-check-baseline"
cache_tmp=""
baseline_tmp=""
lastmsg_file=""
smoke_dir=""
list_err=""
smoke_diag=""   # smoke 失敗時的診斷；等失敗狀態都完成後才印（見檔尾）
cleanup_check() {
  rm -f -- "$cache_tmp" "$baseline_tmp" "$list_err" || true
  if [ -n "$smoke_dir" ]; then
    rm -f -- "$smoke_dir/last.txt" "$smoke_dir/.codex-project-root" || true
    rmdir -- "$smoke_dir" || true
  fi
}
trap cleanup_check EXIT
# --update-baseline 通過盤點檢查後先掛起，等 smoke 通過（或快取命中=近期 smoke OK）才真正落檔。
baseline_pending="0"
# hooks 無法判定時沿用 baseline 舊值（見 invoke_baseline_check）：hooks_carry=1 才沿用；ok_note 接在 OK 哨兵後面。
hooks_carry="0"; hooks_since=""; ok_note=""
# consult/exec 腳本實際依賴的 exec 旗標（升級後若從 help 消失＝相容性斷裂訊號，要大聲講）。
# 短旗標 -C/-c 也是真依賴，但 help 內單字母比對誤報率高，不納入探測——其為 CLI 核心介面，
# 消失時上述長旗標幾乎必同動。
required_flags="--ephemeral --output-last-message --output-schema --sandbox --skip-git-repo-check"
# baseline 段落序（也是檔內行序；captured 不參與比對）
cap_sections="codex_version exec_flags plugins mcp features hooks"

# --- 小工具（bash 3.2 相容）-----------------------------------------------------
join_list() {  # $1=newline 清單 $2=分隔字串 → 單行輸出（空清單輸出空字串）
  printf '%s\n' "$1" | awk -v sep="$2" '$0==""{next} {if(n++)printf "%s",sep; printf "%s",$0} END{print ""}'
}
count_list() {  # newline 清單項數
  if [ -z "$1" ]; then echo 0; else printf '%s\n' "$1" | grep -c .; fi
}
emit_lines() {  # 空字串不輸出任何行（餵 comm 用，防幻影空行 diff）
  [ -n "$1" ] && printf '%s\n' "$1"
  return 0
}

# --- H1（前移）：版本抽取。能力面 snapshot 要含版本、快取命中要驗版本一致（堵「24h 內升級
#     仍回報舊結果」的盲點），故每次呼叫先讀。錨定行優先 → 退回第一個版本樣 token → 抽不到留空走 UNKNOWN(installed)。
installed_raw="$(codex --version 2>&1 || true)"
inst_ver="$(printf '%s\n' "$installed_raw" | grep -E '^codex(-cli)?[[:space:]]' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -1 || true)"
[ -n "$inst_ver" ] || inst_ver="$(printf '%s\n' "$installed_raw" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -1 || true)"
disp_line="$(printf '%s\n' "$installed_raw" | grep -E '^codex(-cli)?[[:space:]]' | head -1 || true)"
[ -n "$disp_line" ] || disp_line="$(printf '%s\n' "$installed_raw" | head -1 || true)"

# --- H2 help（前移、單次抓取）：同時供 (a) skill 依賴旗標探測 (b) smoke 的 --output-last-message
#     能力判定。stderr 以 2>&1 合流（真 codex 會往 stderr 印噪音）；rc 必須 =0 才採信——clap 出錯時
#     usage 文字也含旗標名，rc!=0 的輸出不可拿來當 help。整支腳本 exec --help 恰呼叫一次（測試臺 trace 斷言）。
help_out=""
help_ok="0"
if help_out="$(codex exec --help 2>&1)"; then
  [ -n "$help_out" ] && help_ok="1"
fi
# ⚠️ 大 help（>64KB）時 printf | grep -q 會因 grep 提前退出 → printf SIGPIPE → pipefail 誤判 false
#    （t_h2_large_help 抓到）——改用 case 純 shell substring 比對，零管線（鏡像 PS -match 語義）。
use_lastmsg=0
if [ "$help_ok" = "1" ]; then
  case "$help_out" in *--output-last-message*) use_lastmsg=1 ;; esac
fi

# --- 能力面 snapshot：每段 items（排序正規化、newline 清單）+ status 四態（OK/EMPTY/UNPARSEABLE/FAILED）。
# FAILED      = 查詢 rc!=0 或讀取失敗（查不到 ≠ 能力消失，絕不當成「無能力」）；
# UNPARSEABLE = rc=0、有輸出但解析 0 筆（或 mcp state 全 '?'）—— 疑升級改了輸出格式，禁止寫進 baseline
#               （堵「parser 壞掉 → EMPTY → --update-baseline 一鍵洗白」的門，Codex 諮詢 2026-07-16）；
# EMPTY       = rc=0 且原始輸出為空 —— 大概率真的沒有（與非空 baseline 比對時仍走歧義警示）。
# 完整的 features 或外掛表即使全部停用也算 OK，讓最後一項被停用時仍能報告漂移。
# codex <plugin|mcp|features> list 的共用呼叫：有時限，逾時就中止、丟棄輸出、回 142（呼叫端當查詢失敗）。
# 為什麼要時限（2026-12-22）：plugin list 會向遠端抓外掛清單，連線一直不回時原本會無限等，畫面上也沒有任何輸出。
# 不能沿用 npm 那段的 `alarm; exec`：codex 是 node 再叫起原生執行檔，SIGALRM 只殺 node，留下的子行程握著管線，
# $(…) 照樣等到它結束。所以放進自己的行程群組，逾時或被中斷都整組殺掉。
# 外掛段另給 240 秒：遠端目錄沒有快取時要抓完整份（約 2.4 萬筆，2026-12-23 Windows 實測約 120 秒、12-24 macOS 約 220 秒），
# 抓完才寫快取（3 小時有效），太早中止等於每次都白抓。
# CODEX_CHECK_LIST_TIMEOUT_SEC 給使用者調高時限用，測試也靠它縮短時限；兩個時限一起換，不是 1–9999 的整數就用預設值。
list_timeout=60; plugin_timeout=240
case "${CODEX_CHECK_LIST_TIMEOUT_SEC:-}" in
  ''|0*|*[!0-9]*|?????*) ;;
  *) list_timeout="$CODEX_CHECK_LIST_TIMEOUT_SEC"; plugin_timeout="$list_timeout" ;;
esac
# 遠端目錄抓不到時 codex 仍 exit 0，只在 stderr 印一句警告，stdout 剩本機外掛。當成正常會把其餘外掛報成被移除，
# --update-baseline 也會收下殘缺清單 ⇒ 看 stderr，抓到就回 75（呼叫端當查詢失敗）。其他 stderr 是雜訊，照舊忽略。
list_err="$(mktemp "${TMPDIR:-/tmp}/codex-check-list.XXXXXX" 2>/dev/null || true)"
codex_list() {  # codex_list <plugin|mcp|features> <秒>
  local lrc
  perl -e '
    my $t = shift;
    my $pid = fork();
    exit 127 unless defined $pid;
    if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127; }
    my $stop = sub { kill "KILL", -$pid; waitpid($pid, 0); exit $_[0]; };
    $SIG{ALRM} = sub { $stop->(142) };
    $SIG{INT} = $SIG{TERM} = $SIG{HUP} = sub { $stop->(130) };
    alarm $t;
    waitpid($pid, 0);
    exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
  ' "$2" codex "$1" list </dev/null 2>"${list_err:-/dev/null}"
  lrc=$?
  if [ "$lrc" -eq 0 ] && [ "$1" = "plugin" ]; then
    # 讀不到 stderr（暫存檔建不出來）就無法確認清單完整，一樣不採信。
    if [ -z "$list_err" ]; then lrc=76
    else
      grep -q 'failed to list remote marketplace plugins' "$list_err"
      case $? in 0) lrc=75 ;; 1) ;; *) lrc=76 ;; esac
    fi
  fi
  return "$lrc"
}
list_note() {  # list_note <rc> <秒>：逾時或遠端清單抓不到才有內容
  case "$1" in
    142) printf '%s' "：超過 ${2} 秒沒有回應，已中止；清單可能太大或網路太慢，照原樣重跑多半一樣。要調高時限：設環境變數 CODEX_CHECK_LIST_TIMEOUT_SEC（1 到 9999 秒，外掛與 MCP／features 的時限一起換）再跑，並把 Bash 工具的前景時限（timeout）調得更長或改用背景跑；超級模式開著時，這樣跑要先有憑證" ;;
    75) printf '%s' "：遠端外掛清單抓取失敗，只剩本機外掛，結果不採信；多半是連線問題，稍後重跑" ;;
    76) printf '%s' "：讀不到 codex 的錯誤輸出，無法確認清單完整，結果不採信；檢查暫存目錄" ;;
  esac
}

collect_capability_snapshot() {
  local raw rc raw_n unk rf cfg cfg_raw plugin_rows

  cap_plugins_items=""; cap_plugins_status="FAILED"
  raw="$(codex_list plugin "$plugin_timeout")"; rc=$?; cap_plugins_note="$(list_note "$rc" "$plugin_timeout")"
  if [ "$rc" -eq 0 ]; then
    # 保留完整 name@marketplace 識別。全部停用是有效清單，但有一列狀態不明就不接受部分結果。
    if ! plugin_rows="$(printf '%s\n' "$raw" | awk '
      !NF || $0 == "No marketplace plugins found." {next}
      $1 == "PLUGIN" && $2 == "STATUS" {next}
      /^Marketplace `[^`]+`[[:space:]]*$/ {after_title = 1; next}
      after_title {
        after_title = 0
        if ($0 ~ /^\/.*\/marketplace\.json[[:space:]]*$/) next
      }
      { gsub(/^[[:space:]]+|[[:space:]]+$/, "")
        split($0, cols, /[[:space:]][[:space:]]+/)
        state = cols[2]
        if (state == "not installed" || state == "uninstalled" || state == "available") next
        sub(/^installed, */, "", state)
        if (state == "enabled" || state == "disabled") print state, cols[1]
        else exit 1 }')"; then
      cap_plugins_status="UNPARSEABLE"
    elif [ -n "$plugin_rows" ]; then
      cap_plugins_status="OK"
      cap_plugins_items="$(printf '%s\n' "$plugin_rows" | sed -n 's/^enabled //p' | LC_ALL=C sort -u)"
    else cap_plugins_status="EMPTY"; fi
  fi

  cap_mcp_items=""; cap_mcp_status="FAILED"
  raw="$(codex_list mcp "$list_timeout")"; rc=$?; cap_mcp_note="$(list_note "$rc" "$list_timeout")"
  if [ "$rc" -eq 0 ]; then
    # 'No MCP servers configured...' 屬零項 boilerplate → 排除於解析與 rawN（乾淨機器走 EMPTY）
    raw_n="$(printf '%s\n' "$raw" | awk '
      /^[[:space:]]*$/ {next}
      /^[[:space:]]*Name[[:space:]]/ {next}
      /^[[:space:]]*No([[:space:]]|$)/ {next}
      {n++} END{print n+0}')"
    # 不同傳輸的表頭各自標示 Status。從右側定位，避免名稱或命令參數含 disabled 時被誤認。
    cap_mcp_items="$(printf '%s\n' "$raw" | awk '
      /^[[:space:]]*$/ {next}
      /^[[:space:]]*Name[[:space:]]/ {
        tail = -1
        for (i = 2; i <= NF; ++i) if ($i == "Status") tail = NF - i
        next
      }
      /^[[:space:]]*No([[:space:]]|$)/ {next}
      { gsub(/^[[:space:]]+|[[:space:]]+$/, "")
        n = split($0, cols, /[[:space:]][[:space:]]+/)
        st = (NF == 2 ? $2 : (tail >= 0 && n - tail >= 2 ? cols[n - tail] : "?"))
        if (st != "disabled" && st != "enabled") st = "?"
        if ($1 != "") print $1 "[" st "]" }' | LC_ALL=C sort -u)"
    unk="$(printf '%s\n' "$cap_mcp_items" | grep -c '\[?\]$' || true)"
    # state 全部判不出（全 '?'）＝疑格式失真，不是可接受的新能力面 → UNPARSEABLE
    if [ -n "$cap_mcp_items" ] && [ "$unk" -eq "$(count_list "$cap_mcp_items")" ]; then cap_mcp_status="UNPARSEABLE"
    elif [ -n "$cap_mcp_items" ]; then cap_mcp_status="OK"
    elif [ "$raw_n" -gt 0 ]; then cap_mcp_status="UNPARSEABLE"
    else cap_mcp_status="EMPTY"; fi
  fi

  cap_features_items=""; cap_features_status="FAILED"; cap_features_flags=""
  raw="$(codex_list features "$list_timeout")"; rc=$?; cap_features_note="$(list_note "$rc" "$list_timeout")"
  if [ "$rc" -eq 0 ]; then
    raw_n="$(printf '%s\n' "$raw" | awk '
      /^[[:space:]]*$/ {next}
      /^[[:space:]]*No([[:space:]]|$)/ {next}
      {n++} END{print n+0}')"
    # 每列 = "name  stage  state"，只取首(name)尾(enabled)；同名重複時後者覆蓋（鏡像 hashtable 語義）
    # 任一列無法判讀就不接受整份清單，以免洗掉先前啟用的項目。
    cap_features_flags="$(printf '%s\n' "$raw" | awk '
      !NF || $1 == "No" {next}
      NF < 2 || ($NF != "true" && $NF != "false") {bad=1; next}
      { v[$1] = $NF }
      END { if (!bad) for (k in v) print k, v[k] }' | LC_ALL=C sort)"
    # items 由 raw true 列收集（any-true membership，鏡像 PS「見 true 即 append」）；flags 仍 last-wins ——
    # 重複 feature 列時兩平台 baseline 才一致（Codex 反方檢核 2026-07-16）
    cap_features_items="$(printf '%s\n' "$raw" | awk 'NF >= 2 && $NF == "true" {print $1}' | LC_ALL=C sort -u)"
    if [ -n "$cap_features_flags" ]; then cap_features_status="OK"
    elif [ "$raw_n" -gt 0 ]; then cap_features_status="UNPARSEABLE"
    else cap_features_status="EMPTY"; fi
  fi

  # hooks 盤點：config 的 [hooks.state."<id>"] 段＝「受信任、會在 codex exec(含唯讀 consult)時執行」
  # 的 hook——read-only 沙箱心智模型之外的執行面。本地檔自控格式：檔不存在＝真的無 hooks
  # （OK 空、非 EMPTY 歧義）。唯讀讀 config.toml，不改任何檔。
  cap_hooks_items=""; cap_hooks_status="OK"
  # CODEX_HOME 可整個改寫 config/state 根目錄(2026-08-28)；未設定才退回 ~/.codex。
  cfg="${CODEX_HOME:-$HOME/.codex}/config.toml"
  if [ -f "$cfg" ]; then
    if cfg_raw="$(cat "$cfg" 2>/dev/null)"; then
      # full key 是 opaque identity(<source>:<event>:<group>:<handler>)——不得截斷(2026-08-28)：
      # 舊版截斷在 Windows 會把 "C:\...\hooks.json:pre_tool_use:0:0" 折成 "C"，同一磁碟所有
      # hook 碰撞成一筆 → 新增/改動 hook 完全不漂移。hash 在 trusted_hash 的 value，不在 key suffix。
      cap_hooks_items="$(printf '%s\n' "$cfg_raw" | tr -d '\r' | sed -nE 's/^\[hooks\.state\."([^"]+)"\].*$/\1/p' | LC_ALL=C sort -u)"
      # config 內有 hooks.state 段但一筆都解析不到 → UNPARSEABLE。
      # 語義是「無法證明為空」，不是「解析失敗」：TOML 是語意樹，子表可用單引號/裸鍵/點號空白書寫、
      # 也可出現在父表之前，逐行文字掃描一律認不得。且本檢查只讀 base user config——hooks 另可來自
      # hooks.json / project .codex / profile / managed / plugin / -c 覆寫。一律不得寫成「無 hooks」。
      if [ -z "$cap_hooks_items" ]; then
        case "$cfg_raw" in *"hooks.state"*) cap_hooks_status="UNPARSEABLE" ;; esac
      fi
    else
      cap_hooks_status="FAILED"
    fi
  fi

  cap_exec_flags_items=""; cap_exec_flags_status="FAILED"; cap_flags_missing=""
  if [ "$help_ok" = "1" ]; then
    for rf in $required_flags; do
      # 旗標邊界比對：--sandbox 不得被 --sandbox-policy 之類的近似旗標滿足（前後須為空白/,/=/</行界）。
      # grep -c（非 -q）：讀完整輸入才退出，防大 help 下 printf SIGPIPE 噪音（exit code 語義同 -q）。
      if printf '%s\n' "$help_out" | grep -cE "(^|[[:space:],])${rf}([[:space:]=<,]|$)" >/dev/null; then
        cap_exec_flags_items="${cap_exec_flags_items}${cap_exec_flags_items:+
}${rf}"
      else
        cap_flags_missing="${cap_flags_missing}${cap_flags_missing:+
}${rf}"
      fi
    done
    if [ -n "$cap_exec_flags_items" ]; then cap_exec_flags_status="OK"; else cap_exec_flags_status="UNPARSEABLE"; fi
    cap_exec_flags_items="$(printf '%s\n' "$cap_exec_flags_items" | LC_ALL=C sort -u)"
  fi

  cap_codex_version_items=""; cap_codex_version_status="FAILED"
  if [ -n "$inst_ver" ]; then cap_codex_version_items="$inst_ver"; cap_codex_version_status="OK"; fi
}

show_capability_surface() {
  # 唯讀盤點 worker 每次派工實際帶著的能力面（啟用外掛 / MCP / 關鍵旗標）。
  # 全走本地 snapshot、無模型推理，故每次呼叫都印（即使命中 24h smoke 快取），好抓升級造成的能力面漂移。
  local n items hot hot_on f v
  echo "=== Codex worker 能力面（唯讀盤點）==="

  if [ "$cap_plugins_status" = "FAILED" ]; then echo "啟用外掛: (查詢失敗${cap_plugins_note})"
  elif [ "$cap_plugins_status" = "UNPARSEABLE" ]; then echo "啟用外掛: (UNPARSEABLE -- 無法確認完整外掛清單，請人工確認)"
  else
    n="$(count_list "$cap_plugins_items")"; items="$(join_list "$cap_plugins_items" ', ')"
    echo "啟用外掛 (${n}): ${items:-(無)}"
  fi

  if [ "$cap_mcp_status" = "FAILED" ]; then echo "MCP servers: (查詢失敗${cap_mcp_note})"
  elif [ "$cap_mcp_status" = "UNPARSEABLE" ]; then echo "MCP servers: (UNPARSEABLE -- 有輸出但無法解析/state 全 '?'，疑格式失真，請人工確認)"
  else
    n="$(count_list "$cap_mcp_items")"; items="$(join_list "$cap_mcp_items" ', ')"
    echo "MCP servers (${n}): ${items:-(無)}"
  fi

  if [ "$cap_features_status" = "FAILED" ]; then echo "features: (查詢失敗${cap_features_note})"
  elif [ "$cap_features_status" = "UNPARSEABLE" ]; then echo "features: (UNPARSEABLE -- 無法判讀功能狀態，請人工確認)"
  else
    # 「列出所有 enabled=true 的 feature」而非比對固定白名單：升級新增的 stable/true 能力面
    # 會自動被盤到，白名單會漏報漂移(2026-07-10 教訓：hooks/memories/browser_use_full_cdp_access 都不在舊白名單)。
    n="$(count_list "$cap_features_items")"; items="$(join_list "$cap_features_items" ', ')"
    echo "啟用 features (${n}): ${items:-(無)}"
    # 高風險子集：這些若 ON 代表 worker 能力面超出「只讀/只改檔」，升級後尤其要盯。
    hot="hooks memories remote_plugin plugins skill_mcp_dependency_install computer_use browser_use browser_use_external browser_use_full_cdp_access in_app_browser multi_agent apps guardian_approval network_proxy respect_system_proxy"
    hot_on=""
    for f in $hot; do
      v="$(printf '%s\n' "$cap_features_flags" | awk -v k="$f" '$1==k {print $2; exit}')"
      [ "$v" = "true" ] && hot_on="${hot_on}${hot_on:+
}${f}"
    done
    hot_on="$(printf '%s\n' "$hot_on" | LC_ALL=C sort)"
    [ -n "$hot_on" ] && echo "  * 高風險能力面 ON: $(join_list "$hot_on" ', ')"
  fi

  if [ "$cap_hooks_status" = "FAILED" ]; then echo "受信任 hooks: (解析失敗)"
  elif [ "$cap_hooks_status" = "UNPARSEABLE" ]; then echo "受信任 hooks: (UNPARSEABLE -- 本檢查無法證明有效 hook 集合為空；只讀了 base user config，hooks 另可來自 hooks.json/project/profile/managed/plugin/-c 覆寫。請人工確認)"
  elif [ -n "$cap_hooks_items" ]; then
    n="$(count_list "$cap_hooks_items")"
    echo "受信任 hooks (${n}): $(join_list "$cap_hooks_items" ', ')"
  fi

  # skill 依賴旗標探測：升級後旗標從 exec --help 消失＝consult/exec 腳本可能已不相容，要大聲講。
  if [ "$cap_exec_flags_status" = "FAILED" ]; then echo "skill 依賴旗標: (exec --help 查詢失敗，無法探測)"
  elif [ "$cap_exec_flags_status" = "UNPARSEABLE" ]; then echo "skill 依賴旗標: (UNPARSEABLE -- help 有輸出但一個依賴旗標都比對不到，疑 help 格式大改，請人工確認)"
  elif [ -n "$cap_flags_missing" ]; then
    echo "  * 警告: skill 依賴旗標不在 exec --help: $(join_list "$cap_flags_missing" ', ') -- consult/exec 腳本可能已不相容，升級後請重驗"
  fi

  v="$(printf '%s\n' "$cap_features_flags" | awk '$1=="remote_plugin" {print $2; exit}')"
  if { [ "$cap_features_status" != "FAILED" ] && [ "$v" = "true" ]; } || [ -n "$cap_plugins_items" ]; then
    echo "提示: worker 繼承上述全域能力面（>『只改檔』所需）。如需收緊，可於派工時加 --disable <feature> 單次覆寫（例：--disable remote_plugin / --disable plugins）；目前未預設收緊，屬待評估選項。"
  fi
  echo
}

# --- 能力面 baseline：機器 diff 取代「印出來靠人眼比」（2026-07-16，Codex 諮詢定案）。 ---
# 姿態 A：只警示、不改 exit code、不擋派工。唯一更新途徑 = --update-baseline（人為/AI 檢視後的明確動作），
# 絕不因偵測到漂移而自動改寫——否則 baseline 淪為「上次看到什麼」而非「上次接受什麼」。
read_baseline_file() {
  # 結果經全域 bl_state（none/corrupt/ok）與 bl_<段名> 回傳。嚴格 parser：key 只認 ^[a-z_]+=、
  # 只切第一個 =、重複 key＝corrupt、缺任一段 key＝corrupt；corrupt 不自動覆寫（防誤蓋真 baseline）。
  # Windows 寫檔 UTF-8 BOM＋CRLF（使用者可能跨平台同步 home）→ 本 parser 容忍 BOM 與 CRLF。
  bl_state="none"
  bl_format=""; bl_captured=""; bl_codex_version=""; bl_exec_flags=""; bl_plugins=""; bl_mcp=""; bl_features=""; bl_hooks=""; bl_hooks_unconfirmed=""
  [ -f "$baseline_file" ] || return 0
  bl_state="corrupt"
  local line key val k seen=" " first=1 bom=$'\xef\xbb\xbf' key_re='^[a-z_]+$'
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$first" = "1" ]; then line="${line#"$bom"}"; first=0; fi
    line="${line%$'\r'}"
    case "$line" in *=*) ;; *) continue ;; esac
    key="${line%%=*}"; val="${line#*=}"
    [[ "$key" =~ $key_re ]] || continue
    case "$seen" in *" $key "*) return 0 ;; esac   # 重複 key 拒收（嚴格 parser）→ corrupt
    seen="${seen}${key} "
    case "$key" in
      format) bl_format="$val" ;;
      captured) bl_captured="$val" ;;
      codex_version) bl_codex_version="$val" ;;
      exec_flags) bl_exec_flags="$val" ;;
      plugins) bl_plugins="$val" ;;
      mcp) bl_mcp="$val" ;;
      features) bl_features="$val" ;;
      hooks) bl_hooks="$val" ;;
      hooks_unconfirmed) bl_hooks_unconfirmed="$val" ;;   # 選填；沒有這行＝hooks 值是當次確認的
    esac
  done < "$baseline_file"
  [ "$bl_format" = "1" ] || return 0
  for k in $cap_sections; do
    case "$seen" in *" $k "*) ;; *) return 0 ;; esac
  done
  bl_state="ok"
}

write_baseline_file() {
  # 由 if 呼叫，set -e 不會中止函式。每段都要確認成功才能替換已接受的 baseline。
  local k v value captured
  baseline_tmp="$(mktemp -- "${baseline_file}.tmp.XXXXXX")" || return 1
  captured="$(date +%Y-%m-%dT%H:%M:%S%z)" || return 1
  {
    printf 'format=1\ncaptured=%s\n' "$captured" || return 1
    for k in $cap_sections; do
      if [ "$k" = "hooks" ] && [ "$hooks_carry" = "1" ]; then
        printf 'hooks=%s\nhooks_unconfirmed=%s\n' "$bl_hooks" "$hooks_since" || return 1
        continue
      fi
      v="cap_${k}_items"
      value="$(join_list "${!v}" ',')" || return 1
      printf '%s=%s\n' "$k" "$value" || return 1
    done
  } > "$baseline_tmp" || return 1
  # GNU mv -T 禁止把暫存檔移進同名目錄。失敗時保留路徑給 EXIT trap 清理。
  mv -fT -- "$baseline_tmp" "$baseline_file" || return 1
  baseline_tmp=""
}

apply_baseline() {
  if ! write_baseline_file; then
    echo "UPDATE_BASELINE=NOT_APPLIED（baseline 寫入失敗）"
    diag "codex-check: 無法更新能力面 baseline，請檢查路徑與寫入權限：$baseline_file"
    exit 1
  fi
  echo "能力面 baseline 已更新: $baseline_file"
  echo "UPDATE_BASELINE=OK${ok_note}"
}

invoke_baseline_check() {
  local k sv st iv old_csv old_lines new_items added removed rc_a rc_r n bad_sections=""
  for k in $cap_sections; do
    sv="cap_${k}_status"; st="${!sv}"
    if [ "$st" = "FAILED" ] || [ "$st" = "UNPARSEABLE" ]; then
      bad_sections="${bad_sections}${bad_sections:+
}${k}"
    fi
  done
  read_baseline_file

  if [ "$update_baseline" = "1" ]; then
    # hooks 特例（CODEX-CHECK-HOOKS-INVENTORY，2026-12-24）：空的 [hooks.state] 會讓 hooks 永遠 UNPARSEABLE，整份 baseline
    # 就永遠更新不了，其他段的真漂移被埋在舊差異裡。只有它一段有問題、又有接受過的值可沿用時，其他段照常更新；
    # hooks 不寫成空，之後每次都列為 UNKNOWN。讀不到 config（FAILED）、沒有 baseline 或壞檔 → 照舊拒絕。
    if [ "$bad_sections" = "hooks" ] && [ "$cap_hooks_status" = "UNPARSEABLE" ] && [ "$bl_state" = "ok" ]; then
      hooks_carry="1"; bad_sections=""
      hooks_since="${bl_hooks_unconfirmed:-${bl_captured:-unknown}}"   # 連續沿用時保留最初的時間
      ok_note="（hooks 未確認，沿用 ${hooks_since} 的值）"
      echo "  * 注意: hooks 段無法判定 -- 其他段照常更新，hooks 沿用 baseline 舊值並標為未確認"
    fi
    if [ -n "$bad_sections" ]; then
      # 使用者明確要求 mutation 卻被拒 → exit 2（誠實命令契約：exit 0 會讓 automation 誤以為已接受）。
      # marker 行是權威訊號：smoke 失敗 passthrough 也可能 exit 2，單看 exit code 有歧義。
      # CODEX-CHECK-SH-STDERR：先送權威哨兵，理由（診斷）排在後面、best-effort（見 diag）。
      echo "UPDATE_BASELINE=REFUSED"
      diag "codex-check: 盤點含查詢失敗/解析失真段（$(join_list "$bad_sections" ', ')）→ 拒絕更新 baseline（查不到/解析不了 ≠ 能力消失，不能寫進 baseline）"
      exit 2
    fi
    if [ "$bl_state" = "ok" ]; then
      for k in $cap_sections; do
        sv="cap_${k}_status"; st="${!sv}"; iv="bl_${k}"
        # hooks 沒有 EMPTY 狀態：config 沒有 hooks.state 時是 OK＋空清單
        if [ "$k" = "hooks" ] && [ "$st" = "OK" ] && [ -z "$cap_hooks_items" ]; then st="EMPTY"; fi
        if [ "$st" = "EMPTY" ] && [ -n "${!iv}" ]; then
          echo "  * 注意: ${k} 段現為空、原 baseline 非空 -- 若非刻意移除，請先人工確認再信任新 baseline"
        fi
      done
    fi
    # 延後寫入：等 smoke 通過才落檔。否則「先寫檔、smoke 才失敗 exit 2」會讓 automation 誤讀成
    # 「被拒、舊 baseline 還在」，實際上已被無聲替換且無備份可回（2026-07-16 對抗審查證實）。
    baseline_pending="1"
    echo "codex-check: 盤點通過 -- baseline 將於 smoke 通過（或快取命中）後寫入"
    return 0
  fi

  if [ "$bl_state" = "none" ]; then
    # 不自動建立（Codex 諮詢 2026-07-16 裁決）：自動建立會讓「刪檔重跑」成為第二條更新途徑；
    # baseline 的語義必須是「你接受過的能力面」，不是「上次看到的能力面」。
    diag "codex-check: NO_BASELINE -- 尚無能力面 baseline；檢視上方盤點後執行 codex-check.sh --update-baseline 建立"
    return 0
  fi
  if [ "$bl_state" = "corrupt" ]; then
    diag "codex-check: baseline 檔格式不符 → 視為無 baseline（不自動覆寫）；請檢視後用 --update-baseline 重建: $baseline_file"
    return 0
  fi

  local drift_lines="" unknown_lines="" hooks_note="" note
  # 沿用的 hooks 值比 captured 舊：比對結果要講清楚是哪一天接受的
  [ -z "$bl_hooks_unconfirmed" ] || hooks_note="（hooks 基準值沿用自 ${bl_hooks_unconfirmed}）"
  for k in $cap_sections; do
    sv="cap_${k}_status"; st="${!sv}"
    iv="bl_${k}"; old_csv="${!iv}"
    if [ "$st" = "FAILED" ]; then
      unknown_lines="${unknown_lines}  ${k}: 查詢失敗（查不到 ≠ 能力消失，不視為漂移）
"; continue
    fi
    if [ "$k" = "hooks" ] && [ "$st" = "UNPARSEABLE" ] && [ -n "$bl_hooks_unconfirmed" ]; then
      unknown_lines="${unknown_lines}  hooks: 無法判定有效 hook 集合（UNPARSEABLE）-- baseline 的 hooks 值沿用自 ${bl_hooks_unconfirmed}，尚未確認；不視為漂移
"; continue
    fi
    if [ "$st" = "UNPARSEABLE" ]; then
      unknown_lines="${unknown_lines}  ${k}: 有輸出但解析失敗（UNPARSEABLE）-- 疑升級改了輸出格式，請人工確認；不視為漂移
"; continue
    fi
    if [ "$st" = "EMPTY" ] && [ -n "$old_csv" ]; then
      n="$(printf '%s' "$old_csv" | awk -F, '{print NF}')"
      unknown_lines="${unknown_lines}  ${k}: 盤點為空但 baseline 有 ${n} 項 -- 可能升級改了輸出格式、也可能能力真的全移除，請人工確認
"; continue
    fi
    iv="cap_${k}_items"; new_items="${!iv}"
    old_lines=""
    [ -n "$old_csv" ] && old_lines="$(printf '%s' "$old_csv" | tr ',' '\n' | LC_ALL=C sort -u)"
    # diff 引擎失敗（comm rc!=0）不得靜默成「無漂移」——本函式跑在 set +e 傘下，四態只包住 probe/parser、
    # 包不住這裡，必須顯式驗 rc（Codex 反方檢核 2026-07-16）。失敗歸 UNKNOWN 段（會壓掉「無漂移」行）。
    added="$(LC_ALL=C comm -13 <(emit_lines "$old_lines") <(emit_lines "$new_items"))"; rc_a=$?
    removed="$(LC_ALL=C comm -23 <(emit_lines "$old_lines") <(emit_lines "$new_items"))"; rc_r=$?
    if [ "$rc_a" -ne 0 ] || [ "$rc_r" -ne 0 ]; then
      unknown_lines="${unknown_lines}  ${k}: 集合比對失敗（comm rc!=0，diff 引擎異常）-- 不視為漂移、也不得當成無漂移，請人工確認
"; continue
    fi
    if [ "$k" = "codex_version" ]; then
      if [ -n "$added" ] || [ -n "$removed" ]; then
        drift_lines="${drift_lines}  codex_version: ${old_csv} -> $(join_list "$new_items" ',')
"
      fi
    else
      note=""; [ "$k" != "hooks" ] || note="$hooks_note"
      [ -n "$added" ] && drift_lines="${drift_lines}  ${k} +: $(join_list "$added" ', ')${note}
"
      [ -n "$removed" ] && drift_lines="${drift_lines}  ${k} -: $(join_list "$removed" ', ')${note}
"
    fi
  done
  if [ -n "$unknown_lines" ]; then
    echo "*** 能力面 UNKNOWN 段（無法與 baseline 比對）***"
    printf '%s' "$unknown_lines"
  fi
  if [ -n "$drift_lines" ]; then
    echo "*** 能力面漂移 vs baseline (captured ${bl_captured}) ***"
    printf '%s' "$drift_lines"
    echo "檢視上述變更；確認符合預期後執行 codex-check.sh --update-baseline 接受為新 baseline。（提醒非閘門，不影響 exit code）"
  elif [ -z "$unknown_lines" ]; then
    echo "能力面 vs baseline (captured ${bl_captured})：無漂移${hooks_note}"
  fi
  echo
}

# 能力面盤點＋baseline 比對不花模型額度 → 放在 24h 快取檢查之前，每次呼叫都跑（貴的 smoke test 仍走快取）。
# ⚠️ 頂層是 set -euo pipefail；盤點大量用 codex 子指令 + grep(無匹配回 1)，先關 -e/pipefail 再還原。
echo "codex-check: 盤點能力面中（外掛清單要連線抓完整目錄，沒有快取時約 2 到 4 分鐘、最長等 ${plugin_timeout} 秒；其他段最長 ${list_timeout} 秒）"
set +e; set +o pipefail
collect_capability_snapshot
show_capability_surface
invoke_baseline_check
set -e; set -o pipefail

# 依賴旗標相容性：全數命中才算確立。未確立（缺旗標/help 失真/抓取失敗）→ 本次 smoke 成功也不寫 24h 快取，
# 不讓快取把「可能不相容」蓋成綠燈——下次呼叫仍全檢、再警示一次。
flags_compatible="0"
if [ "$cap_exec_flags_status" = "OK" ] && [ -z "$cap_flags_missing" ]; then flags_compatible="1"; fi

# 只採信同一份 Codex 設定的 smoke。路徑含空白或換行也要保留區別，舊快取沒有記錄來源，視為未命中。
cache_home="$(realpath -mz -- "${CODEX_HOME:-$HOME/.codex}" | sha256sum)" || cache_home=""
cache_home="${cache_home%% *}"
# H4：命中需「恰一行 + 全行格式（含 home、installed、latest、verdict 與時戳）+ 0<=age<86400s」；
# 快取版本鍵＋對稱守衛：另需「當前版本非空 且 與 cache 行 installed 完全相等」（空==空也不許命中——身分未知
# 不可拿快取背書）、且本次依賴旗標相容性已確立（不讓「本次盤點已示警」被舊綠快取蓋掉）；否則落回全檢。
read_smoke_cache() {
  [ -n "$cache_home" ] && [ -f "$cache" ] && [ ! -L "$cache" ] || return 1
  awk -v fmt="$cache_format" -v home="home=$cache_home" '
     NR==1 && $1==fmt && $2==home && /^format=[0-9]+ home=[a-f0-9]+ installed=[^ ]* latest=.+ verdict=.+ smoke=OK at [0-9]+-[0-9]+-[0-9]+T[0-9:]+[+-][0-9]+$/ {line=$0}
     END {if (line=="" || NR!=1) exit 1; print line}' "$cache" 2>/dev/null
}
if [ "$force" != "1" ] && cache_line="$(read_smoke_cache)"; then
  cached_ver="${cache_line#* installed=}"
  cached_ver="${cached_ver%% *}"
  if [ -z "$inst_ver" ]; then
    echo "codex-check: 當前版本解析不到 → 不採信快取、當 miss 全檢"
  elif [ "$cached_ver" != "$inst_ver" ]; then
    echo "codex-check: 快取版本 ${cached_ver} 與當前 ${inst_ver} 不符 → 當 miss 全檢（升級/降級後首跑）"
  elif [ "$flags_compatible" != "1" ]; then
    echo "codex-check: 依賴旗標相容性未確立 → 不採信快取、當 miss 全檢"
  else
    cache_mtime="$(stat -c %Y -- "$cache" 2>/dev/null)" || cache_mtime=0  # 檔案已消失等情形，視為過期
    age_s=$(( $(date +%s) - cache_mtime ))
    if [ "$age_s" -ge 0 ] && [ "$age_s" -lt 86400 ]; then
      if [ "$baseline_pending" = "1" ]; then
        # 快取命中＝近期 smoke OK，等同放行條件 → 落檔
        apply_baseline
      fi
      echo "codex-check: $(( age_s / 3600 ))h 前查過，跳過（-f 強制重查）。上次結果："
      printf '%s\n' "$cache_line"
      exit 0
    fi
  fi
fi

echo "=== installed ==="
printf '%s\n' "$disp_line"
echo "=== latest on npm ==="
# C3: npm view 離線/失敗留空（不可拿去跟 installed 比，否則離線就誤報 OUTDATED；smoke 才是權威判定）
# H3: env 收緊 + perl alarm watchdog（單一行程契約：SIGALRM 殺 npm 主行程=單一 node 行程）。
#     rc != 0（含 timeout 142）一律丟棄 stdout——部分輸出不得進 H5（否則 timeout 誤報 BEHIND/AHEAD）。
latest_raw=""
if latest_candidate="$(npm_config_fetch_retries=0 npm_config_fetch_timeout=15000 \
      perl -e 'alarm 20; exec @ARGV' -- npm view '@openai/codex' version 2>/dev/null)"; then
  latest_raw="$latest_candidate"
fi
# H5: 恰一行（單次 awk，避 head 的 SIGPIPE）＋ 版本 token 文法全匹配；否則一律當查不到（→ UNKNOWN）
latest_line="$(printf '%s' "$latest_raw" | awk 'NR==1{l=$0} END{if(NR==1) print l}')"
latest=""
if [ -n "$latest_line" ] && printf '%s' "$latest_line" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z]+(\.[0-9A-Za-z-]+)*)?$'; then
  latest="$latest_line"
fi
latest_disp="${latest:-(unknown - offline)}"
echo "$latest_disp"
# C3: 版本狀態機 CURRENT/BEHIND/AHEAD/UNKNOWN。可攜比較用 POSIX awk 拆 major.minor.patch，避開 BSD 不支援的 sort -V。
if [ -z "$inst_ver" ]; then
  verdict="UNKNOWN (installed 版本解析不到) -- 無法判定新舊，改看下方 smoke test 認定可用性"
elif [ -z "$latest" ]; then
  verdict="UNKNOWN (latest 查不到，可能離線) -- 無法判定新舊，改看下方 smoke test 認定可用性"
elif [ "$inst_ver" = "$latest" ]; then
  verdict="UP-TO-DATE"
else
  cmp="$(awk -v a="$inst_ver" -v b="$latest" 'BEGIN{
    na=split(a,x,"[.]"); nb=split(b,y,"[.]");
    for(i=1;i<=3;i++){ xi=(i<=na?x[i]+0:0); yi=(i<=nb?y[i]+0:0);
      if(xi<yi){print -1; exit} if(xi>yi){print 1; exit} }
    print 0 }' || true)"
  case "$cmp" in
    -1) verdict="BEHIND ($inst_ver -> $latest) -- 中性情報非更新指令：更新屬選擇性系統變更、可能造成參數/外掛/行為漂移；要更新先問使用者（npm install -g @openai/codex@latest），更新後跑 -f 重驗並檢視漂移" ;;
    1)  verdict="AHEAD ($inst_ver > $latest) -- 本機比 registry 新（prerelease/私建），非落後" ;;
    0)  verdict="CURRENT ($inst_ver vs $latest) -- base 版本相同（多半 prerelease 尾綴差異）" ;;
    *)  verdict="UNKNOWN (版本比較失敗) -- 無法判定新舊，改看下方 smoke test 認定可用性" ;;
  esac
fi
echo "$verdict"

echo "=== read-only smoke test ==="
# H2: 能力探測（非版本閘門）——help 已於檔頭單次抓取，use_lastmsg 已就緒：
#     有 --output-last-message 才用精確 sentinel 路徑；沒有 → legacy marker 路徑（已知 substring 弱點，見規劃書）。
# 在私有目錄設專案根，避免讀到共用暫存區或它的上層留下的專案指示。
smoke=0
smoke_parent="${TMPDIR:-/tmp}"
[[ "$smoke_parent" == /* ]] || smoke_parent="$PWD/$smoke_parent"
if smoke_dir="$(mktemp -d -- "$smoke_parent/codex-check.XXXXXXXX")" && \
   : > "$smoke_dir/.codex-project-root"; then
  smoke_args=(--sandbox read-only --skip-git-repo-check -C "$smoke_dir" -c 'project_root_markers=[".codex-project-root"]')
  if [ "$use_lastmsg" = "1" ]; then
    lastmsg_file="$smoke_dir/last.txt"
    smoke_args+=(--output-last-message "$lastmsg_file")
  fi
  smoke_out="$(codex exec "${smoke_args[@]}" "Reply with exactly: CODEX_OK" </dev/null 2>&1)" || smoke=$?
else
  smoke=1
  smoke_out="codex-check: 無法建立私有暫存目錄或專案根標記，未執行 smoke test"
fi
printf '%s\n' "$smoke_out"
sentinel_ok=0
if [ "$use_lastmsg" = "1" ]; then
  # 精確比對：剝 CR、逐行 trim（兩次 sub，避 anchored-gsub-alternation 歷史相容疑慮）、略空白行後「恰一非空行 == CODEX_OK」
  if [ "$smoke" -eq 0 ] && [ -f "$lastmsg_file" ] && \
     awk '{ sub(/\r$/, ""); sub(/^[[:blank:]]+/, ""); sub(/[[:blank:]]+$/, "") }
          /^$/ { next }
          { n++; if ($0 != "CODEX_OK") bad=1 }
          END { exit (n == 1 && !bad) ? 0 : 1 }' "$lastmsg_file"; then
    sentinel_ok=1
  fi
else
  # legacy：剝 ANSI 後取「最後一個 codex marker 之後」段、substring 搜尋。
  # 每遇 marker 重置緩衝＝鏡像 PS -split parts[-1] 語義——取第一段會把「回覆後又印 marker+雜訊」
  # 的 transcript 誤判為通過（2026-07-16 對抗審查抓到的跨平台分歧）。
  esc="$(printf '\033')"
  clean="$(printf '%s' "$smoke_out" | sed "s/${esc}\[[0-9;]*m//g")"
  reply="$(printf '%s\n' "$clean" | awk '/^[[:space:]]*codex[[:space:]]*$/{buf=""; f=1; next} f{buf=buf $0 "\n"} END{printf "%s", buf}')"
  # case substring（零管線）：printf | grep -q 在 >64KB reply 時 SIGPIPE + pipefail 誤判失敗（同 help 探測地雷）
  if [ "$smoke" -eq 0 ]; then
    case "$reply" in *CODEX_OK*) sentinel_ok=1 ;; esac
  fi
fi

write_smoke_cache() {
  local captured
  [ -n "$cache_home" ] || return 1
  cache_tmp="$(mktemp -- "${cache}.tmp.XXXXXX")" || return 1
  captured="$(date +%Y-%m-%dT%H:%M:%S%z)" || return 1
  printf '%s home=%s installed=%s latest=%s verdict=%s smoke=OK at %s\n' \
    "$cache_format" "$cache_home" "$inst_ver" "$latest_disp" "$verdict" "$captured" > "$cache_tmp" || return 1
  mv -fT -- "$cache_tmp" "$cache" || return 1
  cache_tmp=""
}

expire_smoke_cache() {
  # 目錄不可寫但快取仍可寫時，只調整 mtime 使其過期。用同一個描述符驗證並更新，
  # 不新建、不跟隨連結，也不碰其他使用者、其他設定或有額外硬連結的檔案。
  local line
  line="$(read_smoke_cache)" || return 1
  perl -MFcntl=:DEFAULT -e '
    my ($path, $line) = @ARGV;
    sysopen(my $fh, $path, O_RDWR | O_NOFOLLOW | O_NONBLOCK) or exit 1;
    my @s = stat($fh);
    exit 1 unless @s && -f _ && $s[3] == 1 && $s[4] == $> && $s[7] == length($line) + 1;
    exit 1 unless <$fh> eq "$line\n";
    utime($s[8], 0, $fh) == 1 or exit 1;
    my @now = lstat($path);
    exit 1 unless @now && $now[0] == $s[0] && $now[1] == $s[1] && $now[9] == 0;
  ' -- "$cache" "$line" 2>/dev/null
}

if [ "$sentinel_ok" = "1" ] && [ "$flags_compatible" != "1" ]; then
  # smoke 過但依賴旗標相容性未確立 → 不寫快取（exit 仍以 smoke 為準；快取只是 optimization，不能背書相容性）
  echo "codex-check: smoke OK 但依賴旗標相容性未確立 → 不寫 24h 快取（下次呼叫仍全檢）"
elif [ "$sentinel_ok" = "1" ]; then
  if ! write_smoke_cache; then
    if [ "$baseline_pending" = "1" ]; then
      echo "UPDATE_BASELINE=NOT_APPLIED（快取寫入失敗，baseline 未動）"
    fi
    diag "codex-check: 無法寫入 smoke 快取，請檢查路徑與寫入權限：$cache"
    exit 1
  fi
else
  # CODEX-CHECK-SH-STDERR：先完成失敗狀態（刪快取、定退出碼；NOT_APPLIED 哨兵在下面），診斷排到最後、best-effort。
  # 舊版把 `echo … >&2` 排在刪快取之前：stderr 壞掉時快取沒刪（下次非 -f 命中舊綠快取）、rc 塌成 1、哨兵消失。
  if rm -f -- "$cache" 2>/dev/null; then
    cache_note="未保留舊快取"
  elif expire_smoke_cache; then
    cache_note="無法刪除快取，已將它設為過期"
  else
    cache_note="警告：無法使快取失效，殘留快取仍可能被採信。請用 -f 強制重查並檢查權限：$cache"
  fi
  if [ "$smoke" -eq 0 ]; then
    smoke_diag="codex-check: smoke exit 0 但無精確 CODEX_OK sentinel（codex 可能壞了）-- $cache_note"
  else
    smoke_diag="codex-check: smoke test failed (exit $smoke) -- $cache_note"
  fi
  [ "$smoke" -ne 0 ] || smoke=1
fi
if [ "$baseline_pending" = "1" ]; then
  if [ "$sentinel_ok" = "1" ]; then
    apply_baseline
  else
    echo "UPDATE_BASELINE=NOT_APPLIED（smoke 失敗，baseline 未動）"
  fi
fi
[ -z "$smoke_diag" ] || diag "$smoke_diag"
exit "$smoke"
