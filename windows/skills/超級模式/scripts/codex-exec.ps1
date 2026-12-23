<#
.SYNOPSIS
  超級模式 §3 派工：把任務簡報交給 Codex 執行（workspace-write 沙箱）。
  交回後 Claude 必須 review diff，不合格退回重做。
.PARAMETER Dir
  Codex 的工作目錄（專案根，Windows 路徑）。Codex 沙箱進不到 WSL UNC 路徑。
.PARAMETER PromptFile
  從檔案讀任務簡報 — **傳簡報就用這個**。簡報寫進 scratchpad（gate 豁免路徑）再傳路徑。
.PARAMETER Prompt
  DEPRECATED（stage 1：仍可用但出警告，未來版本改為錯誤）。含 ; | & 標點的 inline 簡報
  會被 consult-gate 的指令解析誤判成串接指令而擋下。同時給 -Prompt 與 -PromptFile 現在
  直接報錯，不再靜默採用 -PromptFile。
.PARAMETER OutFile
  派工成功時，最終回覆另存一份到這個路徑。Codex 一律先寫本次專屬的 ~/.claude/super-mode-logs/codex_exec_<ts>_last.txt
  （--output-last-message），exit 0、逐字稿完整、確認有內容才複製過去；失敗時這個檔不動，
  本次回覆只留在 _last.txt。Codex 回 0 但沒有本次最終回覆 → exit 46 +
  EXEC_LAST_MESSAGE_MISSING；複製到 -OutFile 失敗 → exit 46 + EXEC_OUTFILE_FAILED。
.EXAMPLE
  .\codex-exec.ps1 -Dir C:\proj -PromptFile <scratchpad>\task.txt
.NOTES
  派工一律用 run_in_background:true 跑本腳本（重任務常超過工具 10 分鐘上限）。
  全程輸出自動存 ~/.claude/super-mode-logs/codex_exec_<ts>.txt。
  STDIN 佈線(v3)：簡報正規化成 UTF-8(無 BOM)暫存檔，用 cmd /s /c 的 `<` 重導向
  位元組直達 codex。不要用 PowerShell pipe — PS 5.1 在 script 內設 $OutputEncoding
  對 native pipe 不生效(作用域坑)，中文會全變 '?'；positional 傳 prompt 會被
  codex.ps1 shim word-split。
#>
param(
  [Parameter(Mandatory = $true)][string]$Dir,
  [string]$Prompt,
  [string]$PromptFile,
  [string]$OutFile,
  [switch]$Quiet,   # 背景派工建議帶：stdout 只印摘要，逐字稿仍寫 log；收工後讀 _last.txt、git status（含未追蹤與已 staged 的檔）與完整變更
  [string]$SchemaFile   # 可選：JSON schema 檔路徑；給了就讓 Codex 最終回覆符合此結構(--output-schema)，好機器驗收
)
$codexCmd = "C:\npm\codex.cmd"

# $Dir / $SchemaFile 會拼進 cmd /c 字串執行 → 進 cmd 前必須擋注入面(fail-closed)。
# cmd 即使在雙引號內也會展開 %VAR%(! 可能延遲展開；& | < > ^ 為運算子)。
# -AllowAmpersand（2026-10-31）：只給 $Dir／$SchemaFile 用。它們在 $inner 裡一律包在雙引號內、值又不能含 "，
# 所以在 $inner 這條路上 & 碰不到 cmd 的運算子解析（專案路徑可能真的含 &，例如 遠雄債券評價&風險值）。
# ⚠️ Resolve-CodexOverride 不可帶這個開關：npm 的 codex.cmd 有未加引號的 SET dp0=%~dp0，shim 放在含 & 的目錄會斷句。
function Assert-CmdSafePath([string]$value, [string]$name, [switch]$AllowAmpersand) {
  $unsafe = if ($AllowAmpersand) { '[%!"|<>^]' } else { '[%!"&|<>^]' }
  if ($value -match $unsafe) {
    throw ($name + ' 含 cmd 不安全字元(' + $(if ($AllowAmpersand) { '% ! " | < > ^' } else { '% ! " & | < > ^' }) + ' 之一)，拒絕以防注入: ' + $value)
  }
}

# 測試接縫的解析器。⚠️ 只換「執行哪支程式」，不改任何判準或鑄造規則；正式使用不需要設它。
# 為什麼要這麼嚴（2026-08-19 Codex 反方審查）：光用 Test-Path 會放行目錄、
# 非 FileSystem provider 的路徑，以及含 cmd 運算子的路徑（後者會直接變成注入面，
# 因為解析結果會被拼進 cmd /c 字串）。
function Resolve-CodexOverride([string]$envName, [string]$rawValue) {
  if ([string]::IsNullOrWhiteSpace($rawValue)) { return $null }
  $ri = $null
  try { $ri = Resolve-Path -LiteralPath $rawValue -ErrorAction Stop }
  catch { throw ($envName + ' 指向無法解析的路徑: ' + $rawValue) }
  if ($ri.Provider.Name -ne 'FileSystem') {
    throw ($envName + ' 必須是檔案系統路徑，實得 provider=' + $ri.Provider.Name + ': ' + $rawValue)
  }
  $resolved = $ri.ProviderPath
  if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
    throw ($envName + ' 必須指向一個檔案(不是目錄): ' + $resolved)
  }
  Assert-CmdSafePath $resolved $envName   # 解析後的路徑會進 cmd /c 字串
  return $resolved
}

# codex-exec 的接縫**刻意與 consult 分開命名**：exec 跑的是 --sandbox workspace-write，
# 不該讓一個變數同時改動唯讀諮詢與可寫派工兩條路徑。
$execOverride = Resolve-CodexOverride 'SUPER_MODE_CODEX_CMD_EXEC' $env:SUPER_MODE_CODEX_CMD_EXEC
if ($execOverride) { $codexCmd = $execOverride }


# codex 輸出是 UTF-8：讓 PowerShell 正確解碼進 transcript
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch {}

function Read-TextSmart([string]$path) {
  # BOM 嗅探：UTF-16LE / UTF-8 BOM / 其餘一律當 UTF-8(Claude Write 工具與 bash 的產物)
  $b = [System.IO.File]::ReadAllBytes($path)
  if ($b.Length -ge 2 -and $b[0] -eq 0xFF -and $b[1] -eq 0xFE) { return [System.Text.Encoding]::Unicode.GetString($b, 2, $b.Length - 2) }
  if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { return [System.Text.Encoding]::UTF8.GetString($b, 3, $b.Length - 3) }
  return [System.Text.Encoding]::UTF8.GetString($b)
}

# C5 stage 1：舊行為是兩個都給就靜默採用 -PromptFile(呼叫端不會發現 inline 被丟掉) → fail-fast。
if ($PromptFile -and $Prompt) {
  throw "同時給了 -Prompt 與 -PromptFile：語意不明確(舊行為靜默採用 -PromptFile)，拒絕執行。請只給 -PromptFile。"
}
if ($PromptFile) {
  if (-not (Test-Path -LiteralPath $PromptFile -PathType Leaf)) { throw "PromptFile not found: $PromptFile" }
  # 先解析再讀：Read-TextSmart 走 .NET，相對路徑會以行程 cwd 解析而不是 $PWD，可能靜默把另一份簡報派給 worker。
  $p = Read-TextSmart (Resolve-Path -LiteralPath $PromptFile).ProviderPath
}
elseif ($Prompt) {
  $p = $Prompt
  # 用 [Console]::Error 而非 Write-Warning：實測 powershell.exe -File 跨 process 時 warning stream
  # 會落到 OS stdout —— 本腳本的 -Quiet 模式 stdout 就是給呼叫端讀的摘要，被污染會壞掉；
  # 且 $WarningPreference='Stop' 會讓它變終止性例外，違背 staged deprecation「仍可跑」的承諾。
  [Console]::Error.WriteLine("[DEPRECATED] -Prompt(inline) 將於未來版本改為錯誤。inline 簡報含 ; | & 等標點會被 consult-gate 的指令解析誤判成串接指令而擋下。請改用 -PromptFile：用 Write 工具把簡報寫進 scratchpad(gate 豁免路徑)再傳路徑。")
}
else { throw "需提供 -PromptFile（建議）或 -Prompt（已 deprecated）" }
if ([string]::IsNullOrWhiteSpace($p)) { throw "Prompt is empty." }

# 5.1 output-schema：給了 -SchemaFile 就轉絕對路徑並在啟動 Codex 前先驗證可解析(fail-fast)
$schemaArg = ""
if ($SchemaFile) {
  if (-not (Test-Path -LiteralPath $SchemaFile)) { throw "SchemaFile not found: $SchemaFile" }
  $SchemaFile = (Resolve-Path -LiteralPath $SchemaFile).Path   # EXEC 有 -C 換工作根，必須絕對路徑
  Assert-CmdSafePath $SchemaFile 'SchemaFile' -AllowAmpersand   # 進 cmd /c 前擋注入字元
  try { [System.IO.File]::ReadAllText($SchemaFile, (New-Object System.Text.UTF8Encoding $false)) | ConvertFrom-Json | Out-Null }
  catch { throw "SchemaFile is not valid JSON: $SchemaFile -- $_" }
  $schemaArg = '--output-schema "{5}" '   # 附加成最高編號 {5}，不動 stdin{3}/stderr{4}
}

# -OutFile：目標在呼叫 codex **之前**就驗（2026-11-18；macOS codex-exec.sh 的 -o 同段）。等派工跑完才發現
# 寫不進去，worker 已經改完檔了。先轉成絕對路徑：相對路徑以 PowerShell 目前位置解析（與 -PromptFile 一致），
# 交付由本腳本做，不再交給 codex 配合 -C 解讀。
$outTarget = ''
if ($OutFile) {
  $outTarget = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
  if (Test-Path -LiteralPath $outTarget -PathType Container) { throw "-OutFile 必須是檔案路徑，這是目錄: $outTarget" }
  $outParent = [System.IO.Path]::GetDirectoryName($outTarget)
  if (-not $outParent -or -not (Test-Path -LiteralPath $outParent -PathType Container)) { throw "-OutFile 的目錄不存在: $outParent" }
}

$logDir = Join-Path $env:USERPROFILE ".claude\super-mode-logs"
# ⚠️ 同 codex-consult：建目錄失敗屬逐字稿不可用，走 46 不要讓 EAP=Stop 直接 rc 1。
if (-not (Test-Path $logDir)) {
  try { New-Item -ItemType Directory -Path $logDir -ErrorAction Stop | Out-Null }
  catch {
    [Console]::Error.WriteLine("EXEC_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿目錄 $logDir -- $_ 。**尚未呼叫 codex**。")
    exit 46
  }
}
$stamp = "{0}_{1}" -f (Get-Date -Format "yyyyMMdd_HHmmss"), ([guid]::NewGuid().ToString('N').Substring(0, 6))  # 加去重後綴，防同秒並行派工檔名碰撞
$log = Join-Path $logDir ("codex_exec_{0}.txt" -f $stamp)
# 本次專屬的最終回覆檔：codex 一律寫這裡（檔名帶本次 stamp，不可能是舊檔），確認有內容後才交付到 -OutFile。
# ⚠️ 不讓 codex 直接寫 -OutFile（2026-11-18）：它指到既有檔而 codex 這次沒寫時，舊內容會被當成本次結果。
$lastRun = Join-Path $logDir ("codex_exec_{0}_last.txt" -f $stamp)
$OutFile = $(if ($outTarget) { $outTarget } else { $lastRun })   # 摘要回報用：有 -OutFile 就是它（絕對路徑），否則是本次專屬檔

# ── 逐字稿前置：在呼叫 codex **之前**就強制把 log 建出來 ──────────────
# 此刻中止是安全的：還沒有 native 退出碼需要保住。呼叫 codex 之後就不能再這樣做了。
try {
  [System.IO.File]::WriteAllText($log, "", (New-Object System.Text.UTF8Encoding $false))
}
catch {
  [Console]::Error.WriteLine("EXEC_TRANSCRIPT_UNAVAILABLE: 無法建立逐字稿 $log -- $_ 。**尚未呼叫 codex**。")
  exit 46
}
# 逐行捕捉的 codex stdout；裁決一律只看這裡，不回頭讀 $log。
$stdoutLines = New-Object System.Collections.Generic.List[string]
# 逐字稿寫入錯誤只記**第一個**（後續多半是同一個原因刷屏），且絕不中止 pipeline。
$transcriptErrors = New-Object System.Collections.Generic.List[string]
$stderrText = ""
$code = $null

function Get-TranscriptNote {
  if ($transcriptErrors.Count -eq 0) { return "" }
  return " ⚠️ 逐字稿不完整（" + $transcriptErrors[0] + "）。"
}
# 一般失敗時附上 codex 自己的錯誤行原文，不下原因判斷。取 stderr 尾 40 行裡**最後一條**行首 ERROR：前面常有
# 多行 `ERROR: Reconnecting… n/5`；分大小寫，才不會抓到 worker 跑 git／編譯器印的 `error: …`。沒有 ERROR 行時，只有沒看到啟動橫幅（例如找不到 codex.cmd）才退回
# stderr 第一行（略過 warning: 行：棄用警告印在真正的錯誤之前）；啟動過的話尾端多半是推理軌跡，附上去只會誤導。codex-consult.ps1 與 codex-exec.ps1 各一份，要一起改。
function Get-CodexErrorNote([string]$text) {
  $lines = @("$text" -split "`r?`n")
  $label = 'codex 最後的錯誤行（原文）'
  $line = @($lines | Select-Object -Last 40 | Where-Object { $_ -cmatch '^\s*ERROR([^0-9A-Za-z]|$)' }) | Select-Object -Last 1
  if (-not $line -and $text -notmatch '(?m)^OpenAI Codex v') {
    $label = 'stderr 沒有 codex 啟動橫幅，第一行（原文）'
    $line = @($lines | Where-Object { $_ -notmatch '^\s*(Reading prompt from stdin.*|warning:.*|tokens used|[\d,.\s]*)$' }) | Select-Object -First 1
  }
  if (-not $line) { return '' }
  $line = ($line -replace '[\x00-\x1f\x7f]', ' ').Trim()
  if ($line.Length -gt 300) { $line = $line.Substring(0, 300) + '…' }
  return ' ' + $label + '：' + $line
}

$Dir = $Dir.TrimEnd('\')
if ($Dir -match '^[A-Za-z]:$') { $Dir += '\' }
Assert-CmdSafePath $Dir 'Dir' -AllowAmpersand   # $Dir 也進 cmd /c 字串(既有注入面)，一併 fail-closed
# 磁碟根只在拼 cmd 字串時把結尾 \ 加倍：`-C "C:\"` 在 MSVCRT 規則下 \" 是字面引號，後面的參數全併進路徑。
# $Dir 本身不動（摘要用的是它）；上面已 TrimEnd，只有磁碟根會以 \ 結尾。
# ⚠️ 一定要 Ordinal：預設的文化比較會忽略零寬字元，`C:\a\<ZWJ>` 也會判成以 \ 結尾。
$dirArg = if ($Dir.EndsWith('\', [StringComparison]::Ordinal)) { $Dir + '\' } else { $Dir }

# 專案指示根（2026-10-20；macOS codex-exec.sh 同段的平台翻譯）：非 git 專案以子目錄當 -Dir 時，
# codex 找不到 project root（預設標記只有 .git），只載入 cwd 的 AGENTS.md，專案根的規則整個漏掉、
# 外表看不出差別（macOS rollout 實證）。專案根放空檔 .codex-project-root；從 -Dir 往上找得到它，
# 就以**單次** -c 把它加進 project_root_markers。-C 仍是 -Dir（上面既有前處理後的字串，本段不再改它；
# cwd 與可寫範圍不變），不改 ~/.codex/config.toml。
# 這裡只決定帶不帶覆寫、並預告指示根給摘要；AGENTS.md 的實際載入仍由 codex 做，驗收看 rollout。
# ⚠️ 與 macOS 的差異：macOS 以 pwd -P 走實體路徑；這裡走 Resolve-Path 的邏輯路徑（不實體化 symlink／
#    junction）。連結情境下兩平台的判定可能不同，哪一種貼近 codex 未驗（2026-10-20 Codex 反方審查）。
# ⚠️ 引號：$rootArg 會拼進 cmd /c 字串，經 codex.cmd 的 %* 交給 node（MSVCRT 規則剖 argv）。
#    裸 `"` 會被當成引號剝掉，codex 收到 [.git,.codex-project-root]（不是合法 TOML 陣列）。
#    寫成 `\"` 才以字面 `"` 到達；cmd 不認 `\`，四個 `"` 成對、中間沒有 cmd 運算子。
# ⚠️ 偵測失敗（-Dir 不存在、路徑解析例外）一律退回「不帶覆寫」＝舊行為，不中止。
function Find-Up([string]$start, [string]$name) {   # start 起往上第一個含 name（檔案或目錄）的目錄
  $d = $start
  while ($d) {
    $p = [System.IO.Path]::Combine($d, $name)
    if ([System.IO.File]::Exists($p) -or [System.IO.Directory]::Exists($p)) { return $d }
    $d = [System.IO.Path]::GetDirectoryName($d)      # 磁碟根（C:\）回 $null ⇒ 結束
  }
  return $null
}
$rootArg = ''; $rootOverride = 'no'; $instrRoot = 'unknown'; $cwdAbs = $null
try {
  $ri = Resolve-Path -LiteralPath $Dir -ErrorAction Stop
  if ($ri.Provider.Name -eq 'FileSystem' -and [System.IO.Directory]::Exists($ri.ProviderPath)) { $cwdAbs = $ri.ProviderPath }
  if ($cwdAbs) {
    $markerDir = Find-Up $cwdAbs '.codex-project-root'
    $gitDir = Find-Up $cwdAbs '.git'
    if ($markerDir) {
      $rootOverride = 'yes'
      $rootArg = '-c project_root_markers=[\".git\",\".codex-project-root\"] '
    }
    # codex 取 cwd 往上最近的標記目錄；兩者都是 cwd 的祖先，路徑較長者較近。
    $instrRoot = $gitDir
    if ($markerDir -and (-not $instrRoot -or $markerDir.Length -gt $instrRoot.Length)) { $instrRoot = $markerDir }
    if (-not $instrRoot) { $instrRoot = 'none (cwd only)' }
  }
}
catch { $rootArg = ''; $rootOverride = 'no'; $instrRoot = 'unknown'; $cwdAbs = $null }
$rootNote = ' ; cwd: ' + $(if ($cwdAbs) { $cwdAbs } else { $Dir }) + ' ; instructions root: ' + $instrRoot +
  ' ; project_root_markers override: ' + $rootOverride

# 正規化落地 UTF-8(無 BOM)暫存簡報，cmd `<` 重導向 → 位元組直達 codex
# ⚠️ TEMP 不可寫是環境問題，走 46（與 consult 及 POSIX 對齊）。
$tempProbe = Join-Path $env:TEMP ("exec_tmp_probe_{0}.txt" -f ([guid]::NewGuid().ToString('N')))
try {
  [System.IO.File]::WriteAllText($tempProbe, "probe", (New-Object System.Text.UTF8Encoding $false))
  Remove-Item -LiteralPath $tempProbe -Force -ErrorAction SilentlyContinue
}
catch {
  [Console]::Error.WriteLine("EXEC_TRANSCRIPT_UNAVAILABLE: 暫存目錄不可寫（TEMP=$env:TEMP）-- $_ 。**尚未呼叫 codex**。")
  exit 46
}
$brief = Join-Path $env:TEMP ("codex_brief_{0}.txt" -f ([guid]::NewGuid().ToString('N')))
$errFile = Join-Path $env:TEMP ("codex_err_{0}.txt" -f ([guid]::NewGuid().ToString('N')))
try { [System.IO.File]::WriteAllText($brief, $p, (New-Object System.Text.UTF8Encoding $false)) }
catch {
  [Console]::Error.WriteLine("EXEC_TRANSCRIPT_UNAVAILABLE: 無法寫入暫存簡報 $brief -- $_ 。**尚未呼叫 codex**。")
  exit 46
}
try {
  # stderr 導到獨立檔(編號佔位符 {4})；不可用 2>&1(會回灌 stdout)。$LASTEXITCODE 仍是 codex 退出碼。
  # $schemaArg 為空時 {5} 不出現、多帶的 -f 參數無害；有值時併入 --output-schema "{5}"
  # memories 隔離(2026-07-10)：Codex 全域 config 開了 [memories]。派工關掉 memories 讀寫是為
  # (a)可重現：worker 只依本簡報行事，不受過往記憶漂移影響；(b)斷閉環：不把本專案實作細節寫進
  # 全域 memories，否則下次同專案 consult 讀到→反方獨立性被污染。與 consult 對稱處理。
  # 審核者固定 user（2026-12-23）：Codex 0.180.0 起 workspace-write 沒指定審核者時預設自動審查，可能核准 worker 在
  # 沙箱外執行（實測檔案寫到 -Dir 之外）。headless 沒有人可按，固定 user ＝ 這類請求立即被拒，與 0.179.0 以前相同。
  # 用 -c 不用 --approvals-reviewer：舊版 CLI 不認得新旗標會直接失敗；-c 新舊都行，只多印一行棄用警告。
  # $rootArg（專案指示根，見上方）沒有大括號、不佔 -f 編號；空字串時本行與加入前逐位相同。
  $inner = ('"{0}" exec --sandbox workspace-write --skip-git-repo-check -c approvals_reviewer=user -c memories.use_memories=false -c memories.generate_memories=false ' + $rootArg + '-C "{1}" ' + $schemaArg + '--output-last-message "{2}" < "{3}" 2> "{4}"') -f $codexCmd, $dirArg, $lastRun, $brief, $errFile, $SchemaFile

  # ══ native capture scope ══════════════════════════════════════════════════
  # 唯一任務：把 codex 跑完、把退出碼與兩條 stream 完整帶出來。
  # 在拿到退出碼之前，**任何**理由的提前中止都會讓 rc 契約塌成 1。
  # 與 codex-consult.ps1 的同名段落逐字對應；理由與實測見那裡的註解與
  # docs/exit-code-contract-plan-2026-08-19.md §2.1／§4.2。
  # ⚠️ 這是 POSIX 版 `set +e` … `code=${PIPESTATUS[0]}` … `set -e` 的平台翻譯。
  $prevEap = $ErrorActionPreference
  try {
    $ErrorActionPreference = 'Continue'
    Set-Variable -Name 'PSNativeCommandUseErrorActionPreference' -Value $false -Scope 0

    # -Quiet：只寫 log 不回灌 stdout(省 Claude context)；非 Quiet 維持逐行 echo
    & cmd.exe /d /s /c $inner | ForEach-Object {
      $line = [string]$_
      if (-not $Quiet) { $line }
      $stdoutLines.Add($line)
      # ⚠️ 不可用 -ErrorAction Stop：中止 pipeline 就抓不到 $LASTEXITCODE，rc 又會塌成 1。
      if ($transcriptErrors.Count -eq 0) {
        try { Add-Content -LiteralPath $log -Value $line -Encoding utf8 -ErrorAction Stop }
        catch { $transcriptErrors.Add("$_") }
      }
    }
    $code = $LASTEXITCODE       # pipeline 完整結束後**立刻**擷取
  }
  catch [System.Management.Automation.CommandNotFoundException] {
    # 只接這一型：其他例外（例如呼叫端下游丟的）代表 native 已經在跑，要照舊傳回呼叫端，不能報成沒啟動。
    # `& cmd.exe` 找不到是語句終止錯誤：沒有這個 catch，例外會連下面的 127 守衛一起跳過，
    # 腳本落到最後的 `exit $null` ＝ exit 0（2026-10-31 兩 host 實測）。
    $code = $null
    $nativeError = "$_"
  }
  finally {
    $ErrorActionPreference = $prevEap
    Remove-Variable -Name 'PSNativeCommandUseErrorActionPreference' -Scope 0 -ErrorAction SilentlyContinue
  }
  # ══ capture scope 結束 ════════════════════════════════════════════════════

  # ⚠️ 拿不到整數退出碼＝native 根本沒被啟動（典型原因：PATH 缺 System32，cmd.exe 找不到）。
  #    `exit $code` 會變成 **exit 0** —— 假成功。
  #    映射成 127（POSIX 的 command not found），與 POSIX 版天然行為一致。
  if ($null -eq $code -or -not ($code -is [int])) {
    [Console]::Error.WriteLine("EXEC_NATIVE_UNAVAILABLE: 無法取得 codex 的退出碼（native 很可能根本沒啟動，" +
      "例如 PATH 缺 System32 導致找不到 cmd.exe）" + $(if ($nativeError) { " -- $nativeError" } else { "" }) +
      "。**不得視為成功**。transcript: $log")
    $code = 127
  }
  if (Test-Path -LiteralPath $errFile) {
    try { $stderrText = [System.IO.File]::ReadAllText($errFile, (New-Object System.Text.UTF8Encoding $false)) }
    catch { if ($transcriptErrors.Count -eq 0) { $transcriptErrors.Add("讀取 stderr 暫存檔失敗: $_") } }
  }
  try {
    Add-Content -LiteralPath $log -Value "===== STDERR =====" -Encoding utf8 -ErrorAction Stop
    Add-Content -LiteralPath $log -Value $stderrText -Encoding utf8 -ErrorAction Stop
  }
  catch { if ($transcriptErrors.Count -eq 0) { $transcriptErrors.Add("逐字稿 stderr 區段寫入失敗: $_") } }
}
finally {
  Remove-Item -LiteralPath $brief -Force -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
}

# 本次最終回覆：有內容才算數；有 -OutFile 而且派工成功才交付過去。失敗也交付的話，會蓋掉同一路徑上次成功的結果。
# ⚠️ 這一段在擷取 $code 之後、裁決之前：一律 try/catch，不得讓例外把退出碼蓋成 1。
$lastOk = $false
try {
  if (Test-Path -LiteralPath $lastRun -PathType Leaf) {
    $lastOk = -not [string]::IsNullOrWhiteSpace([System.IO.File]::ReadAllText($lastRun))
  }
}
catch { $lastOk = $false }
$deliverErr = ''
if ($lastOk -and $outTarget -and $code -eq 0 -and $transcriptErrors.Count -eq 0) {
  try { [System.IO.File]::Copy($lastRun, $outTarget, $true) }
  catch {
    $deliverErr = "$($_.Exception.Message)"
    if (-not $deliverErr) { $deliverErr = '複製失敗（無訊息）' }
  }
}
# 錯誤訊息裡的「本次最終回覆在哪」：只指向確實是本次產物的檔，免得主線去讀不存在的檔或 -OutFile 的舊檔。
$lastNote = $(if ($lastOk) { $lastRun } else { '（本次沒有產生）' })
$staleNote = $(if ($outTarget) { ' -OutFile 目標 ' + $outTarget + ' 沒有更新；裡面若有內容，是先前留下的。' } else { '' })

if ($code -eq 0) {
  # codex 成功但逐字稿寫壞 → 不得回報成功。派工的逐字稿是後續驗收的唯一依據。
  if ($transcriptErrors.Count -gt 0) {
    [Console]::Error.WriteLine("EXEC_TRANSCRIPT_FAILED: codex 成功 (exit 0)，但逐字稿寫入失敗 -- " +
      $transcriptErrors[0] + " 。transcript(可能不完整): $log ; last message: " + $lastNote + $staleNote)
    exit 46
  }
  # codex 成功但沒有本次的最終回覆 → 不得回報成功：主線收工後靠它、git status 與完整變更驗收，缺件等於沒有驗收材料。
  if (-not $lastOk) {
    [Console]::Error.WriteLine('EXEC_LAST_MESSAGE_MISSING: codex 成功 (exit 0)，但沒有產生本次的最終回覆（' + $lastRun +
      ' 不存在或只有空白）。worker 可能已經改檔：先核對 git status／git diff 與逐字稿，不要直接重派。' + $staleNote +
      ' transcript: ' + $log)
    exit 46
  }
  if ($deliverErr) {
    [Console]::Error.WriteLine('EXEC_OUTFILE_FAILED: codex 成功 (exit 0)，本次最終回覆在 ' + $lastRun +
      '，但寫不進 -OutFile 目標 ' + $outTarget + ' -- ' + $deliverErr + ' 。' + $outTarget +
      ' 若有內容，是先前留下的。transcript: ' + $log)
    exit 46
  }
  Write-Output ("exec OK -- transcript: $log ; last message: $OutFile" + $rootNote)
} else {
  # 非零：原樣傳回退出碼，並附上本次有沒有最終回覆，以及 codex 自己的錯誤行。
  [Console]::Error.WriteLine("codex-exec: codex exited [$code]. transcript: $log" + (Get-TranscriptNote) +
    " ; last message: " + $lastNote + $staleNote + (Get-CodexErrorNote $stderrText))
}
exit $code
