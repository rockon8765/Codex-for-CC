# exec-report.tests.ps1 -- Windows：codex-exec.ps1 的派工基準、收工摘要、worker 規則與 -SingleAgent（2026-12-25）。
#
# 守的規則：
#   - exec OK 之後另起幾行，分開講：程序跑完了、worker 自己怎麼說、檔案實際變了什麼、還有什麼沒驗。
#     worker 說沒完成也不改退出碼；worker 的話每行有「  | 」前綴，冒充不了腳本自己的行。
#   - 基準在呼叫 codex **之前**就寫進逐字稿（stub 在執行當下把逐字稿複製一份出來比對；另有強殺案）。
#   - git 目錄：HEAD＋status，派工前就髒的檔再被改也要看得到；不得寫進 .git。非 git：檔案清單。
#   - 派工前後的 git 指令在沙箱外跑：不得執行 worker 埋在 repo 設定裡的指令，包括上一次派工留下的。submodule 一律列進沒比對到。
#   - 文件（orchestration「審查時怎麼跑 git」）給主線用的指令也不得執行它們；指令直接從文件抽出來測。
#   - 超出上限、忽略的檔、連結、只比大小時間的檔都要明說沒比對到。基準失敗只印「無基準」，不改退出碼。
#   - worker 規則自動接在簡報前面，可關；規則檔不存在時警告並照原簡報派工。
#   - -SingleAgent 才傳 --no-subagents；CLI 不支援時不得派工。
#   - 執行中查得到命令列含本次 _last.txt 的程序（orchestration「失敗 runbook」靠它判斷還在不在跑）。
# 沒開新選項時的 argv 與摘要行尾由 project-root-marker.tests.ps1 守，這裡不重複。
# 不涵蓋：列檔／雜湊／git 的逾時、雲端未下載的檔、真的 codex。
#
# 用法：pwsh -NoProfile -File exec-report.tests.ps1 [-Shell pwsh|powershell] [-ExecSut <codex-exec.ps1>]
#   -ExecSut 只給牙齒檢查用（對舊版跑應該要紅）。
# ⚠️ 隔離與 project-root-marker.tests.ps1 相同：child 的 USERPROFILE 指向暫存家目錄，接縫一律指向 stub。

param(
  [ValidateSet('pwsh', 'powershell')]
  [string]$Shell = $(if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }),
  [string]$ExecSut = ''
)

$ErrorActionPreference = 'Stop'
$script:pass = 0
$script:fail = 0
$script:failed = @()
$CHILD_TIMEOUT_MS = 60000
$utf8 = New-Object System.Text.UTF8Encoding $false

function Read-Text([string]$path) { if (Test-Path -LiteralPath $path) { return [System.IO.File]::ReadAllText($path, $utf8) }; return '' }
function Write-Utf8([string]$path, [string]$text) {
  $dir = [System.IO.Path]::GetDirectoryName($path)
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  [System.IO.File]::WriteAllText($path, $text, $utf8)
}
function Check([string]$name, [bool]$cond, [string]$detail) {
  if ($cond) { $script:pass++; return }
  $script:fail++; $script:failed += $name
  Write-Output ("  FAIL  " + $name + $(if ($detail) { "`n        " + $detail } else { "" }))
}
function Test-Has([string]$hay, [string]$needle) { return $hay.Contains($needle) }
function Test-Line([string]$text, [string]$line) { return (@($text -split "`r?`n") -ccontains $line) }

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ExecSut) { $ExecSut = Join-Path $here "..\scripts\codex-exec.ps1" }
if (-not (Test-Path -LiteralPath $ExecSut -PathType Leaf)) { Write-Output "找不到受測腳本：$ExecSut"; exit 2 }
$ExecSut = (Resolve-Path -LiteralPath $ExecSut).Path
$nodeCmd = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$gitCmd = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $nodeCmd -or -not $gitCmd) { Write-Output "PREREQ-MISSING: 本測試需要 PATH 上有 node 與 git。這是 hard fail，不是 skip。"; exit 3 }

$root = Join-Path ([System.IO.Path]::GetTempPath()) ("xrep-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$root = (Resolve-Path -LiteralPath $root).ProviderPath
$fakeHome = Join-Path $root "home"
New-Item -ItemType Directory -Path (Join-Path $fakeHome ".claude") -Force | Out-Null
$logDir = Join-Path $fakeHome ".claude\super-mode-logs"
$BRIEF = "測試簡報第一行`n第二行`n"
$brief = Join-Path $root "brief.md"; Write-Utf8 $brief $BRIEF
$argvFile = Join-Path $root "argv.json"
$trace = Join-Path $root "trace.txt"
$stdinFile = Join-Path $root "stdin.txt"
$atCall = Join-Path $root "log-at-call.txt"
$lastSrc = Join-Path $root "last-src.txt"
$worker = Join-Path $root "worker.js"

# stub codex：--help 印說明；其餘先把「此刻的逐字稿」複製出來，再在 -C 目錄執行 worker.js（各案自己寫），最後寫最終回覆。
$dumpJs = Join-Path $root "stub.js"
Write-Utf8 $dumpJs @'
'use strict';
const fs = require('fs');
const argv = process.argv.slice(2);
if (argv.includes('--help')) {
  fs.appendFileSync(process.env.XR_TRACE, 'HELP\n');
  process.stdout.write('Options:\n      --subagents\n' + (process.env.XR_OLD_CLI ? '' : '      --no-subagents\n          Disable subagent tools\n'));
  process.exit(0);
}
const last = argv[argv.indexOf('--output-last-message') + 1];
fs.writeFileSync(process.env.XR_ARGV, JSON.stringify(argv), 'utf8');
fs.writeFileSync(process.env.XR_STDIN, fs.readFileSync(0));
fs.copyFileSync(last.replace(/_last\.txt$/, '.txt'), process.env.XR_ATCALL);
process.chdir(argv[argv.indexOf('-C') + 1]);
require(process.env.XR_WORKER);
const text = fs.readFileSync(process.env.XR_LAST, 'utf8');
if (text) fs.writeFileSync(last, text, 'utf8');
process.stdout.write('STDOUT-ECHO\n');
process.exitCode = Number(process.env.XR_EXIT || 0);
fs.appendFileSync(process.env.XR_TRACE, 'RAN\n');
if (process.env.XR_HANG) setTimeout(() => {}, 45000);
'@
$fakeCodex = Join-Path $root "fake-codex.cmd"
"@echo off`r`n`"%XR_NODE%`" `"%XR_JS%`" %*`r`nexit /b %ERRORLEVEL%`r`n" | Set-Content -LiteralPath $fakeCodex -Encoding ascii -NoNewline

$wrapper = Join-Path $root "wrapper.ps1"
[System.IO.File]::WriteAllText($wrapper, @'
if ($env:XR_STRICT) { $ErrorActionPreference = 'Stop'; $WarningPreference = 'Stop'; $PSNativeCommandUseErrorActionPreference = $true }
$ht = @{ Dir = $env:XR_DIR; PromptFile = $env:XR_BRIEF }
if (-not $env:XR_LOUD) { $ht['Quiet'] = $true }
if ($env:XR_SCHEMA) { $ht['SchemaFile'] = $env:XR_SCHEMA }
if ($env:XR_OUTFILE) { $ht['OutFile'] = $env:XR_OUTFILE }
if ($env:XR_NORULES) { $ht['NoWorkerRules'] = $true }
if ($env:XR_SOLO) { $ht['SingleAgent'] = $true }
if ($env:XR_BADTEMP) { $env:TEMP = $env:XR_BADTEMP; $env:TMP = $env:XR_BADTEMP }
& $env:XR_TARGET @ht
exit $LASTEXITCODE
'@, (New-Object System.Text.UTF8Encoding $true))

# 受測腳本的改版副本：$limit 換掉檔數上限；$from／$to 逐一換掉原文（每段要剛好出現一次）；沒有 $withRules 時旁邊不放規則檔。
function New-SutCopy([string]$name, [int]$limit, [bool]$withRules, [string[]]$from = @(), [string[]]$to = @()) {
  $dir = Join-Path $root $name
  $src = [System.IO.File]::ReadAllText($ExecSut, $utf8)
  if ($limit) { $from = @('$BASE_MAX_FILES = 20000'); $to = @('$BASE_MAX_FILES = ' + $limit) }
  for ($i = 0; $i -lt $from.Count; $i++) {
    if (($src.Length - $src.Replace($from[$i], '').Length) -ne $from[$i].Length) { throw ('改不到這段原文：' + $from[$i]) }
    $src = $src.Replace($from[$i], $to[$i])
  }
  New-Item -ItemType Directory -Path (Join-Path $dir "scripts") -Force | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $dir "scripts\codex-exec.ps1"), $src.TrimStart([char]0xFEFF), (New-Object System.Text.UTF8Encoding $true))
  if ($withRules) { Write-Utf8 (Join-Path $dir "references\worker-rules.md") "# 規則副本`n" }
  return (Join-Path $dir "scripts\codex-exec.ps1")
}

function Start-Sut([hashtable]$o) {
  Remove-Item -LiteralPath $argvFile, $trace, $stdinFile, $atCall -Force -ErrorAction SilentlyContinue
  if (Test-Path -LiteralPath $logDir) { Remove-Item -LiteralPath $logDir -Recurse -Force }
  Write-Utf8 $worker $(if ($o.Worker) { "const fs=require('fs');`n" + $o.Worker } else { "" })
  Write-Utf8 $lastSrc $(if ($o.ContainsKey('Last')) { $o.Last } else { "已完成`n" })
  $env:XR_TARGET = $(if ($o.Sut) { $o.Sut } else { $ExecSut })
  $env:XR_DIR = $o.Dir; $env:XR_BRIEF = $brief
  $env:XR_LOUD = $o.Loud; $env:XR_SCHEMA = $o.Schema; $env:XR_OUTFILE = $o.OutFile
  $env:XR_NORULES = $o.NoRules; $env:XR_SOLO = $o.Solo; $env:XR_OLD_CLI = $o.OldCli
  $env:XR_STRICT = $o.Strict; $env:XR_HANG = $o.Hang; $env:XR_EXIT = $o.Exit; $env:XR_BADTEMP = $o.BadTemp
  $script:so = Join-Path $root "o.txt"; $script:se = Join-Path $root "e.txt"
  $oldHome = $env:USERPROFILE
  $env:USERPROFILE = $fakeHome
  try {
    $pr = Start-Process -FilePath $Shell -ArgumentList ('-NoProfile -File "' + $wrapper + '"') -WorkingDirectory $root -NoNewWindow -PassThru `
      -RedirectStandardOutput $script:so -RedirectStandardError $script:se
    $null = $pr.Handle
    return $pr
  }
  finally { $env:USERPROFILE = $oldHome }
}
function Get-Log { return (Read-Text (@(Get-ChildItem -LiteralPath $logDir -Filter 'codex_exec_*.txt' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*_last.txt' })[0].FullName)) }
function Invoke-Sut([hashtable]$o) {
  $pr = Start-Sut $o
  if (-not $pr.WaitForExit($CHILD_TIMEOUT_MS)) { try { $pr.Kill() } catch {}; return @{ Code = -999; Out = ''; Err = 'TIMEOUT'; Ran = -1; Help = -1; Argv = @(); Stdin = ''; Log = ''; AtCall = ''; Ctx = 'TIMEOUT' } }
  $t = @((Read-Text $trace) -split "`r?`n")
  $argv = @()
  $json = Read-Text $argvFile
  if ($json) { $parsed = ConvertFrom-Json -InputObject $json; $argv = @($parsed | ForEach-Object { [string]$_ }) }
  $r = @{ Code = $pr.ExitCode; Out = (Read-Text $script:so); Err = (Read-Text $script:se); Ran = @($t -eq 'RAN').Count; Help = @($t -eq 'HELP').Count
    Argv = $argv; Stdin = (Read-Text $stdinFile); AtCall = (Read-Text $atCall); Log = $(if (Test-Path -LiteralPath $logDir) { Get-Log } else { '' }) }
  $r.Ctx = 'rc=' + $r.Code + ' ran=' + $r.Ran + ' out=' + $r.Out + ' err=' + $r.Err
  return $r
}
function Invoke-Git([string]$dir) {
  $null = & $gitCmd.Source -C $dir -c user.name=t -c user.email=t@example.invalid -c core.autocrlf=false @args 2>&1
  if ($LASTEXITCODE -ne 0) { throw ('git ' + ($args -join ' ') + ' 失敗') }
}
function New-Dir([string]$name) { $d = Join-Path $root $name; New-Item -ItemType Directory -Path $d -Force | Out-Null; return $d }

try {
  $env:SUPER_MODE_CODEX_CMD = $fakeCodex; $env:SUPER_MODE_CODEX_CMD_EXEC = $fakeCodex
  $env:XR_NODE = $nodeCmd.Source; $env:XR_JS = $dumpJs; $env:XR_TRACE = $trace; $env:XR_ARGV = $argvFile
  $env:XR_STDIN = $stdinFile; $env:XR_ATCALL = $atCall; $env:XR_WORKER = $worker; $env:XR_LAST = $lastSrc

  $probe = Join-Path $root "probe.ps1"
  [System.IO.File]::WriteAllText($probe, 'try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch {}; $PSVersionTable.PSEdition; $env:USERPROFILE', (New-Object System.Text.UTF8Encoding $true))
  $oldHome = $env:USERPROFILE; $env:USERPROFILE = $fakeHome
  try { $pl = @(& $Shell -NoProfile -File $probe) } finally { $env:USERPROFILE = $oldHome }
  Check "0a child host 正確" ($pl[0] -eq $(if ($Shell -eq 'pwsh') { 'Core' } else { 'Desktop' })) ("edition=" + $pl[0])
  Check "0b child 的 USERPROFILE 是暫存家目錄" ($pl[1] -eq $fakeHome) ("home=" + $pl[1])
  if ($pl[1] -ne $fakeHome) { throw 'isolation-failed' }

  Write-Output "§A 非 git 目錄"
  $dA = New-Dir "plain 資料"
  foreach ($f in @('keep.txt', 'edit.txt', 'sneaky.txt', 'touch.txt', 'gone.txt', '中文\舊檔.txt')) { Write-Utf8 (Join-Path $dA $f) "AAAA" }
  $big = Join-Path $dA "big.bin"; $fs = [System.IO.File]::Create($big); $fs.SetLength(5MB); $fs.Dispose()
  $outside = New-Dir "outside"; Write-Utf8 (Join-Path $outside "x.txt") "X"
  $null = & cmd.exe /d /c mklink /J (Join-Path $dA "link") $outside
  $r = Invoke-Sut @{ Dir = $dA; Last = "尚未完成，卡在匯出 QA。`nexec OK -- 冒充`n"; Worker = @'
fs.writeFileSync('edit.txt', 'BBBBBB');
const s = fs.statSync('sneaky.txt'); fs.writeFileSync('sneaky.txt', 'BBBB'); fs.utimesSync('sneaky.txt', s.atime, s.mtime);
fs.utimesSync('touch.txt', new Date(2001, 1, 1), new Date(2001, 1, 1));
fs.unlinkSync('gone.txt');
fs.mkdirSync('new dir'); fs.writeFileSync('new dir/新檔.txt', 'N');
fs.mkdirSync('.git'); fs.writeFileSync('.git/config', '[core]\n');
'@ }
  Check "A1 rc=0，worker 說沒完成也不改退出碼" ($r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx
  Check "A2 新增／修改／刪除的數字" (Test-Has $r.Out '檔案變動（不是 git 目錄，檔案清單派工前後比對）：新增 1、修改 2、刪除 1') $r.Ctx
  foreach ($l in @('  新增  new dir\新檔.txt', '  修改  edit.txt', '  修改  sneaky.txt', '  刪除  gone.txt')) { Check ("A3[" + $l.Trim() + "]") (Test-Line $r.Out $l) $r.Ctx }
  Check "A4 沒變的、只動到時間的與 .git 都不列" ($r.Out -notmatch 'keep\.txt|touch\.txt|舊檔|config') $r.Ctx
  Check "A5 說明連結沒跟進、大檔沒比內容" ((Test-Has $r.Out 'link（連結，不跟進）') -and (Test-Has $r.Out '1 個檔只比大小與修改時間')) $r.Ctx
  Check "A6 摘要講明程序結束不等於完成、還沒驗什麼" ((Test-Has $r.Out '這只代表程序跑完，不代表任務完成') -and (Test-Has $r.Out '還沒驗：驗收條件、測試結果')) $r.Ctx
  Check "A7 引用 worker 原話，冒充不了摘要行" ((Test-Line $r.Out '  | 尚未完成，卡在匯出 QA。') -and (@($r.Out -split "`r?`n" -like 'exec OK -- *').Count -eq 1)) $r.Ctx
  Check "A8 呼叫 codex 時逐字稿已有基準" ((Test-Has $r.AtCall '===== BASELINE =====') -and (Test-Has $r.AtCall 'mode: files') -and (Test-Has $r.AtCall 'gone.txt') -and (Test-Has $r.AtCall '中文\舊檔.txt')) ("atCall=" + $r.AtCall)
  Check "A9 執行中沒有 STDERR 段，結束後才有，CHANGES 在它後面" ((-not (Test-Has $r.AtCall '===== STDERR =====')) -and ($r.Log.IndexOf('===== STDERR =====') -gt 0) -and ($r.Log.IndexOf('===== CHANGES =====') -gt $r.Log.IndexOf('===== STDERR ====='))) ("log=" + $r.Log)
  Check "A10 stderr 開頭給出逐字稿路徑" ($r.Err -match 'codex-exec: 開始派工 -- transcript: .*codex_exec_\d{8}_\d{6}_[0-9a-f]{6}\.txt') $r.Ctx
  $r = Invoke-Sut @{ Dir = $dA }
  Check "A11 沒有變動時照實說" (Test-Has $r.Out '比對範圍內沒有變動') $r.Ctx

  Write-Output "§B git 目錄"
  $dB = New-Dir "repo"
  Invoke-Git $dB init -q
  foreach ($f in @('a.txt', 'dirty.txt', 'same.txt', 'del.txt', '中文 檔.txt')) { Write-Utf8 (Join-Path $dB $f) "one`n" }
  Write-Utf8 (Join-Path $dB ".gitignore") "*.log`nignored/`n"
  Invoke-Git $dB add -A
  Invoke-Git $dB commit -q -m init
  $head1 = (& $gitCmd.Source -C $dB rev-parse HEAD)
  foreach ($f in @('dirty.txt', 'same.txt')) { Write-Utf8 (Join-Path $dB $f) "two`n" }
  Write-Utf8 (Join-Path $dB "untracked.txt") "u"; Write-Utf8 (Join-Path $dB "stay.txt") "s"; Write-Utf8 (Join-Path $dB "x.log") "1"
  $snap = { (@(Get-ChildItem -LiteralPath (Join-Path $dB ".git") -Recurse -File -Force | Sort-Object FullName | ForEach-Object { $_.FullName + '|' + $_.Length + '|' + $_.LastWriteTimeUtc.Ticks }) -join "`n") }
  $before = & $snap
  $r = Invoke-Sut @{ Dir = $dB; Worker = @'
fs.writeFileSync('a.txt', 'changed\n'); fs.writeFileSync('dirty.txt', 'six\n'); fs.unlinkSync('del.txt');
fs.writeFileSync('中文 檔.txt', 'x\n'); fs.unlinkSync('untracked.txt'); fs.mkdirSync('d'); fs.writeFileSync('d/new.txt', 'n'); fs.writeFileSync('x.log', '2');
'@ }
  Check "B1 rc=0，用 git 比對" ($r.Code -eq 0 -and (Test-Has $r.Out '檔案變動（git status 派工前後比對）：新增 1、修改 3、刪除 2')) $r.Ctx
  foreach ($l in @('  新增  d/new.txt', '  修改  a.txt', '  修改  中文 檔.txt', '  修改  dirty.txt（派工前就有未提交的變更）', '  刪除  del.txt', '  刪除  untracked.txt')) { Check ("B2[" + $l.Trim() + "]") (Test-Line $r.Out $l) $r.Ctx }
  Check "B3 派工前就髒、這次沒動的不列" ($r.Out -notmatch 'same\.txt|stay\.txt') $r.Ctx
  Check "B4 說明忽略的檔沒比對，也不列它" ((Test-Has $r.Out '.gitignore 忽略的檔') -and ($r.Out -notmatch 'x\.log')) $r.Ctx
  Check "B5 基準記了 HEAD 與 status" ((Test-Has $r.AtCall ('HEAD: ' + $head1)) -and ($r.AtCall -match '(?m)^\?\?\t.*\tuntracked\.txt\r?$') -and ($r.AtCall -match '(?m)^ M\t.*\tdirty\.txt\r?$')) ("atCall=" + $r.AtCall)
  Check "B6 沒有寫進 .git" ((& $snap) -ceq $before) '.git 底下的檔案變了'
  $env:XR_GIT = $gitCmd.Source
  $r = Invoke-Sut @{ Dir = $dB; Worker = "require('child_process').execFileSync(process.env.XR_GIT, ['-c','user.name=t','-c','user.email=t@example.invalid','commit','-qam','by worker']);" }
  Check "B7 worker 自己 commit 看得出來" (($r.Out -match "HEAD 改變  $head1 → [0-9a-f]{40}") -and (Test-Line $r.Out '  不再是未提交變更（改回 HEAD 或已 commit）  a.txt')) $r.Ctx
  $head2 = (& $gitCmd.Source -C $dB rev-parse HEAD)
  Check "B7b 說明 commit 裡的變動不算在數字裡，並給出看法" ((Test-Has $r.Out 'commit 裡的變動不算在上面的數字') -and (Test-Has $r.Out "--stat $head1 $head2")) $r.Ctx
  $dIg = Join-Path $dB "ignored\work"; Write-Utf8 (Join-Path $dIg "f.txt") "1"
  $r = Invoke-Sut @{ Dir = $dIg; Worker = "fs.writeFileSync('g.txt','2');" }
  Check "B8 工作目錄整個被忽略 ⇒ 改用檔案清單" ((Test-Has $r.Out '（工作目錄被 .gitignore 忽略，檔案清單') -and (Test-Line $r.Out '  新增  g.txt')) $r.Ctx
  $dBad = New-Dir "badgit"; Write-Utf8 (Join-Path $dBad ".git") "gitdir: C:\nonexistent`n"
  $r = Invoke-Sut @{ Dir = $dBad; Worker = "fs.writeFileSync('g.txt','2');" }
  Check "B9 git 用不了 ⇒ 改用檔案清單並說明" ((Test-Has $r.Out '（git 用不了，檔案清單') -and (Test-Line $r.Out '  新增  g.txt')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dB; Strict = '1'; Exit = '7'; Worker = "fs.writeFileSync('late.txt','2');" }
  Check "B10 呼叫端 preference 全設 Stop，退出碼仍原樣 7" ($r.Code -eq 7 -and -not (Test-Has $r.Out 'exec OK')) $r.Ctx
  Check "B11 失敗時檔案變動印在 stderr" ((Test-Has $r.Err '新增  late.txt') -and -not (Test-Has $r.Out '檔案變動')) $r.Ctx
  Invoke-Git $dB reset -q --hard
  Write-Utf8 (Join-Path $dB "same.txt") "three`n"
  $r = Invoke-Sut @{ Dir = $dB; Worker = "const g=(...a)=>require('child_process').execFileSync(process.env.XR_GIT,a); g('add','same.txt'); g('mv','a.txt','moved.txt');" }
  Check "B12 更名列出來源" (Test-Line $r.Out '  更名或複製  a.txt → moved.txt') $r.Ctx
  Check "B13 內容沒變、只被 git add ⇒ 不說成修改" ((Test-Line $r.Out '  只有 git 狀態改變（ M → M ）  same.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 2')) $r.Ctx

  # 派工前就已 staged 更名的檔：worker 再動它，不能只說成更名（那是派工前就有的）。
  function New-Renamed([string]$name) {
    $d = New-Dir $name; Write-Utf8 (Join-Path $d "a.txt") "one`n"
    Invoke-Git $d init -q; Invoke-Git $d add -A; Invoke-Git $d commit -q -m init; Invoke-Git $d mv a.txt moved.txt
    return $d
  }
  $r = Invoke-Sut @{ Dir = (New-Renamed "ren1"); Worker = "fs.writeFileSync('moved.txt','worker\n');" }
  Check "B14 派工前已更名、worker 改內容 ⇒ 修改" ((Test-Line $r.Out '  修改  moved.txt（派工前就有未提交的變更）') -and (Test-Has $r.Out '新增 0、修改 1、刪除 0') -and -not (Test-Has $r.Out '更名或複製')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Renamed "ren2"); Worker = "fs.unlinkSync('moved.txt');" }
  Check "B15 派工前已更名、worker 刪掉 ⇒ 刪除" ((Test-Line $r.Out '  刪除  moved.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1') -and -not (Test-Has $r.Out '更名或複製')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Renamed "ren3") }
  Check "B16 派工前已更名、worker 沒動 ⇒ 不列" (Test-Has $r.Out '比對範圍內沒有變動') $r.Ctx
  $gitIn = "const g=(...a)=>require('child_process').execFileSync(process.env.XR_GIT,a);"
  $dN = New-Dir "ren4"; Write-Utf8 (Join-Path $dN "a.txt") "one`n"
  Invoke-Git $dN init -q; Invoke-Git $dN add -A; Invoke-Git $dN commit -q -m init
  $r = Invoke-Sut @{ Dir = $dN; Worker = "$gitIn g('mv','a.txt','moved.txt'); fs.unlinkSync('moved.txt');" }
  Check "B17 worker 更名後又刪掉 ⇒ 刪除，並註明原名" (Test-Line $r.Out '  刪除  moved.txt（由 a.txt 更名而來）') $r.Ctx

  $r = Invoke-Sut @{ Dir = (New-Renamed "ren5"); Worker = "$gitIn g('rm','-q','-f','moved.txt');" }
  Check "B25 派工前已更名、worker 用 git rm 刪掉 ⇒ 刪的是新檔名，不是舊檔名" ((Test-Line $r.Out '  刪除  moved.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1') -and ($r.Out -notmatch ' a\.txt')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Renamed "ren6"); Worker = "$gitIn g('rm','-q','--cached','moved.txt');" }
  Check "B26 派工前已更名、worker 只移出索引 ⇒ 不說成修改或刪除" ((Test-Line $r.Out '  只有 git 狀態改變（R  → ??）  moved.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 1')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Renamed "ren7"); Worker = "$gitIn g('mv','moved.txt','other.txt');" }
  Check "B27 派工前已更名、worker 又改一次名 ⇒ 只算更名，不另外算刪除" ((Test-Line $r.Out '  更名或複製  a.txt → other.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 1')) $r.Ctx
  $dM = New-Dir "ren8"; Write-Utf8 (Join-Path $dM "a.txt") "one`n"
  Invoke-Git $dM init -q; Invoke-Git $dM add -A; Invoke-Git $dM commit -q -m init; Write-Utf8 (Join-Path $dM "a.txt") "one`nmine`n"
  $r = Invoke-Sut @{ Dir = $dM; Worker = "$gitIn g('mv','a.txt','b.txt');" }
  Check "B28 派工前有未提交修改、worker 更名 ⇒ 只算更名，不另外算刪除" ((Test-Line $r.Out '  更名或複製  a.txt → b.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 1')) $r.Ctx
  # 更名走之後又建一個同名的新檔：那是另一個檔，刪了要列。
  $dS = New-Renamed "ren9"; Write-Utf8 (Join-Path $dS "a.txt") "new`n"
  $r = Invoke-Sut @{ Dir = $dS; Worker = "fs.unlinkSync('a.txt');" }
  Check "B29 派工前就更名、同名的新檔被刪 ⇒ 列出刪除" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1')) $r.Ctx
  $dS = New-Renamed "ren10"; Write-Utf8 (Join-Path $dS "a.txt") "new`n"
  $r = Invoke-Sut @{ Dir = $dS; Worker = "$gitIn g('mv','moved.txt','other.txt'); fs.unlinkSync('a.txt');" }
  Check "B30 同時又改一次名 ⇒ 同名新檔的刪除照樣列出" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1')) $r.Ctx
  # 使用者開了複製偵測：一個來源對到兩個新檔，派工前就這樣。
  $dC = New-Dir "ren11"; Write-Utf8 (Join-Path $dC "a.txt") "one`n"
  Invoke-Git $dC init -q; Invoke-Git $dC add -A; Invoke-Git $dC commit -q -m init; Invoke-Git $dC config status.renames copies
  foreach ($f in @('a2.txt', 'a3.txt')) { Write-Utf8 (Join-Path $dC $f) "one`n" }
  Invoke-Git $dC rm -q a.txt; Invoke-Git $dC add -A
  $r = Invoke-Sut @{ Dir = $dC; Worker = "$gitIn g('rm','-q','-f','a2.txt');" }
  Check "B31 派工前就有的更名不遮住另一份的刪除" (($r.AtCall -match '(?m)^C \t.*\ta2\.txt\r?$') -and (Test-Line $r.Out '  刪除  a2.txt')) ($r.Ctx + ' atCall=' + $r.AtCall)

  # git 的 R／C 是和 HEAD 比，不代表 worker 搬了哪一個檔：下面各案都靠檔案本身的大小與時間來認。
  function New-Repo([string]$name) {
    $d = New-Dir $name; Write-Utf8 (Join-Path $d "a.txt") "one`n"; Write-Utf8 (Join-Path $d "b.txt") "alpha`nbeta`ngamma`n"
    Invoke-Git $d init -q; Invoke-Git $d add -A; Invoke-Git $d commit -q -m init
    return $d
  }
  # 派工前 C a→a2、R a→a3，兩份時間不同。
  function New-Copies([string]$name, [int]$minute2 = 1) {
    $d = New-Repo $name; Invoke-Git $d config status.renames copies
    foreach ($f in @('a2.txt', 'a3.txt')) {
      Write-Utf8 (Join-Path $d $f) "one`n"
      [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d $f), [datetime]::new(2026, 1, 1, 1, $(if ($f -eq 'a2.txt') { $minute2 } else { 2 }), 0, [System.DateTimeKind]::Utc))
    }
    Invoke-Git $d rm -q a.txt; Invoke-Git $d add -A
    return $d
  }
  $d = New-Repo "mv1"; Write-Utf8 (Join-Path $d "a2.txt") "one`n"; Invoke-Git $d add a2.txt; Write-Utf8 (Join-Path $d "a.txt") "one`nmine`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn fs.unlinkSync('a.txt'); g('add','-A');" }
  Check "B32 沒 commit 的內容被刪、git 說成更名到早就在的複本 ⇒ 列出刪除" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Line $r.Out '  只有 git 狀態改變（A  → R ）  a2.txt') -and -not (Test-Has $r.Out '更名或複製')) $r.Ctx
  $d = New-Repo "mv2"; Invoke-Git $d rm -q a.txt; Write-Utf8 (Join-Path $d "a.txt") "local`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn fs.writeFileSync('a2.txt', g('show','HEAD:a.txt')); g('add','a2.txt'); fs.unlinkSync('a.txt');" }
  Check "B33 移出 git 後重建的檔被刪 ⇒ 列出刪除" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Line $r.Out '  更名或複製  a.txt → a2.txt')) $r.Ctx
  $d = New-Repo "mv3"; Invoke-Git $d config status.renames true; foreach ($f in @('a2.txt', 'a3.txt')) { Write-Utf8 (Join-Path $d $f) "one`n" }; Invoke-Git $d rm -q a.txt; Invoke-Git $d add -A
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('rm','-q','-f','a2.txt');" }
  Check "B34 預設設定、更名的那一份被刪 ⇒ 列出刪除，另一份不說成更名" ((Test-Line $r.Out '  刪除  a2.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1') -and -not (Test-Has $r.Out '更名或複製')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Copies "mv4"); Worker = "$gitIn g('mv','a3.txt','a1.txt');" }
  Check "B35 只是改名、git 把 C 與 R 對調 ⇒ 不多報刪除" ((Test-Line $r.Out '  只有 git 狀態改變（C  → R ）  a2.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 2')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Copies "mv5"); Worker = "$gitIn g('mv','a3.txt','a4.txt'); g('rm','-q','-f','a2.txt');" }
  Check "B36 搬一份、刪另一份 ⇒ 只列被刪的" ((Test-Line $r.Out '  刪除  a2.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Copies "mv6"); Worker = "$gitIn g('mv','a2.txt','a4.txt'); g('rm','-q','-f','a3.txt');" }
  Check "B37 反過來也不指錯" ((Test-Line $r.Out '  刪除  a3.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Copies "mv7" 2); Worker = "$gitIn g('mv','a2.txt','a4.txt'); g('rm','-q','-f','a3.txt');" }
  Check "B38 兩份大小時間都相同、分不出來 ⇒ 都列" ((Test-Line $r.Out '  刪除  a2.txt') -and (Test-Line $r.Out '  刪除  a3.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 2、其他 1')) $r.Ctx
  $d = New-Repo "mv8"; Invoke-Git $d mv a.txt x.txt; Invoke-Git $d mv b.txt y.txt
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','y.txt','z.txt'); g('mv','x.txt','y.txt');" }
  Check "B39 連續更名、接手舊檔名 ⇒ 沒有檔案消失就不列刪除" ((Test-Line $r.Out '  更名或複製  a.txt → y.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 2')) $r.Ctx
  $d = New-Repo "mv9"; Write-Utf8 (Join-Path $d "a2.txt") "one`n"; Invoke-Git $d add a2.txt
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('rm','-q','a.txt');" }
  Check "B40 乾淨的來源被刪、複本早就在 ⇒ 列出刪除" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1')) $r.Ctx
  $d = New-Repo "mv10"; [System.IO.File]::Move((Join-Path $d "a.txt"), (Join-Path $d "a2.txt"))
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('add','-A');" }
  Check "B41 派工前就搬好、worker 只 git add ⇒ 只說狀態改變" ((Test-Line $r.Out '  只有 git 狀態改變（?? → R ）  a2.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 1')) $r.Ctx
  $d = New-Repo "mv11"; Write-Utf8 (Join-Path $d "a.txt") "one`nmine`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a.txt','a2.txt'); fs.appendFileSync('a2.txt','more\n');" }
  Check "B42 更名後又改內容、認不出來 ⇒ 更名與刪除都列" ((Test-Line $r.Out '  更名或複製  a.txt → a2.txt') -and (Test-Line $r.Out '  刪除  a.txt')) $r.Ctx
  $d = New-Repo "mv12"; Invoke-Git $d config status.renames copies; Write-Utf8 (Join-Path $d "a2.txt") "one`n"; Invoke-Git $d add a2.txt
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a.txt','a1.txt');" }
  Check "B43 乾淨的來源被改名、另有早就在的複本 ⇒ 不另外算刪除" ((Test-Line $r.Out '  更名或複製  a.txt → a1.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 2')) $r.Ctx
  $d = New-Repo "mv13"; Write-Utf8 (Join-Path $d "a.txt") "one`nmine`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a.txt','A.txt');" }
  Check "B44 只差大小寫的更名 ⇒ 列出更名，不算刪除" ((Test-Line $r.Out '  更名或複製  a.txt → A.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 1')) $r.Ctx
  # 大小與時間都相同、但不相干的兩個檔（例如同一包解壓出來的）。
  $d = New-Repo "mv14"; Write-Utf8 (Join-Path $d "u.txt") "two`n"
  foreach ($f in @('a.txt', 'u.txt')) { [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d $f), [datetime]::new(2026, 1, 1, 1, 1, 0, [System.DateTimeKind]::Utc)) }
  Invoke-Git $d add u.txt
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a.txt','a2.txt'); g('rm','-q','-f','u.txt');" }
  Check "B45 來源對不上 ⇒ 不當成被搬走，列出刪除" ((Test-Line $r.Out '  刪除  u.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1')) $r.Ctx
  # 更名後又刪掉：原檔名與中間檔名各一筆，和 macOS 相同。
  $r = Invoke-Sut @{ Dir = (New-Repo "mv15"); Worker = "$gitIn g('mv','a.txt','a2.txt'); fs.unlinkSync('a2.txt');" }
  Check "B46 乾淨的檔更名後又刪掉 ⇒ 也列出原檔名" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Line $r.Out '  刪除  a2.txt（由 a.txt 更名而來）') -and (Test-Has $r.Out '新增 0、修改 0、刪除 2')) $r.Ctx
  $d = New-Repo "mv16"; Write-Utf8 (Join-Path $d "a2.txt") "one`n"; Invoke-Git $d add a2.txt
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('rm','-q','a.txt'); fs.unlinkSync('a2.txt');" }
  Check "B47 來源與早就在的複本都被刪 ⇒ 刪除 2" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 2')) $r.Ctx
  # 更名走之後重建的同名檔，大小與時間剛好和更名後的檔相同。
  $d = New-Repo "mv17"; Invoke-Git $d config status.renames copies; Invoke-Git $d mv a.txt a2.txt; Write-Utf8 (Join-Path $d "a.txt") "new`n"
  foreach ($f in @('a.txt', 'a2.txt')) { [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d $f), [datetime]::new(2026, 1, 1, 1, 1, 0, [System.DateTimeKind]::Utc)) }
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn fs.copyFileSync('a2.txt','a1.txt'); const t=new Date(Date.UTC(2026,0,1,1,1,0)); fs.utimesSync('a1.txt',t,t); g('add','a1.txt'); fs.unlinkSync('a.txt');" }
  Check "B48 同名的未追蹤檔不當成被搬走，列出刪除" (Test-Line $r.Out '  刪除  a.txt') $r.Ctx
  # 看起來一樣、Unicode 組成不同的兩個檔名：搬走一個、刪掉另一個。
  $d = New-Repo "mv18"; $nfc = [string][char]0x00E5 + '.txt'; $nfd = 'a' + [char]0x030A + '.txt'
  Write-Utf8 (Join-Path $d $nfc) "one more`n"; Invoke-Git $d add -A; Invoke-Git $d commit -q -m more; Write-Utf8 (Join-Path $d $nfc) "one more`nmine`n"; Write-Utf8 (Join-Path $d $nfd) "other`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','\u00e5.txt','moved.txt'); fs.unlinkSync('a\u030a.txt');" }
  Check "B49 Unicode 組成不同的檔名不混為一談 ⇒ 列出刪除" (Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1') $r.Ctx
  $d = New-Repo "mv19"; Write-Utf8 (Join-Path $d $nfc) "one more`n"; Invoke-Git $d add -A; Invoke-Git $d commit -q -m more; Write-Utf8 (Join-Path $d $nfd) "one more`n"; Invoke-Git $d add -A
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn fs.unlinkSync('\u00e5.txt'); g('add','-A');" }
  Check "B50 乾淨的來源被刪、複本早就在，兩個檔名只差 Unicode 組成 ⇒ 列出刪除，不說成更名" ((Test-Has $r.Out '新增 0、修改 0、刪除 1、其他 1') -and -not (Test-Has $r.Out '更名或複製')) $r.Ctx
  # 目的檔名派工前被另一個檔用著，而且那個檔沒有搬到別處：不能只說更名。搬到別處的對照是 B39。
  $d = New-Repo "mv20"; Write-Utf8 (Join-Path $d "draft.txt") "only copy`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn fs.unlinkSync('draft.txt'); g('mv','a.txt','draft.txt');" }
  Check "B51 未追蹤的檔被更名來的檔蓋掉 ⇒ 另外列出來" ((Test-Line $r.Out '  更名或複製  a.txt → draft.txt') -and (Test-Line $r.Out '  修改  draft.txt（派工前就有未提交的變更；原內容可能被更名來的檔蓋掉）') -and (Test-Has $r.Out '新增 0、修改 1、刪除 0、其他 1')) $r.Ctx
  # 合併衝突中的檔被刪掉，狀態碼仍是 UU，沒有 D。
  $d = New-Repo "mv21"; Invoke-Git $d checkout -q -b side; Write-Utf8 (Join-Path $d "a.txt") "side`n"; Invoke-Git $d commit -q -am side
  Invoke-Git $d checkout -q -; Write-Utf8 (Join-Path $d "a.txt") "main`n"; Invoke-Git $d commit -q -am main
  try { Invoke-Git $d merge side } catch {}
  Write-Utf8 (Join-Path $d "a.txt") "by hand`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "fs.unlinkSync('a.txt');" }
  Check "B52 衝突中的檔被刪 ⇒ 刪除，不說成修改或巢狀 repo" (($r.AtCall -match '(?m)^UU\t.*\ta\.txt\r?$') -and (Test-Line $r.Out '  刪除  a.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1') -and -not (Test-Has $r.Out '巢狀 repo')) ($r.Ctx + ' atCall=' + $r.AtCall)
  Write-Utf8 (Join-Path $d "a.txt") "again`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "fs.unlinkSync('a.txt'); fs.mkdirSync('a.txt');" }
  Check "B59 衝突中的檔變成同名資料夾 ⇒ 一樣是刪除" ((Test-Line $r.Out '  刪除  a.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1')) $r.Ctx
  # worker 自己合併出衝突：檔案派工前是乾淨的，不在基準裡。sub 是 submodule，衝突時資料夾還在。
  $d = New-Repo "mv22"; New-Item -ItemType Directory -Path (Join-Path $d "sub") | Out-Null
  $link = { param($c) Invoke-Git $d update-index --add --cacheinfo ('160000,' + ($c * 40) + ',sub') }
  & $link '1'; Invoke-Git $d commit -q -m sub; Invoke-Git $d checkout -q -b side; Write-Utf8 (Join-Path $d "a.txt") "side`n"; Invoke-Git $d add a.txt; & $link '2'; Invoke-Git $d commit -q -m side
  Invoke-Git $d checkout -q -; Write-Utf8 (Join-Path $d "a.txt") "main`n"; Invoke-Git $d add a.txt; & $link '3'; Invoke-Git $d commit -q -m main
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn try { g('-c','user.name=t','-c','user.email=t@example.invalid','merge','side'); } catch (e) {} fs.unlinkSync('a.txt');" }
  $st = @(& $gitCmd.Source -C $d status --porcelain) -join '|'
  Check "B53 worker 合併出衝突又刪掉檔 ⇒ 刪除；衝突的 submodule 還在，不說成刪除" ($st -eq 'UU a.txt|UU sub' -and (Test-Line $r.Out '  刪除  a.txt') -and (Test-Has $r.Out '新增 0、修改 1、刪除 1')) ($r.Ctx + ' st=' + $st)
  $d = New-Repo "mv23"; Write-Utf8 (Join-Path $d "draft") "only copy`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "fs.unlinkSync('draft'); fs.mkdirSync('draft');" }
  Check "B54 檔案變成同名資料夾 ⇒ 列出刪除" ((Test-Line $r.Out '  刪除  draft') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1')) $r.Ctx
  $d = New-Repo "mv32"; Write-Utf8 (Join-Path $d "draft") "only copy`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn fs.unlinkSync('draft'); fs.mkdirSync('draft'); g('update-index','--add','--cacheinfo','160000,'+'1'.repeat(40)+',draft');" }
  Check "B65 檔案換成 submodule ⇒ 列出刪除" ((Test-Line $r.Out '  刪除  draft') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1')) $r.Ctx
  # 只換掉暫存的內容，工作樹的檔沒動、狀態碼也一樣，只有 git 說的來源變了。
  $long = { param($n) (@(1..40 | ForEach-Object { "$n line $_" }) -join "`n") + "`n" }
  $d = New-Repo "mv24"; foreach ($f in @('a.txt', 'b.txt')) { Write-Utf8 (Join-Path $d $f) (& $long $f) }; Invoke-Git $d commit -q -am long
  Invoke-Git $d mv a.txt x.txt; Invoke-Git $d rm -q b.txt; Write-Utf8 (Join-Path $d "x.txt") ((& $long 'a.txt') + "mine`n"); Invoke-Git $d add x.txt; Write-Utf8 (Join-Path $d "x.txt") "scratch`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('update-index','--cacheinfo','100644,'+g('rev-parse','HEAD:b.txt').toString().trim()+',x.txt');" }
  Check "B55 暫存的內容被換掉、更名來源跟著變 ⇒ 列出來" ((Test-Line $r.Out '  只有 git 狀態改變（更名來源 a.txt → b.txt）  x.txt')) $r.Ctx
  $d = New-Repo "mv28"; foreach ($f in @($nfc, $nfd)) { Write-Utf8 (Join-Path $d $f) (& $long ([int]$f[0])) }; Invoke-Git $d add -A; Invoke-Git $d commit -q -m two
  Invoke-Git $d mv $nfc x.txt; Invoke-Git $d rm -q $nfd; Write-Utf8 (Join-Path $d "x.txt") ((& $long ([int]$nfc[0])) + "mine`n"); Invoke-Git $d add x.txt; Write-Utf8 (Join-Path $d "x.txt") "scratch`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('update-index','--cacheinfo','100644,'+g('rev-parse','HEAD:a\u030a.txt').toString().trim()+',x.txt');" }
  Check "B60 新舊來源只差 Unicode 組成 ⇒ 一樣列出來" (Test-Has $r.Out '  只有 git 狀態改變（更名來源 ') $r.Ctx
  # 來源、大小、時間都相同，內容不同：靠雜湊分。
  $d = New-Repo "mv25"; Invoke-Git $d config status.renames copies; Invoke-Git $d mv a.txt a3.txt; Write-Utf8 (Join-Path $d "a2.txt") "one`n"; Invoke-Git $d add a2.txt; Write-Utf8 (Join-Path $d "a2.txt") "two`n"
  foreach ($f in @('a2.txt', 'a3.txt')) { [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d $f), [datetime]::new(2026, 1, 1, 1, 1, 0, [System.DateTimeKind]::Utc)) }
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('rm','-q','-f','a2.txt'); fs.copyFileSync('a3.txt','a1.txt'); const t=new Date(Date.UTC(2026,0,1,1,1,0)); fs.utimesSync('a1.txt',t,t); g('add','a1.txt');" }
  Check "B56 內容不同的新檔不當成被搬走的那一個 ⇒ 列出刪除" ((Test-Line $r.Out '  更名或複製  a.txt → a1.txt') -and (Test-Line $r.Out '  刪除  a2.txt')) $r.Ctx
  # 衝突的 submodule，一邊刪掉、一邊改：狀態碼有 D，資料夾還在。b.txt 是一般檔案，衝突後變成同名資料夾。
  $d = New-Repo "mv29"; foreach ($f in @('sub', 'sub2')) { New-Item -ItemType Directory -Path (Join-Path $d $f) | Out-Null }
  $link = { param($p, $c) Invoke-Git $d update-index --add --cacheinfo ('160000,' + ($c * 40) + ',' + $p) }
  & $link 'sub' '1'; & $link 'sub2' '1'; Invoke-Git $d commit -q -m sub; Invoke-Git $d checkout -q -b side
  Write-Utf8 (Join-Path $d "b.txt") "side`n"; Invoke-Git $d add b.txt; & $link 'sub' '2'; Invoke-Git $d update-index --force-remove sub2; Invoke-Git $d commit -q -m side
  New-Item -ItemType Directory -Path (Join-Path $d "sub2") -Force | Out-Null; Invoke-Git $d checkout -q -f -
  Write-Utf8 (Join-Path $d "b.txt") "main`n"; Invoke-Git $d add b.txt; & $link 'sub2' '3'; Invoke-Git $d update-index --force-remove sub; Invoke-Git $d commit -q -m main
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn try { g('-c','user.name=t','-c','user.email=t@example.invalid','merge','side'); } catch (e) {} for (const x of ['sub','sub2']) fs.mkdirSync(x,{recursive:true}); fs.unlinkSync('b.txt'); fs.mkdirSync('b.txt');" }
  $st = @(& $gitCmd.Source -C $d status --porcelain) -join '|'
  Check "B61 衝突的 submodule 資料夾還在 ⇒ 狀態碼有 D 也不說成刪除" ($st -eq 'UU b.txt|DU sub|UD sub2' -and -not (Test-Has $r.Out '刪除  sub')) ($r.Ctx + ' st=' + $st)
  Check "B62 衝突的檔變成資料夾 ⇒ 刪除，不說成巢狀 repo" ((Test-Line $r.Out '  刪除  b.txt') -and ($r.Out -notmatch '巢狀 repo／submodule 的內容：[^；\r\n]*b\.txt')) $r.Ctx
  # 雲端未下載的檔不讀內容（一讀就觸發下載），更名的目的檔也一樣。
  $d = New-Repo "mv30"; Write-Utf8 (Join-Path $d "a.txt") "one`nmine`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a.txt','a2.txt'); require('child_process').execFileSync('attrib.exe',['+O','a2.txt']);" }
  Check "B63 目的檔標成離線 ⇒ 不讀內容，並說明沒比" ((Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 1') -and (Test-Has $r.Out '1 個檔只比大小與修改時間')) $r.Ctx
  # 雜湊時限用完：退回看大小與時間，沒比內容的檔一個只算一次。
  $d = New-Repo "mv31"; Invoke-Git $d config status.renames copies
  foreach ($i in 1..4) { Write-Utf8 (Join-Path $d "a$i.txt") "one`n"; [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d "a$i.txt"), [datetime]::new(2026, 1, 1, 1, 1, 0, [System.DateTimeKind]::Utc)) }
  Invoke-Git $d rm -q a.txt; Invoke-Git $d add -A; Write-Utf8 (Join-Path $d "draft.txt") "two`n"
  $r = Invoke-Sut @{ Dir = $d; Sut = (New-SutCopy "nohash" 0 $false @('(2 * $BASE_HASH_SEC)') @('0')); Worker = "$gitIn fs.unlinkSync('draft.txt'); g('mv','a1.txt','draft.txt'); for (const i of [2,3,4]) g('mv','a'+i+'.txt','c'+i+'.txt');" }
  Check "B64 雜湊時限用完 ⇒ 更名照樣認得出來，檔數不重複算" ((Test-Has $r.Out '新增 0、修改 1、刪除 0、其他 4') -and (Test-Has $r.Out '4 個檔只比大小與修改時間')) $r.Ctx
  # 來源、大小、時間都相同、內容不同的兩個檔都搬走：依內容各自對上，沒有檔案消失。
  $d = New-Copies "mv33" 2; Write-Utf8 (Join-Path $d "a2.txt") "two`n"; [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d "a2.txt"), [datetime]::new(2026, 1, 1, 1, 2, 0, [System.DateTimeKind]::Utc))
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a2.txt','c2.txt'); g('mv','a3.txt','c3.txt');" }
  Check "B66 內容不同的兩份都搬走 ⇒ 不誤報刪除" (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 2') $r.Ctx
  # 同樣的兩份，一份刪掉、一份搬走，而搬走的收工後讀不到內容：分不出是哪一份，都要列，不能兩份都當成被搬走。
  $d = New-Copies "mv35" 2; Write-Utf8 (Join-Path $d "a2.txt") "two`n"; [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d "a2.txt"), [datetime]::new(2026, 1, 1, 1, 2, 0, [System.DateTimeKind]::Utc))
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('rm','-q','-f','a2.txt'); g('mv','a3.txt','c3.txt'); require('child_process').execFileSync('attrib.exe',['+O','c3.txt']);" }
  Check "B68 一個讀不到的目的檔不能抵掉兩份內容不同的舊檔 ⇒ 都列" ((Test-Line $r.Out '  刪除  a2.txt') -and (Test-Line $r.Out '  刪除  a3.txt') -and (Test-Has $r.Out '新增 0、修改 0、刪除 2、其他 1')) $r.Ctx
  # 對照：兩份都搬走、都讀不到內容，數量剛好夠。
  $d = New-Copies "mv36" 2; Write-Utf8 (Join-Path $d "a2.txt") "two`n"; [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d "a2.txt"), [datetime]::new(2026, 1, 1, 1, 2, 0, [System.DateTimeKind]::Utc))
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a2.txt','c2.txt'); g('mv','a3.txt','c3.txt'); for (const f of ['c2.txt','c3.txt']) require('child_process').execFileSync('attrib.exe',['+O',f]);" }
  Check "B69 兩份都搬走、都讀不到內容 ⇒ 不誤報刪除" (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 2') $r.Ctx
  # 三份都搬走，派工前與收工後讀不到的各是不同的檔：總數夠、對得起來，不誤報刪除。
  $d = New-Copies "mv38" 2; Write-Utf8 (Join-Path $d "a4.txt") "one`n"; Invoke-Git $d add a4.txt; Write-Utf8 (Join-Path $d "a2.txt") "two`n"
  foreach ($f in @('a2.txt', 'a4.txt')) { [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d $f), [datetime]::new(2026, 1, 1, 1, 2, 0, [System.DateTimeKind]::Utc)) }
  & attrib.exe +O (Join-Path $d "a4.txt")
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn for (const i of [2,3,4]) g('mv','a'+i+'.txt','c'+i+'.txt'); for (const a of [['+O','c2.txt'],['+O','c3.txt'],['-O','c4.txt']]) require('child_process').execFileSync('attrib.exe',a);" }
  Check "B72 三份都搬走、讀不到的檔前後不同 ⇒ 不誤報刪除" (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 3') $r.Ctx
  # 只把 submodule 移出索引：派工前在索引裡，收工後不在，資料夾還在。
  $d = New-Repo "mv37"; New-Item -ItemType Directory -Path (Join-Path $d "sub") | Out-Null
  Invoke-Git $d update-index --add --cacheinfo ('160000,' + ('1' * 40) + ',sub'); Invoke-Git $d commit -q -m sub
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('rm','-q','--cached','sub');" }
  $st = @(& $gitCmd.Source -C $d status --porcelain) -join '|'
  Check "B70 submodule 移出索引、資料夾還在 ⇒ 不說成刪除，仍說明沒看內容" ($st -eq 'D  sub' -and (Test-Has $r.Out '新增 0、修改 1、刪除 0') -and (Test-Has $r.Out '巢狀 repo／submodule 的內容：sub')) ($r.Ctx + ' st=' + $st)
  Invoke-Git $d reset -q
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('rm','-q','--cached','sub'); fs.rmdirSync('sub');" }
  Check "B71 對照：資料夾也刪了 ⇒ 刪除" (Test-Line $r.Out '  刪除  sub') $r.Ctx
  # 派工前比得到內容、收工後標成離線的檔：不讀，但要點名。
  $d = New-Repo "mv34"; Write-Utf8 (Join-Path $d "a.txt") "two`n"; [System.IO.File]::SetLastWriteTimeUtc((Join-Path $d "a.txt"), [datetime]::new(2026, 1, 1, 1, 1, 0, [System.DateTimeKind]::Utc))
  $r = Invoke-Sut @{ Dir = $d; Worker = "fs.writeFileSync('a.txt','six\n'); const t=new Date(Date.UTC(2026,0,1,1,1,0)); fs.utimesSync('a.txt',t,t); require('child_process').execFileSync('attrib.exe',['+O','a.txt']);" }
  Check "B67 收工後讀不到內容的檔要點名" (Test-Has $r.Out '1 個檔只比大小與修改時間，沒比內容（派工前比得到、這次讀不到的：a.txt）') $r.Ctx
  # 太大、派工前沒算雜湊的檔：退回只看大小與時間，更名照樣認得出來。
  $d = New-Repo "mv26"; $fs = [System.IO.File]::Create((Join-Path $d "big.bin")); $fs.SetLength(5MB); $fs.Dispose(); Invoke-Git $d add -A; Invoke-Git $d commit -q -m big
  $fs = [System.IO.File]::OpenWrite((Join-Path $d "big.bin")); $fs.SetLength(5MB + 1); $fs.Dispose()
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','big.bin','big2.bin');" }
  Check "B57 沒算雜湊的大檔被更名 ⇒ 不另外算刪除，並說明沒比內容" ((Test-Line $r.Out '  更名或複製  big.bin → big2.bin') -and (Test-Has $r.Out '新增 0、修改 0、刪除 0、其他 1') -and (Test-Has $r.Out '1 個檔只比大小與修改時間')) $r.Ctx
  $d = New-Repo "mv27"; Write-Utf8 (Join-Path $d "a.txt") "one`nmine`n"
  $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn g('mv','a.txt','A.txt'); fs.writeFileSync('A.txt','one\nother\n');" }
  Check "B58 只差大小寫的更名、又改內容 ⇒ 更名與修改都列" ((Test-Line $r.Out '  更名或複製  a.txt → A.txt') -and (Test-Line $r.Out '  修改  A.txt（派工前就有未提交的變更）')) $r.Ctx

  # 只移出索引：status 對同一個檔列兩筆（D 與 ??），檔案還在。被忽略的檔只有 D 那一筆。
  $dX = New-Dir "uncache"; foreach ($f in @('a.txt', 'b.txt', 'c.log')) { Write-Utf8 (Join-Path $dX $f) "one`n" }
  Write-Utf8 (Join-Path $dX ".gitignore") "*.log`n"
  Invoke-Git $dX init -q; Invoke-Git $dX add -A -f; Invoke-Git $dX commit -q -m init; Write-Utf8 (Join-Path $dX "b.txt") "two`n"
  $r = Invoke-Sut @{ Dir = $dX; Worker = "$gitIn g('rm','-q','--cached','a.txt','c.log'); g('rm','-q','--cached','-f','b.txt'); fs.writeFileSync('b.txt','three\n');" }
  Check "B18 移出索引、檔案還在 ⇒ 照實說，不是新增或刪除" ((Test-Line $r.Out '  移出 git 索引，檔案還在  a.txt') -and (Test-Line $r.Out '  移出 git 索引，檔案還在  c.log') -and (Test-Has $r.Out '新增 0、修改 1、刪除 0、其他 2')) $r.Ctx
  Check "B19 派工前就髒、又改又移出索引 ⇒ 兩件都看得到" (Test-Line $r.Out '  修改  b.txt（派工前就有未提交的變更；這次另外移出 git 索引）') $r.Ctx
  $r = Invoke-Sut @{ Dir = $dX }
  Check "B20 派工前就移出索引、這次沒動 ⇒ 不列" (Test-Has $r.Out '比對範圍內沒有變動') $r.Ctx

  # git 讀不到的地方：只印警告、退出碼仍是 0，不能當成沒有變動。
  $dLp = New-Dir "longpath"; Write-Utf8 (Join-Path $dLp "a.txt") "one`n"
  Invoke-Git $dLp init -q; Invoke-Git $dLp config core.longpaths false; Invoke-Git $dLp add -A; Invoke-Git $dLp commit -q -m init
  $r = Invoke-Sut @{ Dir = $dLp }
  Check "B21 對照：沒有讀不到的地方就不提警告" (-not (Test-Has $r.Out 'git status 有警告')) $r.Ctx
  $deep = "let p='\\\\?\\'+process.cwd(); for (let i=0;i<5;i++) { p+='\\'+'x'.repeat(50); fs.mkdirSync(p); } fs.writeFileSync(p+'\\new.txt','n');"
  $r = Invoke-Sut @{ Dir = $dLp; Worker = $deep }
  Check "B22 路徑太長、git 讀不到 ⇒ 列進沒比對到" (($r.Code -eq 0) -and ($r.Out -match '沒比對到：.*git status 有警告，那些地方可能沒看到：.*could not open directory')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dLp }
  Check "B23 派工前就讀不到的，基準也記下" ($r.AtCall -match '(?m)^warning: .*could not open directory') ("atCall=" + $r.AtCall)

  # 環境裡的 GIT_DIR 會讓 git 去看別的 repo。
  $dG1 = New-Renamed "envother"; $dG2 = New-Dir "envmine"; Write-Utf8 (Join-Path $dG2 "mine.txt") "one`n"
  Invoke-Git $dG2 init -q; Invoke-Git $dG2 add -A; Invoke-Git $dG2 commit -q -m init
  $env:GIT_DIR = Join-Path $dG1 ".git"; $env:GIT_WORK_TREE = $dG1; $env:GIT_INDEX_FILE = Join-Path $dG1 ".git\index"
  try { $r = Invoke-Sut @{ Dir = $dG2; Worker = "fs.writeFileSync('mine.txt','two\n');" } }
  finally { Remove-Item -LiteralPath Env:GIT_DIR, Env:GIT_WORK_TREE, Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue }
  Check "B24 不理會環境裡的 GIT_DIR，只看 -Dir 所在的 repo" ((Test-Line $r.Out '  修改  mine.txt') -and ($r.AtCall -match ('(?m)^mode: git ; root: .*envmine ; HEAD: ' + (& $gitCmd.Source -C $dG2 rev-parse HEAD)))) ($r.Ctx + ' atCall=' + $r.AtCall)

  Write-Output "§S 派工前後的 git 在沙箱外跑，不得執行 worker 埋的指令"
  # 陷阱：worker 在自己建的 repo 裡設 filter.evil.clean，配上 .gitattributes 與改過的檔；在那個 repo 跑 git status 就會執行它。
  # 改過的檔要大小相同、時間不同：較舊的 git 遇到大小不同就直接判定有改，不讀內容、不跑 filter（2.54.0 本機實測，2.56.1.windows.2 的 CI 結果相符；2.98.0 兩種都會跑）。
  # 每個「不執行」都配一條對照：同一個陷阱，換成拿掉那道防護的腳本副本，標記檔要出現。沒有對照，陷阱失效時也會是綠的。
  $pwned = Join-Path $root "pwned"; $env:XR_PWNED = $pwned
  $evil = @'
const g = (...a) => require('child_process').execFileSync(process.env.XR_GIT, ['-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'core.autocrlf=false', ...a]);
g('init', '-q'); g('add', 's.txt'); g('commit', '-qm', 'x');
g('config', 'filter.evil.clean', 'echo x > "$XR_PWNED"; cat');
fs.writeFileSync('.gitattributes', '* filter=evil\n'); fs.writeFileSync('s.txt', 'x\n'); fs.utimesSync('s.txt', new Date(2001, 1, 1), new Date(2001, 1, 1));
'@
  $evilSub = "process.chdir('sub'); fs.rmSync('.git', { recursive: true, force: true });`n" + $evil
  function Test-Pwned {
    $hit = Test-Path -LiteralPath $pwned
    Remove-Item -LiteralPath $pwned -Force -ErrorAction SilentlyContinue
    return $hit
  }
  $dSrc = New-Dir "subsrc"; Write-Utf8 (Join-Path $dSrc "s.txt") "s`n"
  Invoke-Git $dSrc init -q; Invoke-Git $dSrc add -A; Invoke-Git $dSrc commit -q -m sub
  function New-Super([string]$name) {   # 有一個 submodule（sub）的 repo
    $d = New-Dir $name; Write-Utf8 (Join-Path $d "a.txt") "one`n"
    Invoke-Git $d init -q; Invoke-Git $d add -A
    Invoke-Git $d -c protocol.file.allow=always submodule --quiet add ($dSrc.Replace('\', '/')) sub
    Invoke-Git $d commit -q -m init
    return $d
  }
  function New-Outer([string]$name) {   # 回傳 repo 裡的子目錄 work
    $d = New-Dir $name; Write-Utf8 (Join-Path $d "work\s.txt") "s`n"
    Invoke-Git $d init -q; Invoke-Git $d add -A; Invoke-Git $d commit -q -m init
    return (Join-Path $d "work")
  }
  $dS = New-Super "super"
  $r = Invoke-Sut @{ Dir = $dS }
  Check "S1 submodule 沒被動過也列進沒比對到" ((Test-Has $r.Out '比對範圍內沒有變動') -and (Test-Line $r.Out '沒比對到：.gitignore 忽略的檔；巢狀 repo／submodule 的內容：sub')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dS; Worker = $evilSub }
  Check "S2 submodule 的 .git 被換掉 ⇒ 不執行" (-not (Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx
  Check "S3 指到別的 commit 看得出來，內容仍列進沒比對到（不重複）" ((Test-Line $r.Out '  修改  sub') -and (Test-Line $r.Out '沒比對到：.gitignore 忽略的檔；巢狀 repo／submodule 的內容：sub')) $r.Ctx
  # 有內容的 submodule 移出索引：status 除了 sub 還多一筆未追蹤的 sub/，是同一個資料夾。
  $dU = New-Super "super3"
  $r = Invoke-Sut @{ Dir = $dU; Worker = "$gitIn g('rm','-q','--cached','sub');" }
  $st = @(& $gitCmd.Source -C $dU status --porcelain) -join '|'
  Check "S30 有內容的 submodule 移出索引 ⇒ 不多報新增，沒比對到也只列一次" ($st -eq 'D  sub|?? sub/' -and (Test-Has $r.Out '新增 0、修改 1、刪除 0') -and (Test-Line $r.Out '沒比對到：.gitignore 忽略的檔；巢狀 repo／submodule 的內容：sub')) ($r.Ctx + ' st=' + $st)
  Invoke-Git $dU reset -q
  $r = Invoke-Sut @{ Dir = $dU; Worker = "$gitIn g('rm','-q','--cached','sub'); g('-c','user.name=t','-c','user.email=t@example.invalid','-c','commit.gpgsign=false','commit','-qm','drop');" }
  $st = [string](& $gitCmd.Source -C $dU log -1 --format=%s) + ' ' + (@(& $gitCmd.Source -C $dU status --porcelain) -join '|')
  Check "S31 連移除都 commit 了 ⇒ 列修改，不說成新增" ($st -eq 'drop ?? sub/' -and (Test-Line $r.Out '  修改  sub') -and -not (Test-Has $r.Out '  新增  ')) ($r.Ctx + ' st=' + $st)
  $r = Invoke-Sut @{ Dir = $dU; Worker = "$gitIn g('init','-q','kid');" }
  Check "S32 對照：新建的巢狀 repo 照樣是新增" (Test-Line $r.Out '  新增  kid/') $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Super "super4"); Worker = "$gitIn g('mv','sub','moved'); g('init','-q','sub');" }
  Check "S33 submodule 搬走、原路徑新建 repo ⇒ 照樣是新增" (Test-Line $r.Out '  新增  sub/') $r.Ctx
  $dN = New-Super "super6"; Invoke-Git $dN config status.renames false
  $r = Invoke-Sut @{ Dir = $dN; Worker = "$gitIn g('mv','sub','moved'); g('init','-q','sub');" }
  Check "S35 關掉更名偵測也一樣" (Test-Line $r.Out '  新增  sub/') $r.Ctx
  $dG = New-Super "super5"; Move-Item -LiteralPath (Join-Path $dG "sub") -Destination (Join-Path $root "gonesub")
  $r = Invoke-Sut @{ Dir = $dG; Worker = "$gitIn g('rm','-q','--cached','sub'); g('init','-q','sub');" }
  Check "S34 派工前資料夾就不在了、這次新建 repo ⇒ 新增" (Test-Line $r.Out '  新增  sub/') $r.Ctx
  # 派工前就有的未追蹤巢狀 repo：status 列成 nest/，git add 後改列 nest，資料夾一直都在。
  function New-Nested([string]$name) {
    $d = New-Dir $name; Write-Utf8 (Join-Path $d "a.txt") "one`n"
    Invoke-Git $d init -q; Invoke-Git $d add -A; Invoke-Git $d commit -q -m init
    $nest = New-Dir ($name + "\nest"); Write-Utf8 (Join-Path $nest "n.txt") "n`n"
    Invoke-Git $nest init -q; Invoke-Git $nest add -A; Invoke-Git $nest commit -q -m init
    return $d
  }
  $dE = New-Nested "nested1"
  $r = Invoke-Sut @{ Dir = $dE; Worker = "$gitIn g('add','nest');" }
  $st = @(& $gitCmd.Source -C $dE status --porcelain) -join '|'
  Check "S36 未追蹤的巢狀 repo 被 git add ⇒ 不說成刪除" ($st -eq 'A  nest' -and (Test-Has $r.Out '新增 1、修改 0、刪除 0、其他 1') -and (Test-Line $r.Out '  新增  nest') -and (Test-Line $r.Out '  不再是未提交變更（改回 HEAD 或已 commit）  nest/')) ($r.Ctx + ' st=' + $st)
  $r = Invoke-Sut @{ Dir = (New-Nested "nested2"); Worker = "fs.rmSync('nest', { recursive: true, force: true });" }
  Check "S37 對照：巢狀 repo 真的被刪掉 ⇒ 刪除" ((Test-Line $r.Out '  刪除  nest/') -and (Test-Has $r.Out '新增 0、修改 0、刪除 1')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Nested "nested3"); Worker = "fs.rmSync('nest', { recursive: true, force: true }); fs.writeFileSync('nest', 'file\n');" }
  Check "S38 對照：巢狀 repo 換成同名的檔 ⇒ 刪除與新增都列" ((Test-Line $r.Out '  刪除  nest/') -and (Test-Line $r.Out '  新增  nest') -and (Test-Has $r.Out '新增 1、修改 0、刪除 1')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Nested "nested4"); Worker = "fs.rmSync('nest/.git', { recursive: true, force: true });" }
  Check "S39 巢狀 repo 的 .git 不見了、資料夾還在 ⇒ 刪除" ((Test-Line $r.Out '  刪除  nest/（裡面的 .git 不見了，已經不是 repo；資料夾還在）') -and (Test-Has $r.Out '新增 1、修改 0、刪除 1')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Nested "nested5"); Worker = "fs.rmSync('nest', { recursive: true, force: true }); fs.mkdirSync('nest'); fs.writeFileSync('nest/other.txt', 'x\n');" }
  Check "S40 整個刪掉、原路徑改成普通資料夾 ⇒ 刪除" ((Test-Line $r.Out '  刪除  nest/（裡面的 .git 不見了，已經不是 repo；資料夾還在）') -and (Test-Line $r.Out '  新增  nest/other.txt')) $r.Ctx
  $dE = New-Nested "nested6"
  $r = Invoke-Sut @{ Dir = $dE; Worker = "$gitIn g('add','nest'); g('-c','user.name=t','-c','user.email=t@example.invalid','-c','commit.gpgsign=false','commit','-qm','nest');" }
  $st = @(& $gitCmd.Source -C $dE status --porcelain) -join '|'
  Check "S41 對照：commit 成 submodule ⇒ 不說成刪除" ($st -eq '' -and (Test-Has $r.Out '刪除 0') -and (Test-Line $r.Out '  不再是未提交變更（改回 HEAD 或已 commit）  nest/')) ($r.Ctx + ' st=' + $st)
  $r = Invoke-Sut @{ Dir = (New-Nested "nested7"); Worker = "fs.rmSync('nest/.git', { recursive: true, force: true }); for (let i = 0; i < 40; i++) fs.writeFileSync('nest/f' + i + '.txt', 'x');" }
  Check "S42 新增的檔超過摘要上限，也看得到 .git 不見了" (Test-Line $r.Out '  刪除  nest/（裡面的 .git 不見了，已經不是 repo；資料夾還在）') $r.Ctx
  $noSub = New-SutCopy "sut-nosub" 0 $true "--untracked-files=all --ignore-submodules=dirty'" "--untracked-files=all'"
  $r = Invoke-Sut @{ Dir = (New-Super "super2"); Sut = $noSub; Worker = $evilSub }
  Check "S4 對照：拿掉 --ignore-submodules=dirty，S2 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx
  $dW = New-Outer "outer"
  $r = Invoke-Sut @{ Dir = $dW; Worker = "fs.writeFileSync('n.txt','2');" }
  Check "S5 -Dir 是子目錄、git 目錄沒換 ⇒ 照常比對" ($r.Code -eq 0 -and (Test-Has $r.Out '檔案變動（git status 派工前後比對，路徑從 ') -and (Test-Line $r.Out '  新增  work/n.txt')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dW; Worker = $evil }
  Check "S6 -Dir 子目錄裡被 git init ⇒ 不執行，退出碼不變" (-not (Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx
  Check "S7 說明比對失敗的原因" (Test-Has $r.Out '檔案變動：收工後比對失敗（工作目錄的 git 目錄換了') $r.Ctx
  $dirCheck = 'if (-not [string]::Equals((Get-GitDirPath $before.Git $cwd), $before.GitDir, [StringComparison]::Ordinal)) {'
  $filterOff = ' (Get-FilterOffEnv $git $cwd)'
  $bare = New-SutCopy "sut-bare" 0 $true @($dirCheck, $filterOff) @('if ($false) {', '')
  $r = Invoke-Sut @{ Dir = (New-Outer "outer2"); Sut = $bare; Worker = $evil }
  Check "S8 對照：拿掉 git 目錄的檢查與停用 filter，S6 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  # 再次派工到同一個目錄：派工前的基準會把上次 worker 留下的 repo 當成原本的 git 目錄，git 目錄的檢查幫不上忙。
  $noFilterOff = New-SutCopy "sut-nofilteroff" 0 $true $filterOff ''
  $r = Invoke-Sut @{ Dir = $dW }
  Check "S9 下次派工前記基準時也不執行" (-not (Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx
  Check "S10 停用 filter 之後照樣用 git 比對" (Test-Has $r.Out '檔案變動（git status 派工前後比對') $r.Ctx
  $r = Invoke-Sut @{ Dir = $dW; Sut = $noFilterOff }
  Check "S11 對照：沒停用 filter，S9 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  $dF = New-Outer "fsmon"
  $null = Invoke-Sut @{ Dir = $dF; Worker = ($evil + @'

g('config', 'filter.evil.required', 'true'); g('config', 'core.fsmonitor', 'echo x > "$XR_PWNED"; false');
'@) }
  $null = Test-Pwned
  $r = Invoke-Sut @{ Dir = $dF }
  Check "S12 上次留下 fsmonitor 與 required 的 filter ⇒ 不執行，照樣用 git 比對" (-not (Test-Pwned) -and $r.Code -eq 0 -and (Test-Has $r.Out '檔案變動（git status 派工前後比對')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dF; Sut = (New-SutCopy "sut-fsmon" 0 $true '-c core.fsmonitor=false ' '') }
  Check "S13 對照：沒關 fsmonitor，S12 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  # 不需要 .git：把 repo 的內容直接攤在工作目錄裡，git 一樣會認。
  $flat = $evil + @'

for (const f of fs.readdirSync('.git')) fs.renameSync('.git/' + f, f);
fs.rmdirSync('.git');
g('config', '-f', 'config', 'core.bare', 'false'); g('config', '-f', 'config', 'core.worktree', process.cwd().replace(/\\/g, '/'));
'@
  $dFl = New-Outer "flatrepo"
  $r = Invoke-Sut @{ Dir = $dFl; Worker = $flat }
  Check "S14 沒有 .git 的 repo ⇒ 不執行，也看得出 git 目錄換了" (-not (Test-Pwned) -and $r.Code -eq 0 -and (Test-Has $r.Out '收工後比對失敗（工作目錄的 git 目錄換了')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dFl }
  Check "S15 下次派工也不執行" (-not (Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dFl; Sut = $noFilterOff }
  Check "S16 對照：沒停用 filter，S15 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  # git 目錄沒換，但使用者的設定本來就引用工作樹裡的檔：同一次派工就會中招。
  $evilInc = @'
fs.writeFileSync('inc.cfg', '[filter "evil"]\n\tclean = "echo x > \\"$XR_PWNED\\"; cat"\n');
fs.writeFileSync('.gitattributes', '* filter=evil\n'); fs.writeFileSync('s.txt', 'x\n'); fs.utimesSync('s.txt', new Date(2001, 1, 1), new Date(2001, 1, 1));
'@
  function New-Including([string]$name) {
    $d = New-Dir $name; Write-Utf8 (Join-Path $d "s.txt") "s`n"
    Invoke-Git $d init -q; Invoke-Git $d add -A; Invoke-Git $d commit -q -m init; Invoke-Git $d config include.path ../inc.cfg
    return $d
  }
  $r = Invoke-Sut @{ Dir = (New-Including "inc1"); Worker = $evilInc }
  Check "S17 使用者設定引用的檔被改 ⇒ 不執行，改過的檔照列" (-not (Test-Pwned) -and $r.Code -eq 0 -and (Test-Line $r.Out '  修改  s.txt')) $r.Ctx
  $r = Invoke-Sut @{ Dir = (New-Including "inc2"); Sut = $noFilterOff; Worker = $evilInc }
  Check "S18 對照：沒停用 filter，S17 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  # filter 名稱不是合法的 UTF-8：讀進來會變成替代字元，用它蓋不到原本的設定。要整個不用 git，不能當成已經停用。
  $dU = New-Outer "badname"
  $null = Invoke-Sut @{ Dir = $dU; Worker = ($evil + @'

const bytes = (s) => Buffer.from(s.replace('@', '\xff'), 'latin1');
fs.appendFileSync('.git/config', bytes('[filter "e@l"]\n\tclean = "echo x > \\"$XR_PWNED\\"; cat"\n'));
fs.writeFileSync('.gitattributes', bytes('* filter=e@l\n'));
'@) }
  $null = Test-Pwned
  $r = Invoke-Sut @{ Dir = $dU }
  Check "S19 filter 名稱讀不出來 ⇒ 不執行，改用檔案清單" (-not (Test-Pwned) -and $r.Code -eq 0 -and (Test-Has $r.Out '檔案變動（git 用不了，檔案清單派工前後比對）')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dU; Sut = (New-SutCopy "sut-badname" 0 $true 'if ($k.Contains([string][char]0xFFFD))' 'if ($false)') }
  Check "S20 對照：不檢查名稱，S19 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  # 部分複製：物件不在本機時 git 會自動去抓，抓的指令也來自 repo 設定。
  $dL = New-Dir "lazy"; Write-Utf8 (Join-Path $dL "a.txt") "one`n"
  Invoke-Git $dL init -q; Invoke-Git $dL add -A; Invoke-Git $dL commit -q -m init
  $tree = [string](& $gitCmd.Source -C $dL rev-parse 'HEAD^{tree}')
  foreach ($kv in @(@('core.repositoryformatversion', '1'), @('extensions.partialClone', 'origin'), @('remote.origin.promisor', 'true'), @('remote.origin.url', 'ssh://example.invalid/x'))) { Invoke-Git $dL config $kv[0] $kv[1] }
  [System.IO.File]::AppendAllText((Join-Path $dL ".git\config"), "[core]`n`tsshCommand = `"echo x > \`"`$XR_PWNED\`"; false`"`n", $utf8)
  Remove-Item -LiteralPath (Join-Path $dL (".git\objects\" + $tree.Substring(0, 2) + "\" + $tree.Substring(2))) -Force
  $r = Invoke-Sut @{ Dir = $dL }
  Check "S21 缺物件時不自動去抓" (-not (Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dL; Sut = (New-SutCopy "sut-lazy" 0 $true "GIT_NO_LAZY_FETCH = '1'" "XR_NOTHING = '1'") }
  Check "S22 對照：沒設 GIT_NO_LAZY_FETCH，S21 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  $dV = New-Including "userenv"; Invoke-Git $dV config filter.evil.clean cat
  $ignore = Join-Path $root "myignore"; Write-Utf8 $ignore "foo.txt`n"
  $env:GIT_CONFIG_COUNT = '1'; $env:GIT_CONFIG_KEY_0 = 'core.excludesFile'; $env:GIT_CONFIG_VALUE_0 = $ignore.Replace('\', '/')
  try { $r = Invoke-Sut @{ Dir = $dV; Worker = "fs.writeFileSync('foo.txt','1'); fs.writeFileSync('bar.txt','1');" } }
  finally { Remove-Item -LiteralPath Env:GIT_CONFIG_COUNT, Env:GIT_CONFIG_KEY_0, Env:GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue }
  Check "S23 使用者環境的 GIT_CONFIG_* 不被蓋掉" ((Test-Line $r.Out '  新增  bar.txt') -and -not (Test-Has $r.Out 'foo.txt')) $r.Ctx

  # 名稱是空字串的 filter：git 列成「filter..clean」，照樣會執行，篩選時不能漏掉。
  $dE = New-Outer "emptyname"
  $null = Invoke-Sut @{ Dir = $dE; Worker = ($evil + @'

fs.appendFileSync('.git/config', '[filter ""]\n\tclean = "echo x > \\"$XR_PWNED\\"; cat"\n');
fs.writeFileSync('.gitattributes', '* filter=\n');
'@) }
  $null = Test-Pwned
  $r = Invoke-Sut @{ Dir = $dE }
  Check "S24 名稱是空字串的 filter ⇒ 不執行，照樣用 git 比對" (-not (Test-Pwned) -and $r.Code -eq 0 -and (Test-Has $r.Out '檔案變動（git status 派工前後比對')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dE; Sut = (New-SutCopy "sut-emptyname" 0 $true '^filter\..*\.(' '^filter\..+\.(') }
  Check "S25 對照：篩選時漏掉空名稱，S24 的陷阱就會執行" ((Test-Pwned) -and $r.Code -eq 0 -and $r.Ran -eq 1) $r.Ctx

  Write-Output "§R 文件裡的審查指令不得執行 worker 埋的指令"
  # 指令直接從文件抽出來跑。每個情境先跑不帶旗標的 git status，證明陷阱是活的。
  $doc = Read-Text (Join-Path $here "..\references\orchestration.md")
  $cmds = @([regex]::Matches($doc, '(?m)^ *git -C <根> (.+?)\r?$') | ForEach-Object { $_.Groups[1].Value })
  Check "R0 文件裡剛好有 status 與 diff 兩條" ($cmds.Count -eq 2 -and $cmds[0] -match '=false status ' -and $cmds[1] -match '=false diff ') ($cmds -join ' // ')
  $script:tick = 0
  # git status 會更新 index，每次都要換一個新的時間才會再去看那個檔。
  function Invoke-Review([string]$dir, [string]$bait, [string[]]$gitArgs) {
    $script:tick++; [System.IO.File]::SetLastWriteTimeUtc($bait, (New-Object System.DateTime 2001, 1, 1).AddMinutes($script:tick))
    $null = & $gitCmd.Source -C $dir @gitArgs 2>&1
    return ([string]$LASTEXITCODE + ' ' + $(if (Test-Pwned) { 'PWNED' } else { 'safe' }))
  }
  $dR = New-Super "reviewsub"
  Write-Utf8 $worker ("const fs=require('fs');`n" + $evilSub)
  Push-Location -LiteralPath $dR
  try { $null = & $nodeCmd.Source $worker 2>&1; if ($LASTEXITCODE -ne 0) { throw '埋不進陷阱' } } finally { Pop-Location }
  $dH = New-Dir "reviewhook"; Write-Utf8 (Join-Path $dH "s.txt") "s`n"
  Invoke-Git $dH init -q; Invoke-Git $dH add -A; Invoke-Git $dH commit -q -m init; Invoke-Git $dH config core.hooksPath .husky
  Write-Utf8 (Join-Path $dH ".husky\post-index-change") "#!/bin/sh`necho x > `"`$XR_PWNED`"`n"
  $null = Test-Pwned
  foreach ($c in @(@('submodule 的 .git 被換掉', $dR, (Join-Path $dR "sub\s.txt")), @('hooksPath 指到工作樹裡', $dH, (Join-Path $dH "s.txt")))) {
    Check ("R1[" + $c[0] + "] 對照：直接跑 git status 會執行") ((Invoke-Review $c[1] $c[2] @('status')) -eq '0 PWNED') ''
    foreach ($cmd in $cmds) {
      $got = Invoke-Review $c[1] $c[2] ($cmd -split ' ')
      Check ("R2[" + $c[0] + "] 從 PowerShell 跑不執行：" + $cmd) ($got -eq '0 safe') $got
      # Git Bash 會改寫參數裡的 /dev/null，所以經過 sh 再驗一次。
      $got = Invoke-Review $c[1] $c[2] @('-c', ('alias.viash=!git ' + $cmd), 'viash')
      Check ("R3[" + $c[0] + "] 從 Git Bash 跑不執行：" + $cmd) ($got -eq '0 safe') $got
    }
  }

  Write-Output "§C 上限與無基準"
  $small = New-SutCopy "sut-small" 5 $true
  $dC = New-Dir "many"
  foreach ($i in 1..10) { Write-Utf8 (Join-Path $dC "raw\r$i.txt") "r" }
  Write-Utf8 (Join-Path $dC "top.txt") "t"; Write-Utf8 (Join-Path $dC "z\s.txt") "s"
  $r = Invoke-Sut @{ Dir = $dC; Sut = $small; Worker = "fs.writeFileSync('raw/hidden.txt','h'); fs.writeFileSync('z/seen.txt','h'); for (let i = 1; i <= 8; i++) fs.unlinkSync('raw/r' + i + '.txt');" }
  # worker 刪到 raw 放得下了：派工前沒記的資料夾，收工後也不能拿來比，否則裡面的舊檔全變成「新增」。
  Check "C1 放不下的資料夾跳過，其他照比" ((Test-Has $r.Out '新增 1、修改 0、刪除 0') -and (Test-Line $r.Out '  新增  z\seen.txt')) $r.Ctx
  Check "C2 明說哪裡沒比對到" (Test-Has $r.Out '沒比對到：1 個資料夾：raw（檔案數超過上限 5）') $r.Ctx
  $dFlat = New-Dir "flat"; foreach ($i in 1..6) { Write-Utf8 (Join-Path $dFlat "r$i.txt") "r" }
  $r = Invoke-Sut @{ Dir = $dFlat; Sut = $small }
  Check "C3 頂層就超過 ⇒ 無基準，照樣派工" ($r.Code -eq 0 -and $r.Ran -eq 1 -and (Test-Has $r.Out '檔案變動：無基準（工作目錄頂層檔案數超過上限 5）') -and (Test-Has $r.AtCall '無基準：')) $r.Ctx
  $r = Invoke-Sut @{ Dir = [System.IO.Path]::GetPathRoot($root) }
  Check "C4 磁碟根 ⇒ 無基準，照樣派工" ($r.Code -eq 0 -and $r.Ran -eq 1 -and (Test-Has $r.Out '無基準（工作目錄是磁碟根')) $r.Ctx

  Write-Output "§K 檔名和字典成員同名"
  # 基準以路徑為鍵；PowerShell 的 $dict.Keys 會先取到名為 KEYS 的那一筆（不分大小寫），Values、Count 也一樣。
  # 每個檔名各跑四次：git／非 git、派工前就有／派工中新增。情境要讓每個用到字典成員的地方都影響得到結果。
  foreach ($name in @('KEYS', 'values', 'count')) {
    foreach ($had in @($true, $false)) {
      $tag = $name + $(if ($had) { '，派工前就有' } else { '，派工中新增' })
      $tally = $(if ($had) { '新增 1、修改 1、刪除 0' } else { '新增 2、修改 0、刪除 0' })
      $verb = $(if ($had) { '修改' } else { '新增' })
      $put = "fs.writeFileSync('$name','changed\n'); fs.writeFileSync('sub/new.txt','n');"

      # git：派工前已更名 r1 與 r3、刪掉 r2，另有巢狀 repo；worker 把 r1 移出索引、讓 r2 變成更名的來源、把 r3 再改名，並讓 off.txt 讀不到。
      $d = New-Dir ("kg-" + $name + $had)
      foreach ($f in @('r1.txt', 'r2.txt', 'r3.txt', 'sub\b.txt')) { Write-Utf8 (Join-Path $d $f) "$f`n" }
      Invoke-Git $d init -q; Invoke-Git $d add -A; Invoke-Git $d commit -q -m init
      Invoke-Git $d mv r1.txt r1-new.txt; Invoke-Git $d mv r3.txt r3-new.txt; Remove-Item -LiteralPath (Join-Path $d "r2.txt")
      Write-Utf8 (Join-Path $d "off.txt") "off`n"
      Write-Utf8 (Join-Path $d "nest\n.txt") "n`n"; $nest = Join-Path $d "nest"
      Invoke-Git $nest init -q; Invoke-Git $nest add -A; Invoke-Git $nest commit -q -m init
      if ($had) { Write-Utf8 (Join-Path $d $name) "old`n" }
      $r = Invoke-Sut @{ Dir = $d; Worker = "$gitIn $put g('reset','-q','--','r1.txt','r1-new.txt'); fs.writeFileSync('r2-new.txt','r2.txt\n'); g('-c','core.autocrlf=false','add','--','r2.txt','r2-new.txt'); g('mv','r3-new.txt','r3-end.txt'); require('child_process').execFileSync('attrib.exe',['+O','off.txt']);" }
      Check "K1[$tag] git：變動照實列出" ($r.Code -eq 0 -and (Test-Has $r.Out ('：' + $tally + '、其他 3')) -and (Test-Line $r.Out "  $verb  $(if ($had) { $name + '（派工前就有未提交的變更）' } else { $name })") -and (Test-Line $r.Out '  新增  sub/new.txt')) $r.Ctx
      Check "K2[$tag] git：沒比對到的照實列出" ((Test-Has $r.Out '巢狀 repo／submodule 的內容：nest/') -and (Test-Has $r.Out '1 個檔只比大小與修改時間，沒比內容（派工前比得到、這次讀不到的：off.txt）')) $r.Ctx
      if ($had) { Check "K3[$tag] git：基準逐筆寫進逐字稿" (($r.AtCall -match '(?m) ; entries: 6\r?$') -and ($r.AtCall -match "(?m)\t[0-9A-F]{16}\t$name\r?$") -and ($r.AtCall -match '(?m)\t[0-9A-F]{16}\toff\.txt\r?$')) ("atCall=" + $r.AtCall) }

      $d = New-Dir ("kf-" + $name + $had)
      Write-Utf8 (Join-Path $d "a.txt") "a`n"; Write-Utf8 (Join-Path $d "sub\b.txt") "b`n"
      if ($had) { Write-Utf8 (Join-Path $d $name) "old`n" }
      $r = Invoke-Sut @{ Dir = $d; Worker = $put }
      Check "K4[$tag] 非 git：變動照實列出，沒有漏看的地方" ($r.Code -eq 0 -and (Test-Has $r.Out ('：' + $tally)) -and -not (Test-Has $r.Out '其他 ') -and (Test-Line $r.Out "  $verb  $name") -and (Test-Line $r.Out '  新增  sub\new.txt') -and -not (Test-Has $r.Out '沒比對到')) $r.Ctx
      if ($had) { Check "K5[$tag] 非 git：基準逐筆寫進逐字稿" (($r.AtCall -match '(?m) ; entries: 3\r?$') -and ($r.AtCall -match "(?m)\t[0-9A-F]{16}\t$name\r?$") -and ($r.AtCall -match '(?m)\t[0-9A-F]{16}\tsub\\b\.txt\r?$')) ("atCall=" + $r.AtCall) }
    }
  }
  # 跳過的資料夾也以路徑為鍵。連結用完就移除，免得清理時跟進去。
  $d = New-Dir "kskip"; $late = Join-Path $d "late"; $keysLink = Join-Path $d "keys"
  $null = & cmd.exe /d /c mklink /J $keysLink $outside
  try { $r = Invoke-Sut @{ Dir = $d; Worker = ("fs.symlinkSync(" + (ConvertTo-Json $outside) + ",'late','junction');") } }
  finally { foreach ($l in @($keysLink, $late)) { if (Test-Path -LiteralPath $l) { [System.IO.Directory]::Delete($l) } } }
  Check "K6 名為 keys 的連結：派工前後跳過的都列出" (Test-Has $r.Out '沒比對到：2 個資料夾：keys（連結，不跟進）、late（收工後連結，不跟進）') $r.Ctx
  Check "K7 名為 keys 的連結：基準寫明跳過" ($r.AtCall -match '(?m)^skipped: keys（連結，不跟進）\r?$') ("atCall=" + $r.AtCall)

  Write-Output "§D 摘要的其他形式"
  $dD = New-Dir "plainD"
  $r = Invoke-Sut @{ Dir = $dD; Last = ('HEAD-MARK' + ('x' * 6000) + 'TAIL-MARK') }
  Check "D1 太長時留頭尾並說明省略" ((Test-Has $r.Out 'HEAD-MARK') -and (Test-Has $r.Out 'TAIL-MARK') -and (Test-Has $r.Out '中間省略 2518 字')) ("len=" + $r.Out.Length)
  $schema = Join-Path $root "s.json"; Write-Utf8 $schema '{}'
  $r = Invoke-Sut @{ Dir = $dD; Schema = $schema; Last = '{"k":"JSONBODY"}' }
  Check "D2 -SchemaFile 不引用 JSON，只指路" (($r.Code -eq 0) -and (Test-Has $r.Out '最終回覆是 JSON') -and -not (Test-Has $r.Out 'JSONBODY')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dD; Loud = '1'; Last = 'LOUDBODY' }
  Check "D3 沒帶 -Quiet 時照舊逐行輸出、不重複引用" ((Test-Line $r.Out 'STDOUT-ECHO') -and (Test-Has $r.Out '見上方輸出') -and -not (Test-Has $r.Out 'LOUDBODY')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dD; Last = ''; Worker = "fs.writeFileSync('half.txt','2');" }
  Check "D4 沒有最終回覆 ⇒ 46，檔案變動仍印出" (($r.Code -eq 46) -and (Test-Has $r.Err 'EXEC_LAST_MESSAGE_MISSING') -and (Test-Has $r.Err '新增  half.txt')) $r.Ctx
  $of = Join-Path $dD "reply.txt"
  $r = Invoke-Sut @{ Dir = $dD; OutFile = $of }
  Check "D5 腳本自己寫的 -OutFile 不算 worker 變動" (($r.Code -eq 0) -and (Test-Path -LiteralPath $of) -and (Test-Has $r.Out '比對範圍內沒有變動')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dD; Exit = '127'; Worker = "fs.writeFileSync('w127.txt','2');" }
  Check "D6 codex 自己回 127 ⇒ 照傳，變動仍列出" (($r.Code -eq 127) -and (Test-Has $r.Err '新增  w127.txt') -and -not (Test-Has $r.Err 'EXEC_NATIVE_UNAVAILABLE')) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dD; Worker = "for (let i=0;i<33;i++) fs.writeFileSync('m'+i+'.txt','2'); fs.chmodSync(process.argv[process.argv.indexOf('--output-last-message') + 1].replace(/_last\.txt$/, '.txt'), 0o444);" }
  Check "D7 清單寫不進逐字稿 ⇒ 46，不叫人去逐字稿找" (($r.Code -eq 46) -and (Test-Has $r.Err 'EXEC_TRANSCRIPT_FAILED') -and (Test-Has $r.Err '…另外 3 個沒列出，而且清單寫不進逐字稿') -and -not (Test-Has $r.Log '===== CHANGES =====')) $r.Ctx
  # 收工後雜湊算不出來（逾時、檔案被鎖）只剩大小與時間可比時，要算進「沒比內容」的數字。
  $fn = @([System.Management.Automation.Language.Parser]::ParseFile($ExecSut, [ref]$null, [ref]$null).FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and @('Get-NewHash', 'Test-FileChanged') -contains $x.Name }, $true))
  $got = $(if ($fn.Count) { & {
    function Get-FileHashText { return '' }
    $BASE_HASH_SEC = 10
    . ([scriptblock]::Create(($fn | ForEach-Object { $_.Extent.Text }) -join "`n"))
    $ctx = @{ Sw = [System.Diagnostics.Stopwatch]::StartNew(); Plain = 0 }
    $changed = Test-FileChanged @{ Len = 4; Hash = 'A'; Ticks = 1 } @{ Len = 4; Hash = ''; Ticks = 1 } 'x' $ctx
    "$changed/$($ctx.Plain)"
  } } else { '找不到函式' })
  Check "D8 收工後算不出雜湊會計入沒比內容" ($got -eq 'False/1') ("got=" + $got)

  Write-Output "§E worker 規則"
  $r = Invoke-Sut @{ Dir = $dD }
  Check "E1 規則在前、簡報完整在後" ($r.Stdin.StartsWith('# 超級模式 worker 規則', [StringComparison]::Ordinal) -and $r.Stdin.EndsWith("`n---`n`n" + $BRIEF, [StringComparison]::Ordinal)) ("stdin=" + $r.Stdin)
  Check "E2 摘要說已附上；預設不傳 --no-subagents、不探測" ((Test-Line $r.Out 'worker 規則：已附上') -and ($r.Argv -cnotcontains '--no-subagents') -and $r.Help -eq 0) $r.Ctx
  $r = Invoke-Sut @{ Dir = $dD; NoRules = '1' }
  Check "E3 -NoWorkerRules ⇒ 只送原簡報" (($r.Stdin -ceq $BRIEF) -and (Test-Has $r.Out 'worker 規則：關閉')) ("stdin=" + $r.Stdin + ' ' + $r.Ctx)
  $r = Invoke-Sut @{ Dir = $dD; Sut = (New-SutCopy "sut-norules" 0 $false) }
  Check "E4 規則檔不存在 ⇒ 警告、照原簡報派工" (($r.Code -eq 0) -and ($r.Stdin -ceq $BRIEF) -and (Test-Has $r.Err 'EXEC_WORKER_RULES_MISSING') -and (Test-Has $r.Out 'worker 規則：沒附上')) ("stdin=" + $r.Stdin + ' ' + $r.Ctx)
  $r = Invoke-Sut @{ Dir = $dD; Solo = '1' }
  $at = [array]::IndexOf($r.Argv, '--no-subagents')
  Check "E5 -SingleAgent ⇒ 探測一次、傳一次旗標、規則註明單人" (($r.Code -eq 0) -and ($r.Help -eq 1) -and ($r.Ran -eq 1) -and ($at -gt 0) -and ($at -lt [array]::IndexOf($r.Argv, '-C')) -and (@($r.Argv -ceq '--no-subagents').Count -eq 1) -and (Test-Has $r.Stdin '本次限定單人執行') -and (Test-Has $r.Out '；限定單人執行')) ("argv=" + ($r.Argv -join ' ') + ' ' + $r.Ctx)
  $r = Invoke-Sut @{ Dir = $dD; Solo = '1'; OldCli = '1' }
  Check "E6 舊版 CLI ⇒ 不派工、講明原因" (($r.Code -ne 0) -and ($r.Code -ne -999) -and ($r.Ran -eq 0) -and (Test-Has $r.Err '--no-subagents')) $r.Ctx
  $badTemp = Join-Path $root "temp-is-a-file"; Write-Utf8 $badTemp "x"
  $r = Invoke-Sut @{ Dir = $dD; Solo = '1'; BadTemp = $badTemp }
  Check "E7 TEMP 壞掉時 -SingleAgent 仍回 46" (($r.Code -eq 46) -and ($r.Ran -eq 0) -and (Test-Has $r.Err 'EXEC_TRANSCRIPT_UNAVAILABLE')) $r.Ctx

  Write-Output "§F 執行中與強殺"
  $pr = Start-Sut @{ Dir = $dD; Hang = '1' }
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while (-not (Test-Has (Read-Text $trace) 'RAN') -and $sw.ElapsedMilliseconds -lt 30000) { Start-Sleep -Milliseconds 100 }
  $argv = ConvertFrom-Json -InputObject (Read-Text $argvFile)
  $leaf = Split-Path -Leaf ([string]$argv[[array]::IndexOf([object[]]$argv, '--output-last-message') + 1])
  # 下面會依 $leaf 查程序並結束它們：格式不對就停，免得樣式太寬而動到別人的程序。
  if ($leaf -notmatch '^codex_exec_\d{8}_\d{6}_[0-9a-f]{6}_last\.txt$') { $pr.Kill(); throw "取不到本次的 _last.txt 檔名：$leaf" }
  $hits = @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*$leaf*" })
  Check "F1 命令列含 $leaf 的程序查得到" (@($hits | Where-Object { $_.Name -eq 'node.exe' }).Count -eq 1) (($hits | ForEach-Object { $_.Name + ' ' + $_.CommandLine }) -join ' // ')
  $pr.Kill(); $null = $pr.WaitForExit(5000)
  $log = Get-Log
  Check "F2 腳本被強殺後，逐字稿有基準、沒有 STDERR 段" ((Test-Has $log '===== BASELINE =====') -and (Test-Has $log 'mode: files') -and -not (Test-Has $log '===== STDERR =====')) ("log=" + $log)
  foreach ($h in $hits) { Stop-Process -Id $h.ProcessId -Force -ErrorAction SilentlyContinue }   # 都是本測試啟動的 stub（檔名含本次隨機碼）

  # 案數守衛：只證明沒少跑案。
  $expected = 190
  $ran = $script:pass + $script:fail
  Check "案數守衛：實跑 $expected 案" ($ran -eq $expected) ("實跑=" + $ran)
}
catch {
  $script:fail++; $script:failed += "runner 例外"
  Write-Output ("  FAIL  runner 丟出例外：" + $_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber)
}
finally {
  Get-ChildItem Env: | Where-Object { $_.Name -like 'XR_*' -or $_.Name -like 'SUPER_MODE_CODEX_CMD*' } | ForEach-Object { Remove-Item -LiteralPath ('Env:' + $_.Name) }
  # junction 先單獨移除，免得遞迴刪除跟進去。
  $link = Join-Path $root "plain 資料\link"
  if (Test-Path -LiteralPath $link) { [System.IO.Directory]::Delete($link) }
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ""
Write-Output ("exec-report [" + $Shell + "]: pass=" + $script:pass + " fail=" + $script:fail)
if ($script:fail -gt 0) { Write-Output ("failed: " + ($script:failed -join ', ')); exit 1 }
exit 0
