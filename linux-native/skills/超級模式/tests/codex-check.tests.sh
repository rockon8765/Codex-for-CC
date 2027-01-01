#!/usr/bin/env bash
# codex-check.sh 合成測試臺。用法: bash codex-check.tests.sh [測試名…]；無參數跑全部。
# 原理: HOME 指到暫存目錄（隔離快取）、PATH 前置 stubs、跑真腳本斷言行為。
# stub env: CODEX_STUB_VERSION/NONE, CODEX_STUB_VERSION_PREFIX, CODEX_STUB_MODE=ok|ansi|echo-only, CODEX_STUB_LASTMSG, CODEX_STUB_SUPPORTS_LASTMSG, CODEX_STUB_TRACE, CODEX_STUB_HELP_PAD, NPM_STUB_MODE=ok|fail|sleep|print-then-hang|print-then-fail|multiline|blank2|junk, NPM_STUB_VERSION
#           能力面 baseline（B 系列）: CODEX_STUB_PLUGINS, CODEX_STUB_MCP, CODEX_STUB_FEATURES, CODEX_STUB_CAP_FAIL=plugin|mcp|features,
#           CODEX_STUB_HELP_DROP_FLAG, CODEX_STUB_PLUGINS_GARBAGE, CODEX_STUB_HELP_NEARFLAG, CODEX_STUB_LIST_STDERR, CODEX_STUB_HELP_STDERR, CODEX_STUB_LIST_BOILERPLATE,
#           CODEX_STUB_LIST_HANG（plugin list 卡住幾秒，配 CODEX_CHECK_LIST_TIMEOUT_SEC 縮短時限）, CODEX_STUB_REMOTE_FAIL（遠端外掛清單抓不到）,
#           CODEX_STUB_EXEC_STDERR（smoke stderr 佈線順序斷言用）、CODEX_STUB_EXEC_EXIT（smoke 以指定碼非零退出，S 系列用）
set -u
unset CDPATH
here="$(cd -- "$(dirname -- "$0")" && pwd)" || exit 2
script="$here/../scripts/codex-check.sh"
stubs="$here/codex-check-stubs"
fails=0; total=0

# stub 路徑含冒號、檔案遺失或沒有執行權限時，不能從 PATH 找到真的 codex／npm。
for stub in codex npm; do
  if [[ "$stubs" == *:* || ! -f "$stubs/$stub" || ! -x "$stubs/$stub" ||
        "$(PATH="$stubs:$PATH" command -v "$stub")" != "$stubs/$stub" ]]; then
    echo "測試替身無法執行: $stubs/$stub" >&2
    exit 2
  fi
done
root="$(mktemp -d)" || exit 2
trap 'rm -rf -- "$root"' EXIT
setup() {
  fake_home="$(mktemp -d "$root/home.XXXXXX")" || exit 2
  mkdir -p "$fake_home/.claude" || exit 2
  bl="$fake_home/.claude/.codex-check-baseline"
}
invoke_check() {  # invoke_check <force|noforce|update> [ENV=V…] — 唯一進入點；stub 預設在此統一注入（後傳 env 可覆寫）
  mode="$1"; shift
  arg=""
  case "$mode" in
    force)  arg="-f" ;;
    update) arg="-f --update-baseline" ;;   # 鏡像 Windows 測試臺的 -Force -UpdateBaseline
    update-cached) arg="--update-baseline" ;;   # 不帶 -f：24h 快取命中時走另一條落檔路徑
  esac
  out="$(env -u CODEX_HOME HOME="$fake_home" PATH="$stubs:$PATH" CODEX_STUB_LASTMSG=CODEX_OK "$@" bash "$script" $arg 2>&1)"; rc=$?
}
run_check() { invoke_check force "$@"; }
assert() {  # assert <測試名> <描述> <0|非0>
  total=$((total+1))
  if [ "$3" -eq 0 ]; then echo "PASS: $1 — $2"; else echo "FAIL: $1 — $2"; fails=$((fails+1)); fi
}

t_happy_path() {
  setup; run_check
  assert happy_path "exit 0" "$rc"
  printf '%s' "$out" | grep -q 'UP-TO-DATE'; assert happy_path "verdict UP-TO-DATE" $?
  grep -q 'smoke=OK' "$fake_home/.claude/.codex-check-last"; assert happy_path "快取寫入" $?
}
t_offline_unknown() {   # C3 回歸：離線 → UNKNOWN、絕無 OUTDATED
  setup; run_check NPM_STUB_MODE=fail
  printf '%s' "$out" | grep -q '^UNKNOWN'; assert offline_unknown "verdict UNKNOWN" $?
  if printf '%s' "$out" | grep -q 'OUTDATED'; then assert offline_unknown "無 OUTDATED" 1; else assert offline_unknown "無 OUTDATED" 0; fi
}
t_fake_pass_rejected() {  # C2 回歸：只有 prompt echo、無回覆、exit 0 → 判失敗（SUPPORTS=0 走 legacy 路徑）
  setup; echo stale > "$fake_home/.claude/.codex-check-last"
  run_check CODEX_STUB_MODE=echo-only CODEX_STUB_SUPPORTS_LASTMSG=0 CODEX_STUB_LASTMSG=
  if [ "$rc" -eq 1 ]; then assert fake_pass_rejected "exit 1" 0; else assert fake_pass_rejected "exit 1（實際 ${rc}）" 1; fi
  if [ ! -f "$fake_home/.claude/.codex-check-last" ]; then assert fake_pass_rejected "快取已刪" 0; else assert fake_pass_rejected "快取已刪" 1; fi
  # 雙 marker 變體：CODEX_OK 只在第一個 codex marker 後、最後一段是雜訊 → 必須判失敗
  # （鏡像 PS -split parts[-1] 語義；取第一段的舊行為會誤判通過，2026-07-16 對抗審查抓到）
  run_check CODEX_STUB_MODE=two-markers CODEX_STUB_SUPPORTS_LASTMSG=0 CODEX_STUB_LASTMSG=
  if [ "$rc" -eq 1 ]; then assert fake_pass_rejected "雙 marker 末段無 sentinel 判失敗" 0; else assert fake_pass_rejected "雙 marker 末段無 sentinel 判失敗（實際 ${rc}）" 1; fi
}
t_ansi_stripped() {       # C2 回歸：marker/回覆包 ANSI 仍認得（legacy 路徑）
  setup; run_check CODEX_STUB_MODE=ansi CODEX_STUB_SUPPORTS_LASTMSG=0 CODEX_STUB_LASTMSG=
  assert ansi_stripped "exit 0" "$rc"
}
t_h1_leading_warning() {  # 版本行前有 warning → 仍抽到版本 → UP-TO-DATE
  setup; run_check CODEX_STUB_VERSION_PREFIX="warning: something enabled"
  printf '%s' "$out" | grep -q 'UP-TO-DATE'; assert h1_leading_warning "warning 前置仍 UP-TO-DATE" $?
}
t_h1_warning_has_version() {  # warning 內含別的版本號 → 錨定行優先、不誤抓
  setup; run_check CODEX_STUB_VERSION_PREFIX="warning: node 22.1.0 is deprecated"
  printf '%s' "$out" | grep -q 'UP-TO-DATE'; assert h1_warning_has_version "錨定 codex-cli 行、不吃 22.1.0" $?
}
t_h1_no_version() {       # 完全抽不到版本 → UNKNOWN(installed) 且 smoke 照跑、exit 0
  setup; run_check CODEX_STUB_VERSION=NONE CODEX_STUB_VERSION_PREFIX="some banner text"
  printf '%s' "$out" | grep -q 'UNKNOWN (installed'; assert h1_no_version "verdict UNKNOWN(installed)" $?
  assert h1_no_version "smoke 照跑 exit 0" "$rc"
}
t_h5_multiline() {   # 多行 → UNKNOWN、不可死在 smoke 前
  setup; run_check NPM_STUB_MODE=multiline
  printf '%s' "$out" | grep -q 'UNKNOWN (latest'; assert h5_multiline "UNKNOWN" $?
  assert h5_multiline "smoke 照跑 exit 0" "$rc"
}
t_h5_blank_second_line() {  # 第二行空白、第三行垃圾 → 仍 UNKNOWN（不可只驗第二行）
  setup; run_check NPM_STUB_MODE=blank2
  printf '%s' "$out" | grep -q 'UNKNOWN (latest'; assert h5_blank2 "UNKNOWN" $?
}
t_h5_junk() {        # 尾部垃圾 0.145.0garbage → UNKNOWN
  setup; run_check NPM_STUB_MODE=junk
  printf '%s' "$out" | grep -q 'UNKNOWN (latest'; assert h5_junk "UNKNOWN" $?
}
t_h5_prerelease_current() {  # 合法 prerelease 尾綴照走狀態機（CURRENT 回歸）
  setup; run_check CODEX_STUB_VERSION=0.144.0-alpha.4 NPM_STUB_VERSION=0.144.0
  printf '%s' "$out" | grep -q '^CURRENT'; assert h5_prerelease_current "CURRENT" $?
}
t_h3_npm_hang() {   # npm 卡（單一行程 exec sleep 60）→ 20s watchdog 放行 → UNKNOWN、全程 < 40s
  setup; start=$(date +%s)
  run_check NPM_STUB_MODE=sleep
  dur=$(( $(date +%s) - start ))
  printf '%s' "$out" | grep -q 'UNKNOWN (latest'; assert h3_npm_hang "UNKNOWN" $?
  if [ "$dur" -lt 40 ]; then assert h3_npm_hang "40s 內完成（實際 ${dur}s）" 0; else assert h3_npm_hang "40s 內完成（實際 ${dur}s）" 1; fi
}
t_h3_partial_stdout_discarded() {  # 先印完整版本再 hang → rc!=0 → stdout 必須丟棄 → UNKNOWN（不可 BEHIND/AHEAD）
  setup; run_check NPM_STUB_MODE=print-then-hang
  printf '%s' "$out" | grep -q 'UNKNOWN (latest'; assert h3_partial "timeout 部分輸出不進狀態機" $?
  assert h3_partial "smoke 照跑 exit 0" "$rc"
}
t_h3_print_then_fail() {  # npm 印完版本後 exit 1 → stdout 必須丟棄 → UNKNOWN
  setup; run_check NPM_STUB_MODE=print-then-fail
  printf '%s' "$out" | grep -q 'UNKNOWN (latest'; assert h3_print_then_fail "rc!=0 丟棄輸出" $?
  assert h3_print_then_fail "smoke 照跑 exit 0" "$rc"
}
t_h4_empty_cache_miss() {   # <24h 空快取檔 → miss（照跑全檢且成功）
  setup; : > "$fake_home/.claude/.codex-check-last"
  invoke_check noforce
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert h4_empty_cache "空檔當 miss、跑了全檢" $?
  assert h4_empty_cache "全檢成功 exit 0" "$rc"
}
t_h4_oldformat_cache_miss() {  # 舊格式無 CODEX_HOME 資訊，不能沿用
  setup; echo "format=2 installed=0.144.1 latest=0.144.1 verdict=UP-TO-DATE smoke=OK at 2026-07-13T00:00:00+0800" > "$fake_home/.claude/.codex-check-last"
  invoke_check noforce
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert h4_oldformat_cache "舊格式當 miss" $?
  assert h4_oldformat_cache "全檢成功 exit 0" "$rc"
}
t_h4_truncated_line_miss() {   # 截斷行（只剩前綴）→ miss（全行格式驗證）
  setup; printf 'format=3 home=' > "$fake_home/.claude/.codex-check-last"
  invoke_check noforce
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert h4_truncated "截斷行當 miss" $?
}
t_h4_future_mtime_miss() {     # 合法格式但 mtime 在未來 → miss
  setup; invoke_check force     # 先產生合法快取
  touch -d '+1 hour' "$fake_home/.claude/.codex-check-last" || exit 2
  invoke_check noforce
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert h4_future_mtime "future-mtime 當 miss" $?
}
t_h4_newformat_cache_hit() {   # 新格式且 <24h → hit、跳過、exit 0；盤點/baseline 警示必須在 hit 前照印
  setup; invoke_check force
  invoke_check noforce
  printf '%s' "$out" | grep -q '跳過'; assert h4_newformat_cache "快取命中跳過" $?
  assert h4_newformat_cache "exit 0" "$rc"
  # 釘死「每次呼叫都盤點」的核心保證：mutation 測試證明少了這兩條斷言，把盤點搬到 exit 0 之後仍全綠
  printf '%s' "$out" | grep -q '=== Codex worker 能力面'; assert h4_newformat_cache "hit run 仍印能力面" $?
  printf '%s' "$out" | grep -q 'NO_BASELINE'; assert h4_newformat_cache "hit run 仍印 baseline 狀態" $?
  # 相同內容，僅以 GNU touch 改變 mtime，確認過期依據是磁碟時間。
  touch -d '24 hours ago' "$fake_home/.claude/.codex-check-last" || exit 2
  invoke_check noforce
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert h4_newformat_cache "滿 24 小時重新全檢" $?
  assert h4_newformat_cache "過期全檢 exit 0" "$rc"
}

t_h2_exact_ok() {    # 支援 -o：lastmsg 檔 == CODEX_OK → OK（transcript 無 marker 也行）
  setup; run_check CODEX_STUB_MODE=echo-only
  assert h2_exact_ok "exit 0（憑 lastmsg 檔）" "$rc"
}
t_h2_not_ok_rejected() {  # lastmsg 為 NOT_CODEX_OK → substring 假通過要擋
  setup; run_check CODEX_STUB_LASTMSG=NOT_CODEX_OK
  if [ "$rc" -eq 1 ]; then assert h2_not_ok "exit 1" 0; else assert h2_not_ok "exit 1（實際 ${rc}）" 1; fi
}
t_h2_refusal_rejected() { # lastmsg 是含 CODEX_OK 的句子 → 非精確 → 擋
  setup; run_check "CODEX_STUB_LASTMSG=I cannot reply CODEX_OK"
  if [ "$rc" -eq 1 ]; then assert h2_refusal "exit 1" 0; else assert h2_refusal "exit 1（實際 ${rc}）" 1; fi
}
t_h2_no_flag_when_unsupported() {  # help 無旗標 → 絕不傳 -o（argv trace 佐證）、走 marker 路徑成功
  setup; tracef="$fake_home/argv.trace"
  run_check CODEX_STUB_SUPPORTS_LASTMSG=0 CODEX_STUB_LASTMSG= CODEX_STUB_TRACE="$tracef"
  assert h2_no_flag "exit 0（marker 路徑）" "$rc"
  if grep -q 'output-last-message' "$tracef"; then assert h2_no_flag "未傳 -o（trace 無旗標）" 1; else assert h2_no_flag "未傳 -o（trace 無旗標）" 0; fi
}

t_h4_missing_latest_field() {   # 只刪除 latest，保留正確的 home
  setup; run_check
  sed -i 's/ latest=[^ ]*//' "$fake_home/.claude/.codex-check-last" || exit 2
  invoke_check noforce
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert h4_missing_latest "缺 latest 欄位當 miss" $?
}
t_h4_missing_verdict_field() {
  setup; run_check
  sed -i 's/ verdict=[^ ]*//' "$fake_home/.claude/.codex-check-last" || exit 2
  invoke_check noforce
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert h4_missing_verdict "缺 verdict 欄位當 miss" $?
}
t_h2_large_help_keeps_lastmsg() {  # help 旗標後接 >64KB 尾巴 → 探測不得因 SIGPIPE 誤降 legacy
  setup; run_check CODEX_STUB_MODE=echo-only CODEX_STUB_HELP_PAD=200000
  assert h2_large_help "exit 0（lastmsg 路徑不因大 help 降級）" "$rc"
}
t_h1_huge_banner_no_crash() {      # 短首行＋巨量後續輸出 → head -1 早關管線不得殺腳本
  setup; big="warning: something
$(awk 'BEGIN{ s="wwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwwww"; while (length(out) < 100000) out = out s "\n"; printf "%s", out }')"
  run_check CODEX_STUB_VERSION_PREFIX="$big"
  printf '%s' "$out" | grep -q 'UP-TO-DATE'; assert h1_huge_banner "巨型 banner 仍 UP-TO-DATE" $?
  assert h1_huge_banner "exit 0" "$rc"
}

t_smoke_read_only() {  # smoke 一律唯讀沙箱：帶／不帶 --output-last-message 是兩條指令，各驗一次
  for sup in 1 0; do
    setup; tracef="$fake_home/trace"
    run_check CODEX_STUB_SUPPORTS_LASTMSG="$sup" CODEX_STUB_TRACE="$tracef"
    n="$(grep '^exec ' "$tracef" | grep -vc -- '--help')"
    ro="$(grep '^exec ' "$tracef" | grep -v -- '--help' | grep -c '^exec --sandbox read-only ')"
    if [ "$n" = "1" ] && [ "$ro" = "1" ]; then assert smoke_read_only "[lastmsg=$sup] 恰一次 smoke、帶 --sandbox read-only" 0
    else assert smoke_read_only "[lastmsg=$sup] 恰一次 smoke、帶 --sandbox read-only（smoke ${n} 次、唯讀 ${ro} 次）" 1; fi
  done
}
t_smoke_stderr_noise_no_crash() {  # smoke stderr 佈線：token 必須「跟在 transcript 後」出現（內層 2>&1 合流證據）。
  # Windows 版同名案測 EAP=Stop 不炸；POSIX 無該失敗模式，改測 mutation-effective 的順序斷言——
  # 拿掉 smoke 的內層 2>&1 時 stderr 會先漏到外層、順序反轉（Codex 反方檢核 2026-07-16 設計）。
  setup; run_check CODEX_STUB_EXEC_STDERR=1
  assert smoke_stderr_noise "stderr 噪音不炸 smoke（exit 0）" "$rc"
  printf '%s' "$out" | grep -q 'UP-TO-DATE'; assert smoke_stderr_noise "verdict 照常產出" $?
  printf '%s\n' "$out" | awk '/CODEX_OK/{t=NR} /SMOKE_STDERR_TOKEN/{s=NR} END{exit (t && s && s>t)?0:1}'
  assert smoke_stderr_noise "token 在 transcript 後（內層 2>&1 合流）" $?
}

# --- B 系列：能力面 baseline diff（2026-07-16，Codex 諮詢兩輪定形：不自動建立/四態/被拒 exit 2；
#     鏡像 Windows 47 案臺的 19 個 t_b_* 案，見 docs/handoff-capability-baseline-port.md）---
t_b_no_autocreate_then_update() {  # 無 baseline → NO_BASELINE 警示、絕不自動建立；--update-baseline 是唯一建立途徑
  setup; run_check CODEX_STUB_PLUGINS=alpha
  assert b_create "exit 0" "$rc"
  printf '%s' "$out" | grep -q 'NO_BASELINE'; assert b_create "警示 NO_BASELINE" $?
  if [ ! -f "$bl" ]; then assert b_create "未自動建立 baseline" 0; else assert b_create "未自動建立 baseline" 1; fi
  invoke_check update CODEX_STUB_PLUGINS=alpha
  printf '%s' "$out" | grep -q 'baseline 已更新'; assert b_create "--update-baseline 建立成功" $?
  grep -q '^plugins=alpha$' "$bl" 2>/dev/null && grep -q '^codex_version=0\.144\.1$' "$bl" && grep -q '^format=1$' "$bl"
  assert b_create "baseline 檔含 format/plugins/version" $?
}
t_b_no_drift() {           # 同能力面 → 報無漂移；baseline 改寫成 BOM+CRLF（Windows 同步來的檔）仍要能讀
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha CODEX_STUB_FEATURES=hooks:true
  run_check CODEX_STUB_PLUGINS=alpha CODEX_STUB_FEATURES=hooks:true
  printf '%s' "$out" | grep -q '無漂移'; assert b_no_drift "報無漂移" $?
  if printf '%s' "$out" | grep -q '能力面漂移'; then assert b_no_drift "不報漂移" 1; else assert b_no_drift "不報漂移" 0; fi
  assert b_no_drift "exit 0" "$rc"
  # handoff 硬規格：POSIX parser 必須容忍 BOM＋CRLF（Windows 寫檔 UTF-8 BOM+CRLF、使用者可能跨平台同步 home）
  { printf '\xef\xbb\xbf'; awk '{printf "%s\r\n", $0}' "$bl"; } > "$bl.crlf" && mv "$bl.crlf" "$bl"
  run_check CODEX_STUB_PLUGINS=alpha CODEX_STUB_FEATURES=hooks:true
  printf '%s' "$out" | grep -q '無漂移'; assert b_no_drift "BOM+CRLF baseline 仍無漂移" $?
}
t_b_drift_warns_no_rewrite() {  # 漂移 → 醒目警示＋exit 0（姿態 A）＋絕不自動改寫 baseline
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha
  run_check CODEX_STUB_PLUGINS=alpha,beta
  printf '%s' "$out" | grep -q '能力面漂移'; assert b_drift "報漂移" $?
  printf '%s' "$out" | grep -qF 'plugins +: beta'; assert b_drift "列出新增 plugin" $?
  assert b_drift "漂移仍 exit 0（提醒非閘門）" "$rc"
  grep -q '^plugins=alpha$' "$bl"; assert b_drift "baseline 未被自動改寫" $?
  run_check CODEX_STUB_PLUGINS=alpha,beta   # 第三跑仍報漂移（證明沒有靜默接受）
  printf '%s' "$out" | grep -q '能力面漂移'; assert b_drift "第三跑仍報漂移" $?
}
t_b_update_baseline() {    # --update-baseline 更新後不再報漂移
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha
  invoke_check update CODEX_STUB_PLUGINS=alpha,beta
  printf '%s' "$out" | grep -q 'baseline 已更新'; assert b_update "印出已更新" $?
  grep -q '^plugins=alpha,beta$' "$bl"; assert b_update "baseline 已含 beta" $?
  run_check CODEX_STUB_PLUGINS=alpha,beta
  printf '%s' "$out" | grep -q '無漂移'; assert b_update "更新後無漂移" $?
}
t_b_baseline_write_failure() {
  local attempt
  setup
  mkdir "$bl" || exit 2
  # 同名目錄不應吞掉暫存檔。第二次走快取命中分支。
  for attempt in update update-cached; do
    invoke_check "$attempt"
    [[ "$rc" == 1 ]]; assert b_write "[$attempt] 目標為目錄時 exit 1" $?
    has_line 'UPDATE_BASELINE=NOT_APPLIED'; assert b_write "[$attempt] 哨兵 NOT_APPLIED" $?
    ! has_line 'UPDATE_BASELINE=OK'; assert b_write "[$attempt] 不誤報成功" $?
    [[ -d "$bl" && -z "$(find "$fake_home/.claude" -name '.codex-check-baseline.tmp.*' -print -quit)" ]]
    assert b_write "[$attempt] 保留目錄且沒有遺留暫存檔" $?
  done
  ! has_line '=== read-only smoke test ==='; assert b_write "第二次確實命中快取" $?

  # 快取命中後才建立 baseline 暫存檔，目錄不可寫時要保留原檔並明確回報失敗。
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha
  cp "$bl" "$bl.keep" || exit 2
  chmod 500 "$fake_home/.claude" || exit 2
  invoke_check update-cached CODEX_STUB_PLUGINS=beta
  chmod 700 "$fake_home/.claude" || exit 2
  [[ "$rc" == 1 ]]; assert b_write "無法建立暫存檔時 exit 1" $?
  has_line 'UPDATE_BASELINE=NOT_APPLIED'; assert b_write "建檔失敗哨兵 NOT_APPLIED" $?
  cmp -s "$bl" "$bl.keep"; assert b_write "建檔失敗保留先前的 baseline" $?

  # 強制重新檢查時先寫 smoke 快取，快取建檔或替換失敗也要回報 baseline 未套用。
  chmod 500 "$fake_home/.claude" || exit 2
  invoke_check update CODEX_STUB_PLUGINS=beta
  chmod 700 "$fake_home/.claude" || exit 2
  [[ "$rc" == 1 ]] && has_line 'UPDATE_BASELINE=NOT_APPLIED'; assert b_write "強制重查無法建快取時 exit 1 並印 NOT_APPLIED" $?
  cmp -s "$bl" "$bl.keep"; assert b_write "快取建檔失敗保留先前的 baseline" $?
  setup; mkdir "$fake_home/.claude/.codex-check-last" || exit 2
  invoke_check update
  [[ "$rc" == 1 && ! -e "$bl" ]] && has_line 'UPDATE_BASELINE=NOT_APPLIED'; assert b_write "同名目錄不接受快取或 baseline" $?
  [[ -z "$(find "$fake_home/.claude" -name '.codex-check-last.tmp.*' -print -quit)" ]]
  assert b_write "快取替換失敗不留下暫存檔" $?
}
t_smoke_private_dir() {
  local sup parent record dir
  for sup in 0 1; do
    setup; parent="$fake_home/shared tmp"; record="$fake_home/observed"
    mkdir "$parent" || exit 2
    echo '測試用的外部指示' > "$parent/AGENTS.md"
    run_check TMPDIR="$parent" CODEX_STUB_SUPPORTS_LASTMSG="$sup" CODEX_STUB_SMOKE_DIR="$record"
    dir="$(cat "$record" 2>/dev/null)"
    [[ "$rc" == 0 && "$dir" == "$parent"/codex-check.* && ! -e "$dir" ]]
    assert smoke_private "[lastmsg=$sup] 獨立工作目錄、專案根與清理" $?
  done
  : > "$record"
  run_check TMPDIR="$parent" CODEX_STUB_EXEC_EXIT=7 CODEX_STUB_SMOKE_DIR="$record"
  dir="$(cat "$record" 2>/dev/null)"
  [[ "$rc" == 7 && -n "$dir" && ! -e "$dir" ]]; assert smoke_private "失敗仍清理私有目錄" $?
  run_check TMPDIR="$parent/missing" CODEX_STUB_TRACE="$fake_home/trace"
  [[ "$rc" == 1 ]] && ! grep -q '^exec --sandbox ' "$fake_home/trace"
  assert smoke_private "無法建立私有目錄時不在共用目錄執行" $?
}
t_smoke_cache_home() {
  local alternate
  setup; alternate="$fake_home/other profile"
  mkdir "$alternate" || exit 2
  invoke_check update CODEX_STUB_PLUGINS=alpha
  cp "$bl" "$bl.keep" || exit 2
  invoke_check update-cached CODEX_HOME="$alternate" CODEX_STUB_EXEC_EXIT=7 CODEX_STUB_PLUGINS=beta
  [[ "$rc" == 7 ]] && has_line 'UPDATE_BASELINE=NOT_APPLIED'
  assert smoke_home "切換 CODEX_HOME 後必須通過新 smoke 才能更新" $?
  cmp -s "$bl" "$bl.keep"; assert smoke_home "新設定的 smoke 失敗時保留舊 baseline" $?
  invoke_check force CODEX_HOME="$alternate"
  invoke_check noforce CODEX_HOME="$alternate/." CODEX_STUB_EXEC_EXIT=7
  [[ "$rc" == 0 ]] && has_line '跳過'; assert smoke_home "同一設定的等價路徑可命中快取" $?
  invoke_check noforce CODEX_STUB_EXEC_EXIT=7
  [[ "$rc" == 7 ]]; assert smoke_home "回到預設設定不採信其他設定的快取" $?
}
t_b_empty_ambiguous_unknown() {  # 盤點真空（rc=0 無輸出）但 baseline 非空 → UNKNOWN 歧義、不當 removed-all、不改 baseline
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha
  run_check
  printf '%s' "$out" | grep -q '盤點為空但 baseline 有'; assert b_empty_unknown "報空盤點歧義" $?
  if printf '%s' "$out" | grep -qF 'plugins -: alpha'; then assert b_empty_unknown "不當 removed 漂移" 1; else assert b_empty_unknown "不當 removed 漂移" 0; fi
  assert b_empty_unknown "exit 0" "$rc"
  grep -q '^plugins=alpha$' "$bl"; assert b_empty_unknown "baseline 未變" $?
}
t_b_query_fail_unknown_update_refused() {  # 查詢失敗段 → UNKNOWN；--update-baseline 拒絕且 exit 2；失敗段不產 baseline
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha
  invoke_check update CODEX_STUB_CAP_FAIL=features CODEX_STUB_PLUGINS=alpha,beta
  printf '%s' "$out" | grep -q '查詢失敗'; assert b_fail_refused "報查詢失敗" $?
  printf '%s' "$out" | grep -q '拒絕更新 baseline'; assert b_fail_refused "拒絕更新" $?
  if [ "$rc" -eq 2 ]; then assert b_fail_refused "mutation 被拒 exit 2" 0; else assert b_fail_refused "mutation 被拒 exit 2（實際 ${rc}）" 1; fi
  grep -q '^plugins=alpha$' "$bl"; assert b_fail_refused "baseline 未被失敗盤點蓋掉" $?
  setup; run_check CODEX_STUB_CAP_FAIL=plugin   # 全新 home：查詢失敗＋無 baseline → 不產檔
  printf '%s' "$out" | grep -q '查詢失敗'; assert b_fail_refused "報查詢失敗(首跑)" $?
  if [ ! -f "$bl" ]; then assert b_fail_refused "首跑失敗不產 baseline" 0; else assert b_fail_refused "首跑失敗不產 baseline" 1; fi
}
t_b_list_hang_times_out() {  # plugin list 卡住 → 時限內放行、丟棄半截輸出、整組行程中止、smoke 照跑
  # 秒數帶每案不同的小數，好認出有沒有殘留行程。
  local start dur secs="61.$$"
  setup; start=$(date +%s)
  run_check CODEX_STUB_LIST_HANG="$secs" CODEX_CHECK_LIST_TIMEOUT_SEC=3 CODEX_STUB_MCP=srv:enabled
  dur=$(( $(date +%s) - start ))
  printf '%s' "$out" | grep -qF '啟用外掛: (查詢失敗：超過 3 秒沒有回應'; assert b_list_hang "訊息寫明逾時" $?
  printf '%s' "$out" | grep -F '啟用外掛: (查詢失敗' | grep -F '清單可能太大或網路太慢' | grep -F 'CODEX_CHECK_LIST_TIMEOUT_SEC' | grep -qF '前景時限'; assert b_list_hang "訊息給出調高時限的做法" $?
  if printf '%s' "$out" | grep -qF 'half@m1'; then assert b_list_hang "半截輸出不採信" 1; else assert b_list_hang "半截輸出不採信" 0; fi
  printf '%s' "$out" | grep -qF 'MCP servers (1): srv[enabled]'; assert b_list_hang "其他段照常盤點" $?
  assert b_list_hang "smoke 照跑 exit 0" "$rc"
  if [ "$dur" -lt 40 ]; then assert b_list_hang "40s 內完成（實際 ${dur}s）" 0; else assert b_list_hang "40s 內完成（實際 ${dur}s）" 1; fi
  if ps -A -o args 2>/dev/null | grep -F "sleep $secs" | grep -qv grep; then assert b_list_hang "沒有殘留行程" 1; else assert b_list_hang "沒有殘留行程" 0; fi
}
t_b_remote_list_fail_not_trusted() {  # 遠端清單抓不到（rc=0、只剩本機外掛）→ 查詢失敗，不報移除、不更新 baseline
  setup; invoke_check update CODEX_STUB_PLUGINS=local@m1,remote@m2
  # 一般模式要先跑：--update-baseline 不印漂移行，放在它後面驗不到「不得報移除」。
  run_check CODEX_STUB_PLUGINS=local@m1 CODEX_STUB_REMOTE_FAIL=1
  if printf '%s' "$out" | grep -qF 'plugins -:'; then assert b_remote_fail "一般模式不得報外掛被移除" 1; else assert b_remote_fail "一般模式不得報外掛被移除" 0; fi
  run_check CODEX_STUB_PLUGINS=local@m1 TMPDIR="$fake_home/no-such-dir"
  printf '%s' "$out" | grep -qF '啟用外掛: (查詢失敗：讀不到 codex 的錯誤輸出'; assert b_remote_fail "暫存檔建不出來時不採信清單" $?
  invoke_check update CODEX_STUB_PLUGINS=local@m1 CODEX_STUB_REMOTE_FAIL=1
  printf '%s' "$out" | grep -qF '啟用外掛: (查詢失敗：遠端外掛清單抓取失敗'; assert b_remote_fail "標成查詢失敗並說明原因" $?
  if [ "$rc" -eq 2 ]; then assert b_remote_fail "拒絕更新 exit 2" 0; else assert b_remote_fail "拒絕更新 exit 2（實際 ${rc}）" 1; fi
  grep -q '^plugins=.*remote@m2' "$bl"; assert b_remote_fail "baseline 未被殘缺清單蓋掉" $?
}
t_b_unparseable_blocks_update() {  # rc=0 有輸出但解析 0 筆 → UNPARSEABLE：不當漂移、--update-baseline 拒絕 exit 2
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha
  run_check CODEX_STUB_PLUGINS_GARBAGE=1
  printf '%s' "$out" | grep -q 'UNPARSEABLE'; assert b_unparseable "報 UNPARSEABLE" $?
  if printf '%s' "$out" | grep -qF 'plugins -: alpha'; then assert b_unparseable "不當 removed 漂移" 1; else assert b_unparseable "不當 removed 漂移" 0; fi
  assert b_unparseable "exit 0（警示非閘門）" "$rc"
  invoke_check update CODEX_STUB_PLUGINS_GARBAGE=1
  if [ "$rc" -eq 2 ]; then assert b_unparseable "解析失真拒更新 exit 2" 0; else assert b_unparseable "解析失真拒更新 exit 2（實際 ${rc}）" 1; fi
  grep -q '^plugins=alpha$' "$bl"; assert b_unparseable "baseline 未被失真盤點洗白" $?
  setup; invoke_check update CODEX_STUB_FEATURES=memories:true
  local states
  for states in memories:enabled memories:enabled,apps:true; do
    invoke_check update CODEX_STUB_FEATURES="$states"
    [[ "$rc" == 2 ]] && has_line 'UPDATE_BASELINE=REFUSED'
    assert b_unparseable "[$states] 功能狀態無法判讀，拒絕更新" $?
    grep -qx 'features=memories' "$bl"; assert b_unparseable "[$states] 保留原功能清單" $?
  done
  invoke_check update CODEX_STUB_FEATURES=memories:false
  [[ "$rc" == 0 ]] && grep -qx 'features=' "$bl"; assert b_unparseable "已確認全部停用，可寫入空清單" $?
}
t_b_corrupt_baseline() {   # baseline 檔格式壞 → 警示、不自動覆寫；--update-baseline 才能重建
  setup; echo 'this is junk not a baseline' > "$bl"
  run_check CODEX_STUB_PLUGINS=alpha
  printf '%s' "$out" | grep -q '格式不符'; assert b_corrupt "報格式不符" $?
  grep -q 'this is junk' "$bl"; assert b_corrupt "壞檔未被自動覆寫" $?
  invoke_check update CODEX_STUB_PLUGINS=alpha
  grep -q '^format=1$' "$bl"; assert b_corrupt "--update-baseline 重建成功" $?
}
t_b_flag_missing_no_cache() {  # skill 依賴旗標消失 → 醒目警示＋不寫 smoke 快取（不讓 24h 快取蓋掉不相容訊號）
  setup; run_check CODEX_STUB_HELP_DROP_FLAG=--ephemeral
  printf '%s' "$out" | grep -q '依賴旗標不在 exec --help.*--ephemeral'; assert b_flag_missing "警示缺 --ephemeral" $?
  printf '%s' "$out" | grep -q '不寫 24h 快取'; assert b_flag_missing "印出不寫快取" $?
  if [ ! -f "$fake_home/.claude/.codex-check-last" ]; then assert b_flag_missing "快取未寫" 0; else assert b_flag_missing "快取未寫" 1; fi
  assert b_flag_missing "exit 0（警示非閘門）" "$rc"
}
t_b_near_flag_not_matched() {  # help 只有 --sandbox-policy（近似旗標）→ --sandbox 必須判缺（邊界比對不得誤中）
  setup; run_check CODEX_STUB_HELP_NEARFLAG=1
  printf '%s' "$out" | grep -qE '依賴旗標不在 exec --help: --sandbox($|[[:space:],])'; assert b_near_flag "--sandbox 判缺" $?
  assert b_near_flag "exit 0" "$rc"
}
t_b_version_empty_no_cache_hit() {  # 版本解析不到 → 空==空也不許快取命中（身分未知不可背書）
  setup; invoke_check force CODEX_STUB_VERSION=NONE
  assert b_ver_empty "首跑 exit 0" "$rc"
  invoke_check noforce CODEX_STUB_VERSION=NONE
  printf '%s' "$out" | grep -q '不採信快取'; assert b_ver_empty "不採信快取" $?
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert b_ver_empty "跑了全檢" $?
}
t_b_cache_version_mismatch_miss() {  # 快取 <24h 但版本已變 → 當 miss 全檢；同版本回歸命中＋help 恰抓一次
  setup; invoke_check force
  invoke_check noforce CODEX_STUB_VERSION=0.145.0
  printf '%s' "$out" | grep -qF '快取版本 0.144.1 與當前 0.145.0 不符'; assert b_cache_vermiss "報版本不符" $?
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert b_cache_vermiss "跑了全檢" $?
  assert b_cache_vermiss "全檢成功 exit 0" "$rc"
  tracef="$fake_home/trace.hit"   # 新快取已寫 0.145.0 → 同版本命中；hit 路徑 exec --help 恰一次
  invoke_check noforce CODEX_STUB_VERSION=0.145.0 CODEX_STUB_TRACE="$tracef"
  printf '%s' "$out" | grep -q '跳過'; assert b_cache_vermiss "同版本回歸命中" $?
  n="$(grep -c '^exec --help' "$tracef" 2>/dev/null || true)"
  if [ "$n" = "1" ]; then assert b_cache_vermiss "exec --help 恰呼叫一次(hit)" 0; else assert b_cache_vermiss "exec --help 恰呼叫一次(hit)（實際 ${n}）" 1; fi
  tracef="$fake_home/trace.full"  # 全檢路徑也要恰一次（防 merge 復活 smoke 段的第二次抓取）
  invoke_check force CODEX_STUB_TRACE="$tracef"
  n="$(grep -c '^exec --help' "$tracef" 2>/dev/null || true)"
  if [ "$n" = "1" ]; then assert b_cache_vermiss "exec --help 恰呼叫一次(full)" 0; else assert b_cache_vermiss "exec --help 恰呼叫一次(full)（實際 ${n}）" 1; fi
}
t_b_probe_stderr_immune() {  # 升級後子命令印 stderr 噪音 → 盤點不得炸成 FAILED（4c3d477 同型地雷回歸案）
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha CODEX_STUB_LIST_STDERR=1 CODEX_STUB_HELP_STDERR=1
  assert b_stderr_immune "stderr 噪音下 --update-baseline 成功 exit 0" "$rc"
  if printf '%s' "$out" | grep -q '查詢失敗'; then assert b_stderr_immune "無查詢失敗" 1; else assert b_stderr_immune "無查詢失敗" 0; fi
  printf '%s' "$out" | grep -q 'UPDATE_BASELINE=OK'; assert b_stderr_immune "baseline 已寫" $?
  grep -q '^plugins=alpha$' "$bl"; assert b_stderr_immune "baseline 內容正確" $?
}
t_b_boilerplate_zero_is_empty() {  # 乾淨機器（零外掛/零 MCP boilerplate 訊息）→ EMPTY 而非 UNPARSEABLE，baseline 建得起來
  setup; invoke_check update CODEX_STUB_LIST_BOILERPLATE=1
  assert b_boilerplate "乾淨機器可建 baseline exit 0" "$rc"
  if printf '%s' "$out" | grep -q 'UNPARSEABLE'; then assert b_boilerplate "無 UNPARSEABLE 誤判" 1; else assert b_boilerplate "無 UNPARSEABLE 誤判" 0; fi
  printf '%s' "$out" | grep -q 'UPDATE_BASELINE=OK'; assert b_boilerplate "baseline 已寫" $?
  grep -q '^plugins=$' "$bl" && grep -q '^mcp=$' "$bl"; assert b_boilerplate "空段落如實寫入" $?
}
t_b_mcp_drift_and_fail() {  # mcp 段：正常解析、漂移偵測、查詢失敗三態
  setup; invoke_check update CODEX_STUB_MCP=srv1:enabled
  run_check CODEX_STUB_MCP=srv1:enabled,srv2:disabled
  printf '%s' "$out" | grep -qF 'mcp +: srv2[disabled]'; assert b_mcp "偵測到新 server" $?
  run_check CODEX_STUB_CAP_FAIL=mcp CODEX_STUB_MCP=srv1:enabled
  printf '%s' "$out" | grep -qF 'MCP servers: (查詢失敗)'; assert b_mcp "mcp 查詢失敗" $?
  assert b_mcp "exit 0（警示非閘門）" "$rc"
  setup; invoke_check update CODEX_STUB_MCP=disabled-tools:disabled
  run_check CODEX_STUB_MCP=disabled-tools:enabled
  has_line 'mcp +: disabled-tools[enabled]'; assert b_mcp "名稱含 disabled 時仍能看見啟用狀態" $?
  invoke_check update CODEX_STUB_MCP_TABLE='Name    Command    Args    Env    Cwd    Status    Auth
first    test    --mode disabled    -    -    enabled    Unsupported
Name    Url    Bearer Token Env Var    Status    Auth
second    https://example.invalid/enabled    -    disabled    Bearer token'
  grep -qxF 'mcp=first[enabled],second[disabled]' "$bl"; assert b_mcp "命令參數與 URL 不影響狀態欄" $?
}
t_b_mcp_all_unknown_unparseable() {  # mcp state 全 '?' ＝格式失真 → UNPARSEABLE、拒更新 exit 2
  setup; invoke_check update CODEX_STUB_MCP=srv1:enabled
  invoke_check update CODEX_STUB_MCP=srv1:weird,srv2:strange
  if [ "$rc" -eq 2 ]; then assert b_mcp_unk "全 ? 拒更新 exit 2" 0; else assert b_mcp_unk "全 ? 拒更新 exit 2（實際 ${rc}）" 1; fi
  printf '%s' "$out" | grep -q 'UPDATE_BASELINE=REFUSED'; assert b_mcp_unk "報 REFUSED" $?
  grep -q '^mcp=srv1\[enabled\]$' "$bl"; assert b_mcp_unk "baseline 未被失真盤點洗白" $?
}
t_b_marketplace_identity_drift() {  # 同名外掛換 marketplace（供應鏈識別變更）→ 必須呈現為漂移
  setup; invoke_check update CODEX_STUB_PLUGINS=alpha@m1
  run_check CODEX_STUB_PLUGINS=alpha@m2
  printf '%s' "$out" | grep -qF 'plugins +: alpha@m2'; assert b_mkt_identity "新識別 +" $?
  printf '%s' "$out" | grep -qF 'plugins -: alpha@m1'; assert b_mkt_identity "舊識別 -" $?
  cp "$bl" "$bl.keep" || exit 2
  local mixed='alpha@m1    installed, unknown    1.0
bar@m1    installed, disabled    1.0'
  invoke_check update CODEX_STUB_PLUGIN_TABLE="$mixed"
  [[ "$rc" == 2 ]] && has_line 'UPDATE_BASELINE=REFUSED'; assert b_mkt_identity "部分外掛狀態不明拒絕更新" $?
  cmp -s "$bl" "$bl.keep"; assert b_mkt_identity "部分外掛狀態不明保留原基準" $?
  run_check CODEX_STUB_PLUGIN_TABLE="$mixed"
  has_line 'UNPARSEABLE' && ! has_line 'plugins -: alpha@m1'; assert b_mkt_identity "部分外掛狀態不明不報移除" $?
  invoke_check update CODEX_STUB_PLUGIN_TABLE='marketplace-tools    unknown    1.0
bar@m1    installed, disabled    1.0'
  [[ "$rc" == 2 ]] && has_line 'UPDATE_BASELINE=REFUSED'; assert b_mkt_identity "名稱含 marketplace 也要驗狀態" $?
  cmp -s "$bl" "$bl.keep"; assert b_mkt_identity "名稱含 marketplace 的未知狀態不覆寫基準" $?
  local disabled='alpha@m1    installed, disabled    1.0.0'
  run_check CODEX_STUB_PLUGIN_TABLE="$disabled"
  has_line 'plugins -: alpha@m1'; assert b_mkt_identity "停用最後一個外掛仍報告漂移" $?
  invoke_check update CODEX_STUB_PLUGIN_TABLE="$disabled"
  [[ "$rc" == 0 ]] && grep -qx 'plugins=' "$bl"; assert b_mkt_identity "全部停用時可接受空的啟用清單" $?
  local header='Marketplace `m1`
/tmp/sample directory/.agents/plugins/marketplace.json

PLUGIN            STATUS         VERSION  SOURCE'
  invoke_check update CODEX_STUB_PLUGIN_TABLE="$header
$disabled
other@m1    not installed    3.0.0
beta@m2    installed, enabled    2.0.0"
  grep -qx 'plugins=beta@m2' "$bl"; assert b_mkt_identity "只記錄啟用外掛的完整識別" $?
}
t_b_hooks_unparseable() {  # config 有 hooks.state 但序列化格式變（單引號鍵）→ UNPARSEABLE；沒有 baseline 可沿用時拒更新（hooks 洗白代價最高）
  setup; mkdir -p "$fake_home/.codex"
  printf "[hooks.state.'myhook:abc123']\ntrusted = true\n" > "$fake_home/.codex/config.toml"
  run_check CODEX_STUB_PLUGINS=alpha
  printf '%s' "$out" | grep -qF '受信任 hooks: (UNPARSEABLE'; assert b_hooks_unp "hooks 報 UNPARSEABLE" $?
  invoke_check update CODEX_STUB_PLUGINS=alpha
  if [ "$rc" -eq 2 ]; then assert b_hooks_unp "hooks 失真拒更新 exit 2" 0; else assert b_hooks_unp "hooks 失真拒更新 exit 2（實際 ${rc}）" 1; fi
}
hooks_cfg() { mkdir -p "$fake_home/.codex"; printf "$1" > "$fake_home/.codex/config.toml"; }
hooks_accepted() {  # 前置：接受過 hooks=old:stop:0:0 的 baseline，captured 改成固定的舊日期，才分得出「沿用」與「本次」
  setup; hooks_cfg '[hooks.state."old:stop:0:0"]\ntrusted_hash = "x"\n'
  invoke_check update CODEX_STUB_PLUGINS=alpha
  sed 's/^captured=.*/captured=2026-07-17T01:28:20+0800/' "$bl" > "$bl.t" && mv "$bl.t" "$bl"
  hooks_cfg '[hooks.state]\n'   # 2026-12-24 真機樣本：只剩空表，無法證明「沒有 hook」
}
t_b_hooks_carried() {  # 只有 hooks 無法判定、且有接受過的 baseline → 其他段照常更新，hooks 沿用舊值並標未確認
  hooks_accepted
  invoke_check update CODEX_STUB_PLUGINS=alpha,beta
  assert b_hooks_carry "exit 0" "$rc"
  has_line 'UPDATE_BASELINE=OK（hooks 未確認'; assert b_hooks_carry "哨兵 OK 註明 hooks 未確認" $?
  grep -q '^plugins=alpha,beta$' "$bl"; assert b_hooks_carry "其他段已更新" $?
  grep -q '^hooks=old:stop:0:0$' "$bl"; assert b_hooks_carry "hooks 沿用舊值（不得寫成空）" $?
  grep -q '^hooks_unconfirmed=2026-07-17T01:28:20+0800$' "$bl"; assert b_hooks_carry "標記 hooks 值最後接受的時間" $?
  run_check CODEX_STUB_PLUGINS=alpha,beta
  has_line 'hooks 值沿用自 2026-07-17T01:28:20+0800'; assert b_hooks_carry "之後每次都提醒 hooks 未確認" $?
  if has_line '能力面漂移' || has_line '無漂移'; then assert b_hooks_carry "不報漂移、也不宣稱無漂移" 1; else assert b_hooks_carry "不報漂移、也不宣稱無漂移" 0; fi
  invoke_check update-cached CODEX_STUB_PLUGINS=alpha,gamma
  has_line '跳過（-f 強制重查）'; assert b_hooks_carry "快取命中路徑有走到" $?
  has_line 'UPDATE_BASELINE=OK（hooks 未確認'; assert b_hooks_carry "快取命中路徑的哨兵同樣註明" $?
  grep -q '^plugins=alpha,gamma$' "$bl" && grep -q '^hooks=old:stop:0:0$' "$bl" && grep -q '^hooks_unconfirmed=2026-07-17T01:28:20+0800$' "$bl"
  assert b_hooks_carry "再次沿用時，值與時間都不變" $?
}
t_b_hooks_carried_then_confirmed() {  # hooks 恢復可判定 → 拿沿用的舊值比出漂移；再更新一次就清掉未確認標記
  hooks_accepted
  invoke_check update CODEX_STUB_PLUGINS=alpha
  hooks_cfg '[hooks.state."new:stop:0:0"]\ntrusted_hash = "x"\n'
  run_check CODEX_STUB_PLUGINS=alpha
  has_line 'hooks +: new:stop:0:0'; assert b_hooks_confirm "新 hook 報成漂移" $?
  has_line 'hooks -: old:stop:0:0（hooks 基準值沿用自 2026-07-17T01:28:20+0800）'; assert b_hooks_confirm "舊 hook 報成漂移，並註明舊值的接受時間" $?
  hooks_cfg '[hooks.state."old:stop:0:0"]\ntrusted_hash = "x"\n'
  run_check CODEX_STUB_PLUGINS=alpha
  has_line '無漂移（hooks 基準值沿用自 2026-07-17T01:28:20+0800）'; assert b_hooks_confirm "恢復成同一個值：無漂移，同樣註明時間" $?
  hooks_cfg '[hooks.state."new:stop:0:0"]\ntrusted_hash = "x"\n'
  invoke_check update CODEX_STUB_PLUGINS=alpha
  grep -q '^hooks=new:stop:0:0$' "$bl"; assert b_hooks_confirm "接受後寫入新值" $?
  if grep -q '^hooks_unconfirmed=' "$bl"; then assert b_hooks_confirm "標記已清除" 1; else assert b_hooks_confirm "標記已清除" 0; fi
  if printf '%s\n' "$out" | grep -qx 'UPDATE_BASELINE=OK'; then assert b_hooks_confirm "哨兵回到單純的 OK" 0; else assert b_hooks_confirm "哨兵回到單純的 OK" 1; fi
  if has_line '段現為空、原 baseline 非空'; then assert b_hooks_confirm "hooks 有值時不提示變空" 1; else assert b_hooks_confirm "hooks 有值時不提示變空" 0; fi
  hooks_cfg 'model = "x"\n'   # hooks.state 整段消失：接受時要看得到「hooks 變成空的」
  invoke_check update CODEX_STUB_PLUGINS=alpha
  has_line '注意: hooks 段現為空、原 baseline 非空'; assert b_hooks_confirm "hooks 從有值變空時有提示" $?
}
t_b_hooks_carry_refused() {  # 沿用只限「唯一的問題是 hooks 無法判定」；其餘情況照舊拒絕，baseline 一個位元組都不動
  refused_untouched() {  # <情境>
    if [ "$rc" -eq 2 ] && has_line 'UPDATE_BASELINE=REFUSED'; then assert b_hooks_refuse "$1：REFUSED、exit 2" 0; else assert b_hooks_refuse "$1：REFUSED、exit 2（實際 ${rc}）" 1; fi
    cmp -s "$bl" "$bl.keep"; assert b_hooks_refuse "$1：baseline 不動" $?
  }
  hooks_accepted; cp "$bl" "$bl.keep"
  invoke_check update CODEX_STUB_PLUGINS=beta CODEX_STUB_CAP_FAIL=mcp; refused_untouched "另有 mcp 查詢失敗"
  chmod 000 "$fake_home/.codex/config.toml"
  invoke_check update CODEX_STUB_PLUGINS=beta; refused_untouched "config.toml 讀不到"
  chmod 600 "$fake_home/.codex/config.toml"
  invoke_check update CODEX_STUB_PLUGINS=beta CODEX_STUB_EXEC_EXIT=7
  has_line 'UPDATE_BASELINE=NOT_APPLIED'; assert b_hooks_refuse "smoke 失敗：NOT_APPLIED" $?
  cmp -s "$bl" "$bl.keep"; assert b_hooks_refuse "smoke 失敗：baseline 不動" $?
  echo 'this is junk not a baseline' > "$bl"; cp "$bl" "$bl.keep"
  invoke_check update CODEX_STUB_PLUGINS=beta; refused_untouched "baseline 壞檔（沒有可沿用的值）"
}
t_b_flag_incompat_cache_not_trusted() {  # 命中側對稱守衛：本次盤點旗標不相容 → 舊綠快取不採信
  setup; invoke_check force
  invoke_check noforce CODEX_STUB_HELP_DROP_FLAG=--ephemeral
  printf '%s' "$out" | grep -q '依賴旗標相容性未確立 → 不採信快取'; assert b_flag_nohit "不採信快取" $?
  printf '%s' "$out" | grep -q 'read-only smoke test'; assert b_flag_nohit "跑了全檢" $?
  assert b_flag_nohit "exit 0" "$rc"
}

# --- S 系列：stderr 壞掉時，失敗狀態仍要完整（CODEX-CHECK-SH-STDERR，2026-10-18；對應 Windows codex-check.tests.ps1
#     的 P 系列 broken-stderr 案）。斷言只看 stdout、退出碼與檔案狀態：哨兵、exit code、快取刪除、baseline 不動。---
# 兩種壞法：
#   closed＝stderr 被關閉（`2>&-`）：重導 `>&2` 失敗、回非零；舊版在 set -e 段落會整支中止。
#   epipe ＝stderr 是讀端已關的 pipe：寫入觸發 SIGPIPE，主 shell 直接被訊號殺掉（set +e 段落也一樣）。
#           用 perl 建 pipe、關讀端、把寫端接成 stderr；先把 SIGPIPE 重設成預設動作再 exec——呼叫端若忽略
#           SIGPIPE，子行程會繼承「忽略」，寫入就只回 EPIPE，測不到被訊號殺掉的那條路。
break_stderr_epipe='$SIG{PIPE} = "DEFAULT"; pipe(my $r, my $w) or die "pipe: $!"; close($r); open(STDERR, ">&", $w) or die "dup: $!"; exec @ARGV or exit 127'
invoke_broken() {  # invoke_broken <closed|epipe> <force|update|badarg> [ENV=V…]
  local how="$1" bmode="$2" barg=""
  shift 2
  case "$bmode" in
    force)  barg="-f" ;;
    update) barg="-f --update-baseline" ;;
    badarg) barg="--no-such-flag" ;;
  esac
  case "$how" in
    closed) out="$(env -u CODEX_HOME HOME="$fake_home" PATH="$stubs:$PATH" CODEX_STUB_LASTMSG=CODEX_OK "$@" bash "$script" $barg 2>&-)"; rc=$? ;;
    epipe)  out="$(perl -e "$break_stderr_epipe" env -u CODEX_HOME HOME="$fake_home" PATH="$stubs:$PATH" CODEX_STUB_LASTMSG=CODEX_OK "$@" bash "$script" $barg)"; rc=$? ;;
  esac
}
has_line() { printf '%s\n' "$out" | grep -qF -- "$1"; }
line_of() { printf '%s\n' "$out" | grep -nF -- "$1" | head -n 1 | cut -d: -f1; }

t_s_harness_breaks_stderr() {  # 前提：兩種壞法真的會讓未保護的 `echo >&2` 中止；不成立的話 S 系列的綠燈不代表任何事
  # 三件事都要成立（Codex 10/18：只看 SURVIVED 缺席時，啟動器根本沒跑起 bash 也會假綠）：
  # 有 STARTED（bash 真的跑起來了）、沒有 SURVIVED（在寫 stderr 那一步停下）、退出碼對（closed＝1、epipe＝128＋SIGPIPE）。
  local o r sigpipe_rc
  sigpipe_rc=$((128 + $(kill -l PIPE)))
  o="$(bash -c 'echo STARTED; set -e; echo x >&2; echo SURVIVED' 2>&-)"; r=$?
  case "$o" in *STARTED*) case "$o" in *SURVIVED*) r="SURVIVED" ;; esac ;; *) r="沒跑起來" ;; esac
  if [ "$r" = "1" ]; then assert s_harness "closed：set -e 下未保護的 echo >&2 會中止（exit 1）" 0; else assert s_harness "closed：set -e 下未保護的 echo >&2 會中止（實際 ${r}）" 1; fi
  o="$(perl -e "$break_stderr_epipe" bash -c 'echo STARTED; set +e; echo x >&2; echo SURVIVED')"; r=$?
  case "$o" in *STARTED*) case "$o" in *SURVIVED*) r="SURVIVED" ;; esac ;; *) r="沒跑起來" ;; esac
  if [ "$r" = "$sigpipe_rc" ]; then assert s_harness "epipe：連 set +e 下的 echo >&2 也會被 SIGPIPE 殺掉（exit ${sigpipe_rc}）" 0; else assert s_harness "epipe：連 set +e 下的 echo >&2 也會被 SIGPIPE 殺掉（實際 ${r}，預期 ${sigpipe_rc}）" 1; fi
}
t_s_bad_arg() {  # 未知參數 → exit 2（舊版：closed 塌成 1、epipe 被訊號殺掉）
  local how
  for how in closed epipe; do
    setup; invoke_broken "$how" badarg
    if [ "$rc" -eq 2 ]; then assert s_bad_arg "[$how] exit 2" 0; else assert s_bad_arg "[$how] exit 2（實際 ${rc}）" 1; fi
  done
}
t_s_refused() {  # 盤點有查詢失敗段＋--update-baseline → 哨兵 REFUSED、exit 2、不產 baseline
  local how
  for how in closed epipe; do
    setup; invoke_broken "$how" update CODEX_STUB_CAP_FAIL=plugin
    has_line 'UPDATE_BASELINE=REFUSED'; assert s_refused "[$how] 哨兵 REFUSED" $?
    if [ "$rc" -eq 2 ]; then assert s_refused "[$how] exit 2" 0; else assert s_refused "[$how] exit 2（實際 ${rc}）" 1; fi
    if [ ! -f "$bl" ]; then assert s_refused "[$how] 不產 baseline" 0; else assert s_refused "[$how] 不產 baseline" 1; fi
  done
}
t_s_no_baseline() {  # 無 baseline（NO_BASELINE 診斷）→ 照常跑完 smoke、exit 0、寫快取
  local how
  for how in closed epipe; do
    setup; invoke_broken "$how" force
    assert s_no_baseline "[$how] exit 0" "$rc"
    has_line '=== read-only smoke test ==='; assert s_no_baseline "[$how] smoke 有跑" $?
    grep -q 'smoke=OK' "$fake_home/.claude/.codex-check-last" 2>/dev/null; assert s_no_baseline "[$how] 寫入快取" $?
  done
}
t_s_corrupt_baseline() {  # baseline 格式不符（診斷）→ 照常跑完 smoke、exit 0、壞檔不被覆寫
  local how
  for how in closed epipe; do
    setup; echo 'this is junk not a baseline' > "$bl"; invoke_broken "$how" force
    assert s_corrupt "[$how] exit 0" "$rc"
    has_line '=== read-only smoke test ==='; assert s_corrupt "[$how] smoke 有跑" $?
    grep -q 'this is junk' "$bl"; assert s_corrupt "[$how] 壞檔未被覆寫" $?
  done
}
t_s_smoke_fail() {  # smoke 非零退出＋--update-baseline → 快取已刪、exit＝smoke 的退出碼、NOT_APPLIED
  local how
  for how in closed epipe; do
    setup; echo stale > "$fake_home/.claude/.codex-check-last"
    invoke_broken "$how" update CODEX_STUB_EXEC_EXIT=7
    if [ "$rc" -eq 7 ]; then assert s_smoke_fail "[$how] exit 7（smoke passthrough）" 0; else assert s_smoke_fail "[$how] exit 7（實際 ${rc}）" 1; fi
    if [ ! -f "$fake_home/.claude/.codex-check-last" ]; then assert s_smoke_fail "[$how] 快取已刪" 0; else assert s_smoke_fail "[$how] 快取已刪" 1; fi
    has_line 'UPDATE_BASELINE=NOT_APPLIED'; assert s_smoke_fail "[$how] 哨兵 NOT_APPLIED" $?
  done
}
t_smoke_cache_invalidation() {
  local how cache_file kind before
  for how in normal closed epipe; do
    setup; run_check
    cache_file="$fake_home/.claude/.codex-check-last"
    chmod 500 "$fake_home/.claude" || exit 2
    if [[ "$how" == normal ]]; then
      invoke_check update CODEX_STUB_EXEC_EXIT=7
      has_line '已將它設為過期'; assert cache_expire "回報過期，沒有誤報已刪除" $?
    else
      invoke_broken "$how" update CODEX_STUB_EXEC_EXIT=7
    fi
    chmod 700 "$fake_home/.claude" || exit 2
    [[ "$rc" == 7 && ! -e "$bl" ]] && has_line 'UPDATE_BASELINE=NOT_APPLIED'
    assert cache_expire "[$how] 保留 smoke 退出碼與 NOT_APPLIED" $?
    [[ -f "$cache_file" && "$(stat -c %Y -- "$cache_file")" == 0 ]]
    assert cache_expire "[$how] 目錄無法刪檔時讓快取過期" $?
    invoke_check noforce CODEX_STUB_EXEC_EXIT=7
    [[ "$rc" == 7 ]] && has_line '=== read-only smoke test ==='
    assert cache_expire "[$how] 下次未加 -f 仍重查" $?
  done
  for kind in readonly symlink hardlink unrelated; do
    setup; run_check
    cache_file="$fake_home/.claude/.codex-check-last"
    case "$kind" in
      readonly) chmod 400 "$cache_file" || exit 2 ;;
      symlink) mv "$cache_file" "$fake_home/other" && ln -s "$fake_home/other" "$cache_file" || exit 2 ;;
      hardlink) ln "$cache_file" "$fake_home/other" || exit 2 ;;
      unrelated) echo '使用者檔案' > "$cache_file" ;;
    esac
    cp "$cache_file" "$fake_home/before" || exit 2
    before="$(stat -Lc %y -- "$cache_file")" || exit 2
    chmod 500 "$fake_home/.claude" || exit 2
    invoke_check update CODEX_STUB_LASTMSG=NOT_CODEX_OK
    chmod 700 "$fake_home/.claude" || exit 2
    [[ "$rc" == 1 ]] && has_line 'UPDATE_BASELINE=NOT_APPLIED' && has_line '殘留快取仍可能被採信'
    assert cache_expire "[$kind] 失效失敗要保留狀態並警告" $?
    [[ "$(stat -Lc %y -- "$cache_file")" == "$before" ]] && cmp -s "$cache_file" "$fake_home/before"
    assert cache_expire "[$kind] 保留檔案內容與修改時間" $?
  done
}
t_s_smoke_no_sentinel() {  # smoke exit 0 但沒有精確 sentinel＋--update-baseline → 快取已刪、exit 1、NOT_APPLIED
  local how
  for how in closed epipe; do
    setup; echo stale > "$fake_home/.claude/.codex-check-last"
    invoke_broken "$how" update CODEX_STUB_LASTMSG=NOT_CODEX_OK
    if [ "$rc" -eq 1 ]; then assert s_no_sentinel "[$how] exit 1" 0; else assert s_no_sentinel "[$how] exit 1（實際 ${rc}）" 1; fi
    if [ ! -f "$fake_home/.claude/.codex-check-last" ]; then assert s_no_sentinel "[$how] 快取已刪" 0; else assert s_no_sentinel "[$how] 快取已刪" 1; fi
    has_line 'UPDATE_BASELINE=NOT_APPLIED'; assert s_no_sentinel "[$how] 哨兵 NOT_APPLIED" $?
  done
}
t_s_diag_after_sentinel() {  # stderr 正常時：診斷照樣印出，而且排在哨兵之後（stdout、stderr 合流看先後）
  local a b
  setup; invoke_check update CODEX_STUB_CAP_FAIL=plugin
  a="$(line_of 'UPDATE_BASELINE=REFUSED')"; b="$(line_of '拒絕更新 baseline')"
  if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then assert s_diag_order "REFUSED 哨兵在拒絕理由之前" 0; else assert s_diag_order "REFUSED 哨兵在拒絕理由之前（${a:-無}／${b:-無}）" 1; fi
  setup; invoke_check update CODEX_STUB_EXEC_EXIT=7
  a="$(line_of 'UPDATE_BASELINE=NOT_APPLIED')"; b="$(line_of 'smoke test failed (exit 7)')"
  if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then assert s_diag_order "NOT_APPLIED 哨兵在 smoke 失敗診斷之前" 0; else assert s_diag_order "NOT_APPLIED 哨兵在 smoke 失敗診斷之前（${a:-無}／${b:-無}）" 1; fi
  setup; invoke_check update CODEX_STUB_LASTMSG=NOT_CODEX_OK
  a="$(line_of 'UPDATE_BASELINE=NOT_APPLIED')"; b="$(line_of 'smoke exit 0 但無精確 CODEX_OK sentinel')"
  if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then assert s_diag_order "NOT_APPLIED 哨兵在無 sentinel 診斷之前" 0; else assert s_diag_order "NOT_APPLIED 哨兵在無 sentinel 診斷之前（${a:-無}／${b:-無}）" 1; fi
  setup; invoke_check force
  has_line 'NO_BASELINE'; assert s_diag_order "stderr 正常時 NO_BASELINE 診斷仍印出" $?
  setup; out="$(env -u CODEX_HOME HOME="$fake_home" PATH="$stubs:$PATH" bash "$script" --no-such-flag 2>&1)"; rc=$?
  if [ "$rc" -eq 2 ]; then assert s_diag_order "stderr 正常時未知參數 exit 2" 0; else assert s_diag_order "stderr 正常時未知參數 exit 2（實際 ${rc}）" 1; fi
  has_line 'unknown arg: --no-such-flag'; assert s_diag_order "stderr 正常時未知參數診斷仍印出" $?
}

all_tests="t_happy_path t_offline_unknown t_fake_pass_rejected t_ansi_stripped t_h1_leading_warning t_h1_warning_has_version t_h1_no_version t_h5_multiline t_h5_blank_second_line t_h5_junk t_h5_prerelease_current t_h3_npm_hang t_h3_partial_stdout_discarded t_h3_print_then_fail t_h4_empty_cache_miss t_h4_oldformat_cache_miss t_h4_truncated_line_miss t_h4_future_mtime_miss t_h4_newformat_cache_hit t_h2_exact_ok t_h2_not_ok_rejected t_h2_refusal_rejected t_h2_no_flag_when_unsupported t_h4_missing_latest_field t_h4_missing_verdict_field t_h2_large_help_keeps_lastmsg t_h1_huge_banner_no_crash t_smoke_read_only t_smoke_stderr_noise_no_crash t_b_no_autocreate_then_update t_b_no_drift t_b_drift_warns_no_rewrite t_b_update_baseline t_b_baseline_write_failure t_smoke_private_dir t_smoke_cache_home t_b_empty_ambiguous_unknown t_b_query_fail_unknown_update_refused t_b_list_hang_times_out t_b_remote_list_fail_not_trusted t_b_unparseable_blocks_update t_b_corrupt_baseline t_b_flag_missing_no_cache t_b_near_flag_not_matched t_b_version_empty_no_cache_hit t_b_cache_version_mismatch_miss t_b_probe_stderr_immune t_b_boilerplate_zero_is_empty t_b_mcp_drift_and_fail t_b_mcp_all_unknown_unparseable t_b_marketplace_identity_drift t_b_hooks_unparseable t_b_hooks_carried t_b_hooks_carried_then_confirmed t_b_hooks_carry_refused t_b_flag_incompat_cache_not_trusted t_s_harness_breaks_stderr t_s_bad_arg t_s_refused t_s_no_baseline t_s_corrupt_baseline t_s_smoke_fail t_smoke_cache_invalidation t_s_smoke_no_sentinel t_s_diag_after_sentinel"
# 清單自檢（2026-10-18，CODEX-CHECK-SH-STDERR 實作時抓到）：清單裡兩個名字黏在一起時（少一個空白），
# 那一項只會印「command not found」、不計入 TOTAL，兩個既有測試就被靜默跳過。
# 規則：清單裡每個名字都必須是已定義的函式，每個已定義的 t_* 函式也都必須在清單裡；不一致就停（exit 2）。
for t in $all_tests; do
  declare -F "$t" >/dev/null || { echo "STOP 測試清單有未定義的名字：$t" >&2; exit 2; }
done
for t in $(declare -F | awk '$3 ~ /^t_/ { print $3 }'); do
  case " $all_tests " in *" $t "*) ;; *) echo "STOP 已定義但不在測試清單裡：$t" >&2; exit 2 ;; esac
done
tests="${*:-$all_tests}"
for t in $tests; do
  case " $all_tests " in
    *" $t "*) "$t" ;;
    *) echo "unknown test: $t" >&2; exit 2 ;;
  esac
done
echo "TOTAL $total FAIL $fails"
exit "$((fails > 0))"
