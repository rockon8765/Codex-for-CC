# exit-code-contract.tests.ps1 -- Windows：codex-consult / codex-exec 的退出碼契約回歸測試。
#
# 契約：「哨兵訊息 ＋ 專屬退出碼」。42 = 疑似配額/認證失敗（呼叫端停止重試）；
#       46 = 逐字稿寫入失敗（不得回報成功、不得鑄證）；其餘 = 原樣傳回 codex 的退出碼。
#
# 這份測試守的是**三條**曾經讓契約塌成 rc 1 的路（全部實測過，見
# docs/exit-code-contract-plan-2026-08-19.md §2.1）：
#   (1) $WarningPreference='Stop' → Write-Warning 變終止性例外，走不到 exit。
#   (2) $ErrorActionPreference='Stop' ＋ $PSNativeCommandUseErrorActionPreference=$true
#       → native 非零退出直接丟例外，連 $LASTEXITCODE 都抓不到。
#   (3) pipeline 內用 -ErrorAction Stop 寫 log → log 壞掉時在擷取 rc 前中止（同型）。
# 另外守「哨兵必須在 stderr、不得污染 stdout」——warning stream 跨 process 會落到 OS stdout。
#
# ⚠️ 涵蓋範圍（別讀成「全部守住了」）：
#   - preference 矩陣在 pwsh 是 2³；WinPS 5.1 沒有 native preference，只跑 2² 並標 N/A。
#   - 分類**精度**的案例（§2）目前**刻意有一條是紅的**，見該節註解。
#   - 假 codex 只模擬 stdout/stderr/rc，不模擬逾時、部分輸出、串流中斷。
#
# ⚠️ 兩支受測腳本都**必須**透過測試接縫換掉 codex 本體，否則會打到真的 codex
#    （2026-08-19 我就誤打過 4 次）。每個 child 另有硬性 timeout 當第二道保險。

param([ValidateSet('pwsh', 'powershell')][string]$Shell = 'pwsh')

$ErrorActionPreference = 'Stop'
$script:pass = 0
$script:fail = 0
$script:failed = @()
$script:xfail = 0            # 已知會紅、且**刻意**保留的案例（見 §2）
$CHILD_TIMEOUT_MS = 30000

function Read-Utf8([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return "" }
  return [System.IO.File]::ReadAllText($path, (New-Object System.Text.UTF8Encoding $false))
}
function Write-Utf8([string]$path, [string]$text) {
  [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding $false))
}

function Check([string]$name, [bool]$cond, [string]$detail) {
  if ($cond) { $script:pass++; return }
  $script:fail++
  $script:failed += $name
  Write-Output ("  FAIL  " + $name + $(if ($detail) { "`n        " + $detail } else { "" }))
}
# 刻意保留的紅燈：印出來但不計入 fail，且**必須真的紅**——如果它變綠了，代表
# 被修好了（或案子被削弱了），此時反而要報 FAIL 逼人回來更新本檔。
function CheckXFail([string]$name, [bool]$condShouldBeFalse, [string]$why, [string]$detail) {
  if (-not $condShouldBeFalse) {
    $script:xfail++
    Write-Output ("  XFAIL " + $name + "  <- 已知未修：" + $why)
    return
  }
  $script:fail++
  $script:failed += ($name + "(XFAIL 變綠了，請更新本檔)")
  Write-Output ("  FAIL  " + $name + " —— 這個案子原本應該是紅的。若你剛修好它，請把 CheckXFail 改成 Check。" +
    $(if ($detail) { "`n        " + $detail } else { "" }))
}

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$scriptsDir = Join-Path $here "..\scripts"
$consult = Join-Path $scriptsDir "codex-consult.ps1"
$execSut = Join-Path $scriptsDir "codex-exec.ps1"

$root = Join-Path ([System.IO.Path]::GetTempPath()) ("xcode-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$fakeHome = Join-Path $root "home"
New-Item -ItemType Directory -Path (Join-Path $fakeHome ".claude") -Force | Out-Null
$repo = Join-Path $root "repo"; New-Item -ItemType Directory -Path $repo -Force | Out-Null
$brief = Join-Path $root "brief.md"; Write-Utf8 $brief "test brief"
$outFixture = Join-Path $root "fake-stdout.txt"
$errFixture = Join-Path $root "fake-stderr.txt"
$trace = Join-Path $root "stub-trace.txt"

# 假 codex：stdout 與 stderr **分開**餵（2026-08-19 之前只能餵 stdout，
# 導致「分類器該看哪一段」這件事根本測不到）。每次執行寫一行 trace，用來證明
# 接縫真的生效、而且恰好執行一次（不是完全沒跑而讓斷言以錯誤理由通過）。
$fakeCodex = Join-Path $root "fake-codex.cmd"
@'
@echo off
>>"%FAKE_TRACE%" echo RAN
if "%FAKE_LOCK_LOG%"=="1" for %%f in ("%FAKE_LOGDIR%\*.txt") do attrib +r "%%f"
type "%FAKE_OUT_FILE%"
type "%FAKE_ERR_FILE%" 1>&2
exit /b %FAKE_EXIT%
'@ | Set-Content -LiteralPath $fakeCodex -Encoding ascii

# poison stub：用來證明「exec 讀的是自己的接縫變數」。它一被叫到就留下 POISON 記號並回 99。
# ⚠️ 存在的理由是安全而不只是斷言：exec 的接縫**永遠**要指向某個 stub。
#    2026-08-19 的舊版把它留空來測隔離，結果 exec fallback 到真的 C:\npm\codex.cmd
#    （--sandbox workspace-write），而斷言「fake 沒被叫到」正好因此通過 —— 測試綠燈、
#    真 codex 被打。Codex 反方審查抓到，屬實。
$poisonCodex = Join-Path $root "poison-codex.cmd"
@'
@echo off
>>"%FAKE_TRACE%" echo POISON
exit /b 99
'@ | Set-Content -LiteralPath $poisonCodex -Encoding ascii

# wrapper：注入三個 preference 的唯一辦法（-File 無法設 preference 變數）。
# 參數全走環境變數：實測 Start-Process -ArgumentList 傳空字串會整組位移，
# 而 **陣列 splat 會被當成位置參數**（-Dir 不被認成參數名）→ 兩者都會讓案子
# 以錯誤的理由「通過」。故一律 hashtable splat。
# ⚠️ 必須 UTF-8 **with BOM**：WinPS 5.1 讀無 BOM 的 .ps1 用 ANSI 解碼，
#    $env:XC_TARGET 裡的「超級模式」會變亂碼而找不到檔。
$wrapper = Join-Path $root "wrapper.ps1"
$wrapperSrc = @'
if ($env:XC_WARN) { $WarningPreference = $env:XC_WARN }
if ($env:XC_EAP)  { $ErrorActionPreference = $env:XC_EAP }
if ($env:XC_NATIVE -eq 'true')  { $PSNativeCommandUseErrorActionPreference = $true }
if ($env:XC_NATIVE -eq 'false') { $PSNativeCommandUseErrorActionPreference = $false }
$ht = @{}
foreach ($pair in ($env:XC_ARGS -split "`n")) {
  if (-not $pair) { continue }
  $k, $v = $pair -split '=', 2
  if ($v -eq '__SWITCH__') { $ht[$k] = $true } else { $ht[$k] = $v }
}
if ($env:XC_THROW) {
  try { & $env:XC_TARGET @ht | ForEach-Object { throw 'DOWNSTREAM-BOOM' } }
  catch { Write-Output 'DOWNSTREAM-CAUGHT' }
  exit 0
}
& $env:XC_TARGET @ht
exit $LASTEXITCODE
'@
[System.IO.File]::WriteAllText($wrapper, $wrapperSrc, (New-Object System.Text.UTF8Encoding $true))

# ─────────────────────────────────────────────────────────────────────────────
function Invoke-Sut {
  param(
    [string]$Target, [hashtable]$Params,
    [string]$Warn = '', [string]$Eap = '', [string]$Native = '',
    [string]$StdoutText = '', [string]$StderrText = '', [int]$FakeExit = 0,
    [string]$SeamVar = 'SUPER_MODE_CODEX_CMD',
    [switch]$LockLog, [switch]$BreakLogDir,
    # 新 preflight 的兩條路：logdir 建不出來、暫存簡報寫不出去。
    [switch]$BreakClaudeRoot, [switch]$BreakTemp,
    # PATH 只剩空目錄 ⇒ cmd.exe 找不到（node 另由 SUPER_MODE_NODE 指定）。
    [switch]$BreakPath,
    # wrapper 在下游丟例外（native 已在跑）。
    [switch]$DownstreamThrow
  )
  $o = Join-Path $root "o.txt"; $e = Join-Path $root "e.txt"
  Remove-Item -LiteralPath $o, $e, $trace -Force -ErrorAction SilentlyContinue
  # 每案重建乾淨的假家目錄：logdir 只能有一份 log，stub 的 glob 才會精準命中。
  $fakeLogDir = Join-Path $fakeHome ".claude\super-mode-logs"
  if (Test-Path -LiteralPath $fakeLogDir) {
    Get-ChildItem -LiteralPath $fakeLogDir -File -Force -ErrorAction SilentlyContinue |
      ForEach-Object { try { $_.IsReadOnly = $false } catch {}; Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $fakeLogDir -Recurse -Force -ErrorAction SilentlyContinue
  }
  if ($BreakLogDir) {
    # logdir 位置放一個**檔案**：Test-Path 會回 true 所以腳本不會嘗試建目錄，
    # 接著 preflight 的 WriteAllText 必定失敗 → 這是「還沒呼叫 codex 就壞」那條路。
    New-Item -ItemType Directory -Path (Split-Path -Parent $fakeLogDir) -Force | Out-Null
    Set-Content -LiteralPath $fakeLogDir -Value "not a directory" -Encoding ascii
  }
  if ($BreakClaudeRoot) {
    # 把 ~/.claude 本身變成**檔案** ⇒ logdir 不存在且建不出來 ⇒ New-Item 丟例外。
    # 這才碰得到新程式碼；§5d 的「logdir 是檔案」會讓 Test-Path 為真而跳過 New-Item。
    $claudeDir = Join-Path $fakeHome ".claude"
    if (Test-Path -LiteralPath $claudeDir) { Remove-Item -LiteralPath $claudeDir -Recurse -Force -ErrorAction SilentlyContinue }
    Set-Content -LiteralPath $claudeDir -Value "not a directory" -Encoding ascii
  }
  $env:FAKE_LOGDIR = $fakeLogDir
  $env:FAKE_LOCK_LOG = $(if ($LockLog) { "1" } else { "0" })
  Write-Utf8 $outFixture $StdoutText
  Write-Utf8 $errFixture $StderrText

  # ⚠️ **兩個接縫變數永遠都要有值**，不留空。留空會讓對應的腳本 fallback 到真的
  #    C:\npm\codex.cmd —— 測試可能因此打到真 codex（exec 還是 workspace-write），
  #    而「stub 沒被叫到」這種斷言反而會因為打了真 codex 而通過。
  #    要測隔離就用 poison stub，不要用「不設」。
  $seamMap = @{
    'SUPER_MODE_CODEX_CMD'      = $poisonCodex
    'SUPER_MODE_CODEX_CMD_EXEC' = $poisonCodex
  }
  $seamMap[$SeamVar] = $fakeCodex
  foreach ($k in $seamMap.Keys) { Set-Item -LiteralPath ("Env:" + $k) -Value $seamMap[$k] }

  $env:FAKE_OUT_FILE = $outFixture
  $env:FAKE_ERR_FILE = $errFixture
  $env:FAKE_EXIT = "$FakeExit"
  $env:FAKE_TRACE = $trace
  $env:XC_WARN = $Warn; $env:XC_EAP = $Eap; $env:XC_NATIVE = $Native
  $env:XC_TARGET = $Target
  $env:XC_THROW = $(if ($DownstreamThrow) { "1" } else { "" })
  $env:XC_ARGS = (($Params.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`n")

  $oldHome = $env:USERPROFILE
  $oldTemp = $env:TEMP; $oldTmp = $env:TMP
  $env:USERPROFILE = $fakeHome
  if ($BreakTemp) {
    # TEMP 指向一個**檔案** ⇒ Join-Path 之後的暫存簡報寫入必定失敗。
    $badTemp = Join-Path $root "temp-is-a-file"
    if (-not (Test-Path -LiteralPath $badTemp)) { Set-Content -LiteralPath $badTemp -Value "x" -Encoding ascii }
    $env:TEMP = $badTemp; $env:TMP = $badTemp
  }
  $oldPath = $env:PATH
  $childExe = $Shell
  if ($BreakPath) {
    $childExe = (Get-Command $Shell -CommandType Application | Select-Object -First 1).Source   # 改 PATH 前先解析
    $env:SUPER_MODE_NODE = (Get-Command node -CommandType Application | Select-Object -First 1).Source
    $emptyDir = Join-Path $root "empty-path"
    New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null
    $env:PATH = $emptyDir
  }
  try {
    $pr = Start-Process -FilePath $childExe -ArgumentList @('-NoProfile', '-File', $wrapper) `
      -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    if (-not $pr.WaitForExit($CHILD_TIMEOUT_MS)) {
      try { $pr.Kill() } catch {}
      return @{ Code = -999; Out = ""; Err = "TIMEOUT"; Ran = -1 }
    }
    $traceTxt = Read-Utf8 $trace
    $ranLines = @(($traceTxt -split "`r?`n") | Where-Object { $_ -match 'RAN' })
    $poisonLines = @(($traceTxt -split "`r?`n") | Where-Object { $_ -match 'POISON' })
    return @{ Code = $pr.ExitCode; Out = (Read-Utf8 $o); Err = (Read-Utf8 $e);
      Ran = $ranLines.Count; Poison = $poisonLines.Count }
  }
  finally {
    $env:USERPROFILE = $oldHome
    $env:TEMP = $oldTemp; $env:TMP = $oldTmp
    $env:PATH = $oldPath
    if ($BreakPath) { Remove-Item -LiteralPath Env:SUPER_MODE_NODE -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $fakeLogDir -PathType Container) {
      Get-ChildItem -LiteralPath $fakeLogDir -File -Force -ErrorAction SilentlyContinue |
        ForEach-Object { try { $_.IsReadOnly = $false } catch {} }
    }
  }
}

$QUOTA = 'CONSULT_UNAVAILABLE_QUOTA'
$consultArgs = @{ Dir = $repo; PromptFile = $brief; NoCredential = '__SWITCH__' }
$execArgs = @{ Dir = $repo; PromptFile = $brief }

# preference profile 矩陣。WinPS 5.1 沒有 native preference → 只跑 2²，並標 N/A。
$profiles = @()
foreach ($w in @('Continue', 'Stop')) {
  foreach ($ea in @('Continue', 'Stop')) {
    if ($Shell -eq 'pwsh') {
      foreach ($nv in @('false', 'true')) {
        $profiles += @{ Warn = $w; Eap = $ea; Native = $nv; Tag = "W=$w/E=$ea/N=$nv" }
      }
    }
    else {
      $profiles += @{ Warn = $w; Eap = $ea; Native = ''; Tag = "W=$w/E=$ea/N=n-a" }
    }
  }
}

try {
  Write-Output ("§0 attestation：runner host = " + $PSVersionTable.PSVersion +
    " / 受測 child host = " + $Shell + " / profile 數 = " + $profiles.Count)
  # child 真正的 host 版本要由 child 自己回報，不能拿 runner 的版本充數。
  $hostProbe = Join-Path $root "hostprobe.ps1"
  [System.IO.File]::WriteAllText($hostProbe, '$PSVersionTable.PSVersion.ToString()', (New-Object System.Text.UTF8Encoding $true))
  $hp = & $Shell -NoProfile -File $hostProbe
  Write-Output ("   child 自報版本 = " + $hp)
  Check "0a child host 版本可取得" ([string]::IsNullOrWhiteSpace($hp) -eq $false) "child 沒回報版本"
  if ($Shell -eq 'powershell') {
    Check "0b -Shell powershell 必須真的是 5.x" ($hp -like '5.*') "child 自報 $hp"
  }
  else {
    Check "0b -Shell pwsh 必須真的是 7+" ($hp -like '7.*') "child 自報 $hp"
  }

  # ═══ §1 preference 矩陣 × 兩條 transport 路徑 ═══════════════════════════
  foreach ($pf in $profiles) {
    $t = $pf.Tag
    # (a) 疑似配額：訊息在 **stderr**（真 codex 的致命錯誤走 stderr，實測 2026-08-13 事故如此）
    $r = Invoke-Sut -Target $consult -Params $consultArgs -Warn $pf.Warn -Eap $pf.Eap -Native $pf.Native `
      -StdoutText "" -StderrText "ERROR: usage limit reached" -FakeExit 7
    Check "1a[$t] 接縫生效且 stub 恰跑一次" ($r.Ran -eq 1) ("Ran=" + $r.Ran)
    Check "1b[$t] 配額路徑 → 精確 exit 42（不是 1）" ($r.Code -eq 42) ("exit=" + $r.Code + " err=" + $r.Err)
    Check "1c[$t] 哨兵在 stderr" ($r.Err -match $QUOTA) ("err=" + $r.Err)
    Check "1d[$t] 哨兵不得污染 stdout" (-not ($r.Out -match $QUOTA)) ("out=" + $r.Out)
    Check "1e[$t] 不得洩漏 native 例外文字" (-not ($r.Err -match 'NativeCommandExitException|NativeCommandError')) ("err=" + $r.Err)

    # (b) 一般失敗 → 原樣傳回 codex 的退出碼
    $r = Invoke-Sut -Target $consult -Params $consultArgs -Warn $pf.Warn -Eap $pf.Eap -Native $pf.Native `
      -StdoutText "some answer" -StderrText "plain failure, nothing special" -FakeExit 7
    Check "1f[$t] 一般失敗 → 原樣 exit 7" ($r.Code -eq 7) ("exit=" + $r.Code + " err=" + $r.Err)
    Check "1g[$t] 一般失敗不得產生配額哨兵" (-not (($r.Out + $r.Err) -match $QUOTA)) ("err=" + $r.Err)
  }

  # ═══ §2 分類精度（preference 無關，只跑預設 profile）══════════════════════
  Write-Output "§2 分類精度"
  # 第二個 rc：只用 7 的話，產品被改成寫死 `exit 7` 仍會全綠。
  $r = Invoke-Sut -Target $consult -Params $consultArgs -StdoutText "ans" -StderrText "plain failure" -FakeExit 23
  Check "2a 第二個 rc 也要原樣傳回（23）" ($r.Code -eq 23) ("exit=" + $r.Code)

  # codex 自己回 42、但沒有配額訊息 → rc 仍是 42，但**不得**有哨兵。
  # 這正是 exit 42 命名空間衝突：消費端必須要求「rc42 **且** 哨兵」，不能只看 rc。
  $r = Invoke-Sut -Target $consult -Params $consultArgs -StdoutText "ans" -StderrText "plain failure" -FakeExit 42
  Check "2b codex 原生 42 → rc 42" ($r.Code -eq 42) ("exit=" + $r.Code)
  Check "2c codex 原生 42 但無配額訊息 → 不得有哨兵" (-not (($r.Out + $r.Err) -match $QUOTA)) ("err=" + $r.Err)

  # 誤陽性負例 (i)：grep 行號前綴出現在 **stdout**（codex 的回答正文）。
  $r = Invoke-Sut -Target $consult -Params $consultArgs `
    -StdoutText "docs/history/FIX-PLAN.md:401:  see line 429 here" -StderrText "plain failure" -FakeExit 7
  Check "2d stdout 的 401:/429 前綴不得觸發配額" (-not (($r.Out + $r.Err) -match $QUOTA)) ("err=" + $r.Err)

  # 誤陽性負例 (ii)：**stderr** 中段是 codex 的推理/工具軌跡（grep 行號前綴、
  # 以及我們自己原始碼裡的 CONSULT_UNAVAILABLE_QUOTA 字串），尾端才是真正的失敗原因。
  # 這是 2026-08-13 事故的真實形狀（實測 88 份逐字稿，47 份只在 stderr 命中）。
  # 這四行就是 2026-08-13 事故逐字稿的真實形狀：前三行是 codex 的推理/工具軌跡
  # （grep 行號前綴、以及它讀到我們自己原始碼裡的 QUOTA 字串），最後一行才是真正的
  # 失敗原因，而那個原因**與配額無關**。判準必須只認最後那種形狀的行。
  $noisyErr = @(
    'docs/history/FIX-PLAN-macos-2026-07-03.md:401:  3. rerun tests',
    'grep hit: "CONSULT_UNAVAILABLE_QUOTA: codex quota/auth failure"',
    'web search: CLICOLOR_FORCE',
    'ERROR: This content was flagged for possible cybersecurity risk.'
  ) -join "`n"
  $r = Invoke-Sut -Target $consult -Params $consultArgs -StdoutText "" -StderrText $noisyErr -FakeExit 7
  Check "2e stderr 軌跡雜訊不得誤判成配額" (-not ($r.Err -match $QUOTA)) ("err=" + $r.Err)
  Check "2e2 但仍要原樣傳回退出碼" ($r.Code -eq 7) ("exit=" + $r.Code)
  Check "2e3 要附一句「有字樣但未據此判定」的提示" ($r.Err -match '未據此判定') ("err=" + $r.Err)

  # tier 1 的另一個關鍵字：確認判準不是只認得 'usage limit' 這一句。
  $r = Invoke-Sut -Target $consult -Params $consultArgs `
    -StdoutText "" -StderrText "ERROR: 429 Too Many Requests" -FakeExit 7
  Check "2f 錯誤行上的 429 → 42 + 哨兵" (($r.Code -eq 42) -and ($r.Err -match $QUOTA)) `
    ("exit=" + $r.Code + " err=" + $r.Err)

  # API spend-limit 文案：Codex CLI 0.177.4 的 codex-rs/protocol/src/error.rs
  # （APISpendLimitExceeded）是 "Your API {key|project|organization} has reached its spend limit."，
  # 三種 scope 都不含 usage limit／quota／429，要靠 spend limit 這個詞命中。
  foreach ($scope in @('key', 'project', 'organization')) {
    $r = Invoke-Sut -Target $consult -Params $consultArgs `
      -StdoutText "" -StderrText ("ERROR: Your API " + $scope + " has reached its spend limit.") -FakeExit 7
    Check ("2h[" + $scope + "] 錯誤行上的 spend limit → 42 + 哨兵") (($r.Code -eq 42) -and ($r.Err -match $QUOTA)) `
      ("exit=" + $r.Code + " err=" + $r.Err)
  }
  # 同一句不在錯誤行上 → 只提示、不判定（與 2e 同一條規則）。
  $spendNote = @(
    'note: Your API key has reached its spend limit.',
    'ERROR: plain failure'
  ) -join "`n"
  $r = Invoke-Sut -Target $consult -Params $consultArgs -StdoutText "" -StderrText $spendNote -FakeExit 7
  Check "2i 非錯誤行的 spend limit 不得判成配額" (-not ($r.Err -match $QUOTA)) ("err=" + $r.Err)
  Check "2i2 仍要原樣傳回退出碼" ($r.Code -eq 7) ("exit=" + $r.Code)
  Check "2i3 要附一句「有字樣但未據此判定」的提示" ($r.Err -match '未據此判定') ("err=" + $r.Err)

  # workspace 額度文案：Codex CLI 0.177.4 的 codex-rs/protocol/src/error.rs
  # （UsageLimitReachedError 的 Display）在 workspace 的 credits 用完或 spend cap 到頂時
  # 印下面四句，不是 "You've hit your usage limit" 那一組，四句都不含 usage limit／quota／429。
  # 靠 out of credits、spend cap 這兩個詞命中。
  $workspaceMsgs = @(
    'Your workspace is out of credits. Add credits to continue.',
    'Your workspace is out of credits. Ask your workspace owner to refill in order to continue.',
    'You hit your spend cap set in your workspace. Increase your spend cap to continue.',
    'You hit your spend cap set by the owner of your workspace. Ask an owner to increase your spend cap to continue.'
  )
  for ($i = 0; $i -lt $workspaceMsgs.Count; $i++) {
    $r = Invoke-Sut -Target $consult -Params $consultArgs `
      -StdoutText "" -StderrText ("ERROR: " + $workspaceMsgs[$i]) -FakeExit 7
    Check ("2j[" + ($i + 1) + "] 錯誤行上的 workspace 額度文案 → 42 + 哨兵") (($r.Code -eq 42) -and ($r.Err -match $QUOTA)) `
      ("exit=" + $r.Code + " err=" + $r.Err)
  }
  # 兩個詞都不在錯誤行上 → 只提示、不判定。
  $workspaceNote = @(
    'note: Your workspace is out of credits. Add credits to continue.',
    'note: You hit your spend cap set in your workspace.',
    'ERROR: plain failure'
  ) -join "`n"
  $r = Invoke-Sut -Target $consult -Params $consultArgs -StdoutText "" -StderrText $workspaceNote -FakeExit 7
  Check "2k 非錯誤行的 workspace 額度文案不得判成配額" (-not ($r.Err -match $QUOTA)) ("err=" + $r.Err)
  Check "2k2 仍要原樣傳回退出碼" ($r.Code -eq 7) ("exit=" + $r.Code)
  Check "2k3 要附一句「有字樣但未據此判定」的提示" ($r.Err -match '未據此判定') ("err=" + $r.Err)

  # 尾端視窗：配額字樣出現在**很早**的地方、後面被大量軌跡蓋過 → 不得判定。
  # （真的額度用盡時，錯誤一定在最後才印出來。）
  $buried = (@('ERROR: usage limit reached') + (1..60 | ForEach-Object { "trace line $_" })) -join "`n"
  $r = Invoke-Sut -Target $consult -Params $consultArgs -StdoutText "" -StderrText $buried -FakeExit 7
  Check "2g 尾端視窗之外的配額字樣不得判定" (-not ($r.Err -match $QUOTA)) ("err=" + $r.Err)

  # ═══ §3 codex-exec：專屬接縫 ＋ 同一組 transport 保證 ══════════════════════
  Write-Output "§3 codex-exec"
  # 隔離測試：consult 的變數指向正常 fake、exec 的變數指向 poison。
  # exec 若正確地只讀自己的變數 → 會跑到 poison（rc 99、trace 有 POISON、沒有 RAN）。
  # exec 若誤讀了 consult 的變數 → 會跑到 fake（trace 有 RAN）。
  # 兩種情況都**不會**碰到真 codex —— 這正是舊版 3a 的致命缺陷。
  $r = Invoke-Sut -Target $execSut -Params $execArgs -SeamVar 'SUPER_MODE_CODEX_CMD' `
    -StdoutText "" -StderrText "" -FakeExit 0
  Check "3a-1 exec 不得採用 consult 的接縫變數" ($r.Ran -eq 0) `
    ("Ran=" + $r.Ran + " —— exec 竟然吃了 SUPER_MODE_CODEX_CMD")
  Check "3a-2 exec 必須採用自己的接縫變數（跑到 poison）" ($r.Poison -ge 1) `
    ("Poison=" + $r.Poison + " —— exec 兩個變數都沒讀，很可能 fallback 到真 codex")
  Check "3a-3 poison 的退出碼要原樣傳回（99）" ($r.Code -eq 99) ("exit=" + $r.Code)

  foreach ($pf in $profiles) {
    $t = $pf.Tag
    $r = Invoke-Sut -Target $execSut -Params $execArgs -SeamVar 'SUPER_MODE_CODEX_CMD_EXEC' `
      -Warn $pf.Warn -Eap $pf.Eap -Native $pf.Native `
      -StdoutText "worker output" -StderrText "worker failed" -FakeExit 7
    Check "3b[$t] exec 接縫生效且恰跑一次" ($r.Ran -eq 1) ("Ran=" + $r.Ran + " err=" + $r.Err)
    Check "3c[$t] exec 失敗 → 原樣 exit 7" ($r.Code -eq 7) ("exit=" + $r.Code + " err=" + $r.Err)
    Check "3d[$t] exec 不得洩漏 native 例外文字" (-not ($r.Err -match 'NativeCommandExitException|NativeCommandError')) ("err=" + $r.Err)
  }

  # ═══ §8 失敗訊息的內容（2026-12-22）════════════════════════════════════════
  Write-Output "§8 失敗訊息：配額建議分模式、一般失敗附 codex 的錯誤行"
  # 旗標與憑證是全機共用的單一檔：討論模式（-NoCredential）不得叫人關超級模式。
  $r = Invoke-Sut -Target $consult -Params $consultArgs -StdoutText "" -StderrText "ERROR: usage limit reached" -FakeExit 1
  Check "8a 討論模式的配額訊息不提 -Off" (($r.Err -match $QUOTA) -and ($r.Err -notmatch '-Off')) ("err=" + $r.Err)
  Check "8b 討論模式改寫成以純 Claude 結論交付" ($r.Err -match '本輪以純 Claude 結論交付') ("err=" + $r.Err)
  $r = Invoke-Sut -Target $consult -Params $execArgs -StdoutText "" -StderrText "ERROR: usage limit reached" -FakeExit 1
  Check "8c 非討論模式的 -Off 限本 session 開的、先保全逐字稿" `
    (($r.Code -eq 42) -and ($r.Err -match '本 session 開的') -and ($r.Err -match '保全逐字稿') -and ($r.Err -match '-Off')) ("exit=" + $r.Code + " err=" + $r.Err)

  $banner = "OpenAI Codex v0.179.0`n--------`n"
  $capacity = 'ERROR: Selected model is at capacity. Please try a different model.'
  # 真實形狀：前面多行 Reconnecting，最後一條才是原因，後面還有 tokens used 與數字行。
  $capErr = $banner + "ERROR: Reconnecting... 1/5`nERROR: Reconnecting... 5/5`n$capacity`ntokens used`n21,082`n"
  # codex 讀 stdin 時第一行固定是 Reading prompt…與棄用警告（0.180.0 實測）；橫幅前就失敗時，要跳過它們才附得到真正原因。
  $missing = "Reading prompt from stdin...`nWarning: -c/--config for memories.use_memories is deprecated. Use --read-memories or --no-read-memories.`n'`"C:\npm\codex.cmd`"' is not recognized as an internal or external command,`noperable program or batch file.`n"
  $tokenErr = $banner + "ERROR: Your access token could not be refreshed because you have since logged out or signed in to another account. Please sign in again.`n"
  $longErr = $banner + "ERROR: A" + [char]27 + [char]7 + "B" + ("x" * 400) + "TAIL`n"
  # 小寫 error: 是 worker 跑的工具印的，不是 codex 的錯誤行。
  $noErr = $banner + "error: pathspec 'x' did not match any file(s)`nsome reasoning trace: ERROR: not at line start`ntokens used`n21,082`n"
  # 尾 40 行以外的 ERROR 是早先的事，不能當成這次失敗的原因。
  $oldErr = $banner + "ERROR: old line`n" + ((1..45 | ForEach-Object { "trace line $_" }) -join "`n")
  foreach ($t in @(@('consult', $consult, $consultArgs, 'SUPER_MODE_CODEX_CMD'), @('exec', $execSut, $execArgs, 'SUPER_MODE_CODEX_CMD_EXEC'))) {
    $n = $t[0]
    $go = { param($e) Invoke-Sut -Target $t[1] -Params $t[2] -SeamVar $t[3] -StdoutText "" -StderrText $e -FakeExit 1 }
    $r = & $go $capErr
    Check "8d[$n] 附上最後一條 ERROR 原文" ($r.Err.Contains('codex 最後的錯誤行（原文）：' + $capacity)) ("err=" + $r.Err)
    Check "8e[$n] 不附 Reconnecting 與 tokens used" ($r.Err -notmatch 'Reconnecting|tokens used|21,082') ("err=" + $r.Err)
    Check "8f[$n] 退出碼不變、沒有配額哨兵" (($r.Code -eq 1) -and ($r.Err -notmatch $QUOTA)) ("exit=" + $r.Code + " err=" + $r.Err)
    $r = & $go $missing
    Check "8g[$n] codex 沒啟動時附 stderr 第一行" ($r.Err -match '第一行（原文）：.*is not recognized') ("err=" + $r.Err)
    # 真實案例重跑一次就成功：歸入 42 會變成停止重試。
    $r = & $go $tokenErr
    Check "8h[$n] access token 失效只附原文、不判 42" (($r.Code -eq 1) -and ($r.Err -match 'access token could not be refreshed') -and ($r.Err -notmatch $QUOTA)) ("exit=" + $r.Code + " err=" + $r.Err)
    $r = & $go $longErr
    Check "8i[$n] 去控制字元、截長" (($r.Err -match 'ERROR: A  Bx{100}') -and ($r.Err -notmatch 'x{300}|TAIL')) ("err=" + $r.Err)
    $r = & $go $noErr
    Check "8j[$n] 啟動過但沒有 ERROR 行時不亂附" (($r.Err -match 'codex exited \[1\]') -and ($r.Err -notmatch '原文|tokens used|21,082')) ("err=" + $r.Err)
    $r = & $go $oldErr
    Check "8k[$n] 尾 40 行以外的 ERROR 行不附" (($r.Err -match 'codex exited \[1\]') -and ($r.Err -notmatch '原文')) ("err=" + $r.Err)
  }

  # ═══ §5 逐字稿故障注入（P0-7）════════════════════════════════════════════
  # 這一節存在的理由很具體：mutant C（pipeline 內把 log 寫入改回 -ErrorAction Stop）
  # 在沒有本節時 **94/0 全綠** —— 也就是「log 壞掉仍要 drain 完才抓 rc」這條規則
  # 原本沒有任何守衛。2026-08-19 實測確認。
  Write-Output "§5 逐字稿故障注入"
  $tokenPath = Join-Path $fakeHome ".claude\.super-mode-consult-ok"

  # 5a：codex 成功，但逐字稿跑到一半壞掉 → 不得回報成功、不得鑄證，精確 exit 46。
  Remove-Item -LiteralPath $tokenPath -Force -ErrorAction SilentlyContinue
  $okArgs = @{ Dir = $repo; PromptFile = $brief }      # 刻意**不帶** -NoCredential，才驗得到鑄證與否
  $r = Invoke-Sut -Target $consult -Params $okArgs -LockLog `
    -StdoutText ("ALLOW: 可以做`\n" + ("x" * 80)) -StderrText "" -FakeExit 0
  Check "5a-1 log 中途壞掉 → 精確 exit 46" ($r.Code -eq 46) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "5a-2 有 TRANSCRIPT_FAILED 哨兵" ($r.Err -match 'CONSULT_TRANSCRIPT_FAILED') ("err=" + $r.Err)
  Check "5a-3 不得鑄造憑證" (-not (Test-Path -LiteralPath $tokenPath)) "憑證竟然被寫出來了"
  Check "5a-4 不得印出成功訊息" (-not ($r.Out -match 'consult OK')) ("out=" + $r.Out)

  # 5b：codex 失敗 + log 壞掉 → **退出碼仍須原樣傳回**（這正是 mutant C 會破的那條）。
  $r = Invoke-Sut -Target $consult -Params $consultArgs -LockLog `
    -StdoutText "partial answer" -StderrText "plain failure" -FakeExit 7
  Check "5b-1 log 壞掉不得吃掉退出碼（仍是 7，不是 1）" ($r.Code -eq 7) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "5b-2 訊息要附上逐字稿不完整的診斷" ($r.Err -match '逐字稿不完整') ("err=" + $r.Err)

  # 5c：log 壞掉時**分類結果不得改變** —— 這是 P0-2 的驗收標準本身。
  #     判準吃的是記憶體裡的 stderr，不是磁碟上的 log。
  $r = Invoke-Sut -Target $consult -Params $consultArgs -LockLog `
    -StdoutText "" -StderrText "ERROR: usage limit reached" -FakeExit 7
  Check "5c-1 log 壞掉但配額分類不受影響 → 仍是 42" ($r.Code -eq 42) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "5c-2 哨兵仍在 stderr" ($r.Err -match $QUOTA) ("err=" + $r.Err)

  # 5d：連 log 都建不出來（logdir 位置是個檔案）→ 在呼叫 codex **之前**就停。
  $r = Invoke-Sut -Target $consult -Params $consultArgs -BreakLogDir `
    -StdoutText "x" -StderrText "" -FakeExit 0
  Check "5d-1 preflight 失敗 → 精確 exit 46" ($r.Code -eq 46) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "5d-2 有 TRANSCRIPT_UNAVAILABLE 哨兵" ($r.Err -match 'CONSULT_TRANSCRIPT_UNAVAILABLE') ("err=" + $r.Err)
  Check "5d-3 codex 根本不該被呼叫" ($r.Ran -eq 0) ("Ran=" + $r.Ran)

  # ═══ §6 新 preflight 的兩條路（2026-08-19 補）════════════════════════════
  # 這兩條走的是**新程式碼**：logdir `New-Item` 失敗、暫存簡報寫入失敗。
  # §5d 碰不到它們（那條讓 Test-Path 為真而跳過 New-Item）。
  Write-Output "§6 preflight：logdir 建不出來 / 暫存簡報寫不出去"

  $r = Invoke-Sut -Target $consult -Params $consultArgs -BreakClaudeRoot `
    -StdoutText "x" -StderrText "" -FakeExit 0
  Check "6a logdir 建不出來 → 精確 exit 46" ($r.Code -eq 46) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "6b 有 TRANSCRIPT_UNAVAILABLE 哨兵" ($r.Err -match 'CONSULT_TRANSCRIPT_UNAVAILABLE') ("err=" + $r.Err)
  Check "6c codex 根本不該被呼叫" ($r.Ran -eq 0) ("Ran=" + $r.Ran)

  $r = Invoke-Sut -Target $consult -Params $consultArgs -BreakTemp `
    -StdoutText "x" -StderrText "" -FakeExit 0
  Check "6d 暫存簡報寫不出去 → 精確 exit 46" ($r.Code -eq 46) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "6e 有 TRANSCRIPT_UNAVAILABLE 哨兵" ($r.Err -match 'CONSULT_TRANSCRIPT_UNAVAILABLE') ("err=" + $r.Err)
  Check "6f codex 根本不該被呼叫" ($r.Ran -eq 0) ("Ran=" + $r.Ran)

  # ═══ §7 cmd.exe 啟動失敗（2026-11-01）═══════════════════════════════════════
  # `& cmd.exe` 找不到是語句終止錯誤，舊版會跳過 127 守衛、落到 `exit $null` ＝ exit 0。
  Write-Output "§7 cmd.exe 啟動失敗 ⇒ 127，不得假成功"
  # §6 的 -BreakClaudeRoot 把 ~/.claude 留成檔案，這裡要走到 native 那一步，先還原。
  Remove-Item -LiteralPath (Join-Path $fakeHome ".claude") -Recurse -Force
  New-Item -ItemType Directory -Path (Join-Path $fakeHome ".claude") -Force | Out-Null
  $r = Invoke-Sut -Target $consult -Params $consultArgs -BreakPath -StdoutText "x" -StderrText "" -FakeExit 0
  Check "7a consult 精確 exit 127" ($r.Code -eq 127) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "7b consult 有 NATIVE_UNAVAILABLE 哨兵" ($r.Err -match 'CONSULT_NATIVE_UNAVAILABLE') ("err=" + $r.Err)
  Check "7c codex 根本不該被呼叫" ($r.Ran -eq 0) ("Ran=" + $r.Ran)
  $r = Invoke-Sut -Target $execSut -Params $execArgs -SeamVar 'SUPER_MODE_CODEX_CMD_EXEC' -BreakPath -StdoutText "x" -StderrText "" -FakeExit 0
  Check "7d exec 精確 exit 127" ($r.Code -eq 127) ("exit=" + $r.Code + " err=" + $r.Err)
  Check "7e exec 有 NATIVE_UNAVAILABLE 哨兵" ($r.Err -match 'EXEC_NATIVE_UNAVAILABLE') ("err=" + $r.Err)
  Check "7f codex 根本不該被呼叫" ($r.Ran -eq 0) ("Ran=" + $r.Ran)
  # catch 只接「找不到 cmd.exe」：native 已在跑時，呼叫端下游丟的例外要照舊傳回呼叫端，不能報成沒啟動。
  foreach ($pair in @(@('g', $consult, 'CONSULT', $consultArgs, 'SUPER_MODE_CODEX_CMD'), @('h', $execSut, 'EXEC', $execArgs, 'SUPER_MODE_CODEX_CMD_EXEC'))) {
    $r = Invoke-Sut -Target $pair[1] -Params $pair[3] -SeamVar $pair[4] -DownstreamThrow -StdoutText "line1`nline2`n" -StderrText "" -FakeExit 0
    Check ("7" + $pair[0] + " 下游例外傳回呼叫端") ($r.Out -match 'DOWNSTREAM-CAUGHT') ("out=" + $r.Out + " err=" + $r.Err)
    Check ("7" + $pair[0] + "2 不報成 native 沒啟動") ($r.Err -notmatch ($pair[2] + '_NATIVE_UNAVAILABLE')) ("err=" + $r.Err)
  }

  # ═══ §4 靜態守衛（AST）══════════════════════════════════════════════════
  # 規則：這兩支 process wrapper **不得使用 PowerShell 的 warning stream**。
  # ⚠️ 名稱刻意叫「靜態可解析」：AST 抓不到 `& $cmd` 這種動態命令名，也抓不到
  #    $PSCmdlet.WriteWarning()。別把本節全綠讀成「完全不可能用到 warning stream」。
  Write-Output "§4 靜態守衛：禁止靜態可解析的 Write-Warning"
  foreach ($n in @('codex-consult.ps1', 'codex-exec.ps1')) {
    $p = Join-Path $scriptsDir $n
    Check "4-$n 檔案存在" (Test-Path -LiteralPath $p) "找不到 $p"
    $perr = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$perr)
    # parse error 一律視為失敗：解析不了就等於守衛沒有生效，不能當成通過。
    Check "4-$n 無 parse error" (($null -eq $perr) -or ($perr.Count -eq 0)) `
      ("parse errors=" + $(if ($perr) { $perr.Count } else { 0 }))
    $hits = @()
    if ($ast) {
      # $true = 遞迴掃 nested AST（scriptblock、function、pipeline 內都要掃到）
      $cmds = $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] }, $true)
      foreach ($c in $cmds) {
        $nm = $c.GetCommandName()
        if (-not $nm) { continue }                       # 動態命令名 → AST 無能為力
        $leaf = ($nm -split '\\')[-1]                    # 模組限定名取最後一節
        if ($leaf -ieq 'Write-Warning') { $hits += ("L" + $c.Extent.StartLineNumber) }
      }
    }
    Check "4-$n 無 Write-Warning（0 處）" ($hits.Count -eq 0) `
      ("命中 " + $hits.Count + " 處 (" + ($hits -join ',') + ")；改用 [Console]::Error.WriteLine")
  }
  # 案數守衛：只證明「沒少跑案」，**不證明案子有牙齒**（刪 stimulus 留 assertion 的 mutant 案數不變）。
  # 公式：§2 固定 2 案 + §1 每 profile 7 案 + §2 4 案 + §3a 1 案 + §3 每 profile 3 案 + §4 6 案 + §7 10 案
  #       + §2 的 spend limit 6 案（2h 三種 scope、2i／2i2／2i3）
  #       + §2 的 workspace 額度文案 7 案（2j 四句、2k／2k2／2k3）＋ §8 的 19 案（8a–8c、8d–8k × 兩支腳本）。
  $expected = 79 + 10 * $profiles.Count   # §8 的 19 + 13 原有 + §5 的 11 + §2 新增的 4（2e2/2e3/2f/2g）+ §7 的 10 + spend limit 的 6 + workspace 額度文案的 7
  $ran = $script:pass + $script:fail
  Check "案數守衛：實跑 $expected 案" ($ran -eq $expected) ("實跑=" + $ran + " 期望=" + $expected)
}
finally {
  foreach ($v in @('SUPER_MODE_CODEX_CMD', 'SUPER_MODE_CODEX_CMD_EXEC', 'FAKE_OUT_FILE', 'FAKE_ERR_FILE',
      'FAKE_EXIT', 'FAKE_TRACE', 'FAKE_LOGDIR', 'FAKE_LOCK_LOG', 'SUPER_MODE_NODE', 'XC_THROW', 'XC_WARN', 'XC_EAP', 'XC_NATIVE', 'XC_TARGET', 'XC_ARGS')) {
    Remove-Item -LiteralPath ("Env:" + $v) -ErrorAction SilentlyContinue
  }
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ""
Write-Output ("exit-code-contract [$Shell]: pass=" + $script:pass + " fail=" + $script:fail + " xfail=" + $script:xfail)
if ($script:fail -gt 0) {
  Write-Output ("failed: " + ($script:failed -join ', '))
  exit 1
}
exit 0
