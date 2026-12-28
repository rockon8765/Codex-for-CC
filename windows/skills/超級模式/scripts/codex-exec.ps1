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
.PARAMETER NoWorkerRules
  不要自動把 references\worker-rules.md（角色、寫入範圍、動作安全、分工）接在簡報前面。
.PARAMETER SingleAgent
  限定 worker 單人執行：多傳 --no-subagents。Codex CLI 不認得這個旗標時直接停下、不派工。
.EXAMPLE
  .\codex-exec.ps1 -Dir C:\proj -PromptFile <scratchpad>\task.txt
.NOTES
  派工一律用 run_in_background:true 跑本腳本（重任務常超過工具 10 分鐘上限）。
  全程輸出自動存 ~/.claude/super-mode-logs/codex_exec_<ts>.txt，段落依序是 DISPATCH、BASELINE（呼叫 codex
  之前就寫好）、CODEX OUTPUT、STDERR（codex 結束後才寫）、CHANGES（派工前後的檔案差異）。
  exec OK 只代表 codex 程序結束而且交回了最終回覆，不代表任務完成；退出碼也不反映 worker 說了什麼。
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
  [switch]$Quiet,   # 背景派工建議帶：stdout 只印摘要，逐字稿仍寫 log；收工後讀 _last.txt、檔案變動清單與完整變更
  [switch]$NoWorkerRules,
  [switch]$SingleAgent,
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

# 跑一個有時限的外部查詢（git、codex --help）。用 .NET Process 而不是 `&`：不碰 $LASTEXITCODE、不受呼叫端 preference
# 影響，也能逾時中止。啟動失敗或逾時丟例外，由呼叫端決定怎麼辦。$envVars 只影響這個子程序；值是 $null 代表拿掉那個變數。
function Invoke-Bounded([string]$file, [string]$arguments, [string]$cwd, [int]$timeoutSec, [hashtable]$envVars = @{}) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $file; $psi.Arguments = $arguments; $psi.WorkingDirectory = $cwd
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
  $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding $false
  foreach ($k in $envVars.Keys) {
    if ($null -eq $envVars[$k]) { $psi.EnvironmentVariables.Remove($k) } else { $psi.EnvironmentVariables[$k] = [string]$envVars[$k] }
  }
  $proc = [System.Diagnostics.Process]::Start($psi)
  try {
    $proc.StandardInput.Close()
    $so = $proc.StandardOutput.ReadToEndAsync(); $se = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($timeoutSec * 1000)) {
      try { $proc.Kill() } catch {}
      throw ('逾時 ' + $timeoutSec + ' 秒：' + [System.IO.Path]::GetFileName($file) + ' ' + $arguments)
    }
    if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($so, $se), 5000)) { throw '讀取輸出逾時' }
    return @{ Code = $proc.ExitCode; Out = $so.Result; Err = $se.Result }
  }
  finally { $proc.Dispose() }
}

# ══ 派工基準（2026-12-25）══ 派工前記下工作目錄的狀態，收工後列出差異。只供人核對：任何一步失敗都只印「無基準」，
# 不擋派工、不影響退出碼。分不出變更是誰做的：同一目錄有別人同時在改時，也會列進來。
# ⚠️ 不做 git add／write-tree 之類的快照：未追蹤的大檔會整份寫進 .git。
# 上限是為了大型原始數據資料夾；超出的部分明說沒比對到，不當成沒變。
$BASE_MAX_FILES = 20000      # 最多記幾個檔；放不下的資料夾整個跳過
$BASE_SCAN_SEC = 20          # 列檔時限
$BASE_HASH_FILE = 4MB        # 超過這個大小的檔只比大小與修改時間
$BASE_HASH_TOTAL = 128MB
$BASE_HASH_SEC = 10
$BASE_GIT_SEC = 30
$BASE_SHOW = 30              # 摘要最多列幾個路徑；完整清單在逐字稿

# 一個檔的紀錄：@{ Code=git 狀態碼; From=更名前的路徑; Len; Ticks; Hash; NoRead }。Len=-1 ＝不存在或不是檔案。
function New-FileRecord([string]$code, $info) {
  $r = @{ Code = $code; From = ''; Len = [long]-1; Ticks = [long]0; Hash = ''; NoRead = $false }
  if ($info -and $info.Exists) {
    $r.Len = $info.Length; $r.Ticks = $info.LastWriteTimeUtc.Ticks
    # 不讀內容的檔：雲端未下載的（Offline／RECALL_ON_OPEN／RECALL_ON_DATA_ACCESS，一讀就觸發下載），以及檔案連結（目標可能在外面、可能很大）。
    $r.NoRead = (([int]$info.Attributes -band 0x441000) -ne 0) -or (($info.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and [bool]$info.LinkType)
  }
  return $r
}
function Get-FileHashText([string]$path) {
  $fs = $null; $sha = $null
  try {
    $fs = New-Object System.IO.FileStream $path, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]'ReadWrite, Delete')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    return ([BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').Substring(0, 16)
  }
  catch { return '' }
  finally { if ($fs) { $fs.Dispose() }; if ($sha) { $sha.Dispose() } }
}

# ⚠️ 以路徑為鍵的字典（Files、Skipped）取成員一律寫 .PSBase.Keys／.PSBase.Values／.PSBase.Count：直接寫 .Keys 時，PowerShell 會先取
# 名為 KEYS 的那個檔（不分大小寫）的紀錄，比對就會丟例外或悄悄算錯。
# 列出 $root 底下的檔（由淺到深）。$skip＝不要進去的資料夾；放不下、逾時或讀不到的資料夾整個跳過並記在 Skipped。
# 不跟進 symlink／junction，也不看 .git。
function Get-FileScan([string]$root, $skip, [int]$max) {
  $files = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
  $skipped = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
  $queue = New-Object 'System.Collections.Generic.Queue[string]'
  $queue.Enqueue('')
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($queue.Count -gt 0) {
    $rel = $queue.Dequeue()
    if ($skip -and $skip.ContainsKey($rel)) { continue }
    if ($sw.Elapsed.TotalSeconds -gt $BASE_SCAN_SEC) { $skipped[$rel] = '列檔超過 ' + $BASE_SCAN_SEC + ' 秒'; continue }
    $hereFiles = New-Object 'System.Collections.Generic.List[object]'
    $hereDirs = New-Object 'System.Collections.Generic.List[string]'
    $why = ''
    try {
      $di = New-Object System.IO.DirectoryInfo $(if ($rel) { [System.IO.Path]::Combine($root, $rel) } else { $root })
      foreach ($it in $di.EnumerateFileSystemInfos()) {
        $name = $(if ($rel) { $rel + '\' + $it.Name } else { $it.Name })
        if ($it -is [System.IO.DirectoryInfo]) {
          if ($it.Name -ieq '.git') { continue }
          if (($it.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and $it.LinkType) { $skipped[$name] = '連結，不跟進'; continue }
          $hereDirs.Add($name)
        }
        else {
          $hereFiles.Add(@($name, (New-FileRecord '' $it)))
          if (($files.PSBase.Count + $hereFiles.Count) -gt $max) { $why = '檔案數超過上限 ' + $max; break }
        }
      }
    }
    catch { $why = '讀不到' }
    if ($why) { $skipped[$rel] = $why; continue }
    foreach ($f in $hereFiles) { $files[$f[0]] = $f[1] }
    foreach ($d in $hereDirs) { $queue.Enqueue($d) }
  }
  return @{ Files = $files; Skipped = $skipped }
}

# ⚠️ 以下的 git 在 Codex 沙箱外、以使用者的權限執行，而 repo 的設定可能是 worker 寫的（這次或上次派工留下的）：不得執行設定裡指定的指令。
#   - 一律經過 Invoke-SafeGit：--no-optional-locks 不改 index，也就不會觸發 post-index-change hook；關掉 fsmonitor。
#     GIT_NO_LAZY_FETCH：部分複製的 repo 缺物件時會自動去抓，用的 ssh 指令也來自設定。git 2.45 以前不認得，沒有作用。
#   - 跑 status 前停用所有 filter（Get-FilterOffEnv）。代價：Git LFS 這類檔的大小或時間變過，就會列成修改，即使內容相同。
#   - status 帶 --ignore-submodules=dirty：只比 submodule 指到哪個 commit，不進去跑 status；它的 .git 是 worker 換得掉的。
#   - 收工後先確認 git 目錄還是派工前那一個，才跑 status（見 Get-DirState）：-Dir 是 repo 的子目錄時，worker 可以在裡面建自己的 repo。
#   - 拿掉環境裡的 GIT_DIR、GIT_WORK_TREE、GIT_INDEX_FILE（例如從 git hook 啟動時會有）：只看 -Dir 所在的 repo。
$GIT_SAFE = '--no-optional-locks -c core.fsmonitor=false '
$GIT_NO_HEAD = '（還沒有 commit）'
function Invoke-SafeGit([string]$git, [string]$arguments, [string]$cwd, [hashtable]$envVars = @{}) {
  return Invoke-Bounded $git ($GIT_SAFE + $arguments) $cwd $BASE_GIT_SEC ($envVars + @{ GIT_NO_LAZY_FETCH = '1'; GIT_DIR = $null; GIT_WORK_TREE = $null; GIT_INDEX_FILE = $null })
}
# 停用 filter 的環境變數：用 GIT_CONFIG_* 蓋過 repo 的設定。使用者自己設的 GIT_CONFIG_* 接在前面，不蓋掉。
# 不用 -c 傳：filter 名稱可以含「=」，-c 會在那裡切斷，蓋到別的鍵。列不出設定就丟例外，呼叫端不會退回沒有防護的 status。
function Get-FilterOffEnv([string]$git, [string]$cwd) {
  # 列出全部再自己篩：git 的 --get-regexp 比對不到名稱含非法 UTF-8 位元組的設定，會漏列（2026-12-26 macOS 實測）。
  $r = Invoke-SafeGit $git 'config -z --name-only --list' $cwd
  if ($r.Code -ne 0) { throw ('git config 退出碼 ' + $r.Code) }
  $n = 0
  if ($env:GIT_CONFIG_COUNT -match '^\d{1,6}$') { $n = [int]$env:GIT_CONFIG_COUNT }
  $vars = @{}
  foreach ($k in $r.Out.Split([char]0)) {
    # 用 .* 不用 .+：filter 的名稱可以是空字串，列出來是「filter..clean」，git 照樣會執行。
    if ($k -cnotmatch '(?s)^filter\..*\.(clean|process|required)\z') { continue }
    # 非法位元組讀進來會變成替代字元，用這個名稱蓋不到原本的設定。
    if ($k.Contains([string][char]0xFFFD)) { throw 'git 設定裡有讀不出名稱的 filter' }
    $vars["GIT_CONFIG_KEY_$n"] = $k
    $vars["GIT_CONFIG_VALUE_$n"] = $(if ($k.EndsWith('.required', [StringComparison]::Ordinal)) { 'false' } else { '' })
    $n++
  }
  if ($vars.Count) { $vars['GIT_CONFIG_COUNT'] = [string]$n }
  return $vars
}
function Get-GitDirPath([string]$git, [string]$cwd) {
  $r = Invoke-SafeGit $git 'rev-parse --absolute-git-dir' $cwd
  if ($r.Code -ne 0) { throw ('git rev-parse 退出碼 ' + $r.Code) }
  return $r.Out.Trim()
}
# 索引裡的 submodule（mode 160000）。沒有變動的不會出現在 status 裡，要從索引找，才能列進「沒比對到」。
function Get-SubmodulePaths([string]$git, [string]$top) {
  $r = Invoke-SafeGit $git 'ls-files -s -z' $top
  if ($r.Code -ne 0) { throw ('git ls-files 退出碼 ' + $r.Code) }
  foreach ($l in $r.Out.Split([char]0)) {
    if ($l.StartsWith('160000 ', [StringComparison]::Ordinal)) { $l.Substring($l.IndexOf([char]9) + 1) }
  }
}
# 認得出是不是同一個資料夾：搬移不改建立時間，同名新建的會不同。不在或讀不到就回空字串。
function Get-DirId([string]$top, [string]$rel) {
  try {
    $p = [System.IO.Path]::Combine($top, $rel.Replace('/', '\'))
    if ([System.IO.Directory]::Exists($p)) { return [string][System.IO.Directory]::GetCreationTimeUtc($p).Ticks }
  }
  catch {}   # 5.1 遇到 Windows 不允許的檔名字元會丟例外
  return ''
}
# git 的 HEAD 與 status。逐檔列出未追蹤的檔。Warn＝status 印的警告：讀不到的資料夾（路徑太長、沒有權限）只在這裡看得到，退出碼仍是 0。
function Get-GitScan([string]$git, [string]$cwd, [string]$top) {
  $h = Invoke-SafeGit $git 'rev-parse --verify -q HEAD' $cwd
  $st = Invoke-SafeGit $git 'status --porcelain -z --untracked-files=all --ignore-submodules=dirty' $cwd (Get-FilterOffEnv $git $cwd)
  if ($st.Code -ne 0) { throw ('git status 退出碼 ' + $st.Code) }
  $files = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
  $parts = $st.Out.Split([char]0)
  for ($i = 0; $i -lt $parts.Count; $i++) {
    if ($parts[$i].Length -lt 4) { continue }
    $code = $parts[$i].Substring(0, 2); $path = $parts[$i].Substring(3)
    $info = $null
    try { $info = New-Object System.IO.FileInfo ([System.IO.Path]::Combine($top, $path.Replace('/', '\'))) } catch {}
    $twice = $null   # 移出索引但檔案還在的檔會列兩次（D 與 ??）：合併狀態碼，後一筆不蓋掉前一筆
    $both = $(if ($files.TryGetValue($path, [ref]$twice)) { $twice.Code + '+' + $code } else { $code })
    $files[$path] = New-FileRecord $both $info
    if ($code -match '[RC]' -and ($i + 1) -lt $parts.Count) { $i++; $files[$path].From = $parts[$i] }   # 更名／複製：下一格是來源路徑
  }
  $warn = @($st.Err -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ -replace '[\x00-\x1f\x7f-\x9f]', ' ' })
  return @{ Files = $files; Head = $(if ($h.Code -eq 0) { $h.Out.Trim() } else { $GIT_NO_HEAD }); Warn = $warn }
}

# $before 空＝派工前；收工時帶入派工前的狀態，沿用同一種模式與同一個範圍（worker 新建的 .git 不會讓它改跑 git）。
function Get-DirState([string]$cwd, $before) {
  if ($before) {
    if ($before.Mode -eq 'git') {
      if (-not [string]::Equals((Get-GitDirPath $before.Git $cwd), $before.GitDir, [StringComparison]::Ordinal)) {
        throw '工作目錄的 git 目錄換了，可能是 worker 在裡面 git init；為了安全沒有對它跑 git status'
      }
      $s = Get-GitScan $before.Git $cwd $before.Root
      return @{ Mode = 'git'; Root = $before.Root; Files = $s.Files; Head = $s.Head; Warn = $s.Warn; Skipped = $null; Subs = @(Get-SubmodulePaths $before.Git $before.Root) }
    }
    $s = Get-FileScan $cwd $before.Skipped ($before.Files.PSBase.Count + $BASE_MAX_FILES)
    return @{ Mode = 'files'; Root = $cwd; Files = $s.Files; Head = ''; Warn = @(); Skipped = $s.Skipped }
  }
  $state = $null; $why = '不是 git 目錄'
  if ($gitDir) {
    $why = 'git 用不了'          # 沒裝、safe.directory、.git 壞掉、逾時…
    $git = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($git) {
      try {
        $top = Invoke-SafeGit $git.Source 'rev-parse --show-toplevel' $cwd
        # 整個工作目錄都被 .gitignore 忽略時，git status 什麼都看不到，改用檔案清單。
        $ign = Invoke-SafeGit $git.Source 'check-ignore -q .' $cwd
        if ($ign.Code -eq 0) { $why = '工作目錄被 .gitignore 忽略' }
        elseif ($top.Code -eq 0 -and $top.Out.Trim()) {
          $rootPath = $top.Out.Trim().Replace('/', '\')
          $s = Get-GitScan $git.Source $cwd $rootPath
          $state = @{ Mode = 'git'; Root = $rootPath; Files = $s.Files; Head = $s.Head; Warn = $s.Warn; Skipped = $null; Git = $git.Source; GitDir = (Get-GitDirPath $git.Source $cwd); Subs = @(Get-SubmodulePaths $git.Source $rootPath) }
          $state.SubIds = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
          foreach ($p in $state.Subs) { $state.SubIds[$p] = Get-DirId $rootPath $p }
        }
      }
      catch { $state = $null }
    }
  }
  if (-not $state) {
    if ([System.IO.Path]::GetPathRoot($cwd) -eq $cwd) { throw '工作目錄是磁碟根，範圍太大' }
    $s = Get-FileScan $cwd $null $BASE_MAX_FILES
    if ($s.Skipped.ContainsKey('')) { throw ('工作目錄頂層' + $s.Skipped['']) }
    $state = @{ Mode = 'files'; Root = $cwd; Files = $s.Files; Head = ''; Warn = @(); Skipped = $s.Skipped; Why = $why }
  }
  $left = [long]$BASE_HASH_TOTAL; $sw = [System.Diagnostics.Stopwatch]::StartNew(); $plain = 0
  foreach ($k in $state.Files.PSBase.Keys) {
    $r = $state.Files[$k]
    if ($r.Len -lt 0) { continue }
    if (-not $r.NoRead -and $r.Len -le $BASE_HASH_FILE -and $r.Len -le $left -and $sw.Elapsed.TotalSeconds -lt $BASE_HASH_SEC) {
      $left -= $r.Len
      $r.Hash = Get-FileHashText ([System.IO.Path]::Combine($state.Root, $k.Replace('/', '\')))
    }
    if (-not $r.Hash) { $plain++ }
  }
  $state.Plain = $plain
  return $state
}

# 收工後的雜湊，每個檔最多算一次。不讀內容的檔（見 New-FileRecord）、時限用完或讀不到時回空字串，並計入沒比內容的檔數。
function Get-NewHash($new, [string]$full, $ctx) {
  if (-not $new.ContainsKey('NewHash')) {
    $new.NewHash = $(if (-not $new.NoRead -and $ctx.Sw.Elapsed.TotalSeconds -lt (2 * $BASE_HASH_SEC)) { Get-FileHashText $full } else { '' })
    if (-not $new.NewHash) { $ctx.Plain++ }
  }
  return $new.NewHash
}
# 派工前後都在的檔有沒有變。派工前算過雜湊而且大小相同才重算；否則看大小與修改時間。
function Test-FileChanged($old, $new, [string]$full, $ctx) {
  if ($old.Len -ne $new.Len) { return $true }
  if ($old.Hash) {
    $h = Get-NewHash $new $full $ctx
    if ($h) { return ($h -ne $old.Hash) }
  }
  return ($old.Ticks -ne $new.Ticks)
}
# 已從索引移除、檔案還在（git rm --cached）。DU、DD 是合併衝突，不算。
function Test-IndexOnly($r) { return ($r.Code -match '^D ' -and $r.Len -ge 0) }
# 派工前後的更名：git 的 R／C 是和 HEAD 比，不代表 worker 這次搬了哪一個檔，所以靠檔案本身認——來源、大小、修改時間與內容都相同。
# 沒有雜湊可比的檔（派工前沒算，或收工後讀不到）只看前三項。
# $arrived＝這次列成「更名或複製」的目的檔 @{ Key; Rec; Full }；$vanished＝派工前在、現在不見或換成別的檔的路徑；$old＝派工前的紀錄。
# 回傳認得出是被搬走的路徑。同樣條件的檔不見得比出現的多，就分不出哪一個被搬走：都不算，寧可多列刪除。
function Get-MoveKey([string]$from, $r) { return ($from + '|' + $r.Len + '|' + $r.Ticks) }
function Get-MovedPaths($arrived, $vanished, $old, $ctx) {
  $here = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
  $lost = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
  $lostBy = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)   # Key → 雜湊（沒算的是空字串）→ 檔數
  $keys = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)
  $byHash = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)   # Key → 雜湊 → 檔數
  $short = New-Object System.Collections.Hashtable ([StringComparer]::Ordinal)    # Key → 靠內容對不上、要拿讀不到的檔來補的數量
  foreach ($x in $arrived) {
    if (-not $here.ContainsKey($x.Key)) { $here[$x.Key] = New-Object 'System.Collections.Generic.List[object]' }
    $here[$x.Key].Add($x)
  }
  foreach ($k in $vanished) {
    # From：派工前就更名過，這次又改名。未追蹤的檔只是和來源同名，不拿檔名當來源。
    $keys[$k] = @(@($(if ($old[$k].Code -ne '??') { $k }), $old[$k].From) | Where-Object { $_ } | ForEach-Object { Get-MoveKey $_ $old[$k] })
    foreach ($x in $keys[$k]) {
      $lost[$x] = 1 + [int]$lost[$x]
      if (-not $lostBy.ContainsKey($x)) { $lostBy[$x] = @{} }
      $h = [string]$old[$k].Hash; $lostBy[$x][$h] = 1 + [int]$lostBy[$x][$h]
    }
  }
  foreach ($k in $vanished) {
    foreach ($x in $keys[$k]) {
      # 有雜湊的只和內容相同的爭；沒有雜湊的分不出內容，兩邊都算。
      $need = $(if ($old[$k].Hash) { [int]$lostBy[$x][$old[$k].Hash] + [int]$lostBy[$x][''] } else { $lost[$x] })
      if (-not $here.ContainsKey($x) -or $here[$x].Count -lt $need) { continue }
      $same = $here[$x].Count
      if ($old[$k].Hash) {
        if (-not $byHash.ContainsKey($x)) {
          $byHash[$x] = @{}
          foreach ($f in $here[$x]) { $h = Get-NewHash $f.Rec $f.Full $ctx; $byHash[$x][$h] = 1 + [int]$byHash[$x][$h] }
          $short[$x] = 0
          foreach ($h in $lostBy[$x].Keys) { if ($h) { $short[$x] += [Math]::Max(0, $lostBy[$x][$h] - [int]$byHash[$x][$h]) } }
        }
        $same = [int]$byHash[$x][$old[$k].Hash]
        # 收工後讀不到內容的檔只能抵一次：總數夠、又補得滿全部的缺才算數，不然兩份內容不同的檔會拿同一個去抵。
        if ($here[$x].Count -ge $lost[$x] -and [int]$byHash[$x][''] -ge $short[$x]) { $same += [int]$byHash[$x][''] }
      }
      if ($same -ge $need) { $k; break }
    }
  }
}
# 回傳 @{ Lines=每個變動一行; Add; Mod; Del; Other; Hints=怎麼看沒列出的變動; Notes=沒比對到什麼; Warn=git 警告全文 }
function Compare-DirState($b, $a) {
  $lines = New-Object 'System.Collections.Generic.List[string]'
  $notes = New-Object 'System.Collections.Generic.List[string]'
  $hints = New-Object 'System.Collections.Generic.List[string]'
  $n = @{ Add = 0; Mod = 0; Del = 0; Other = 0 }
  $ctx = @{ Sw = [System.Diagnostics.Stopwatch]::StartNew(); Plain = [int]$b.Plain }
  # 路徑一律用 Ordinal 比：-ceq、-ne、-ccontains 會把組成不同的 Unicode 檔名當成同一個，-ccontains 檔案多時也慢。
  $newSet = { , (New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)) }
  $movedFrom = & $newSet   # 派工前就已更名：舊檔名本來就不在了
  foreach ($f in $b.Files.PSBase.Values) { if ($f.Code -match 'R' -and $f.From) { [void]$movedFrom.Add($f.From) } }
  $isThere = { param($p) [System.IO.File]::Exists([System.IO.Path]::Combine($b.Root, $p.Replace('/', '\'))) }
  $arrived = New-Object 'System.Collections.Generic.List[object]'
  $replaced = New-Object 'System.Collections.Generic.List[string]'   # 派工前就有別的檔、這次被更名來的檔接手的路徑
  $arrivedFrom = & $newSet
  $cleanLost = & $newSet   # 派工前沒有修改（不在 status 裡）、這次不見了的更名來源
  $subs = & $newSet   # submodule，衝突中的也在內；這次才移出索引的，只有派工前的清單看得到
  foreach ($side in @($b, $a)) { foreach ($p in $side.Subs) { [void]$subs.Add($p) } }
  # submodule 移出索引後，status 除了 sub 還會多一筆未追蹤的 sub/（裡面有 .git）。還是派工前那個資料夾就不是新增；
  # 搬走或刪掉後在原路徑新建的，資料夾不同，照樣算新增。
  $subName = {
    param($p)
    if ($p.EndsWith('/', [StringComparison]::Ordinal)) {
      $sub = $p.Substring(0, $p.Length - 1)
      if ($b.SubIds -and $b.SubIds[$sub] -and $b.SubIds[$sub] -eq (Get-DirId $b.Root $sub)) { return $sub }
    }
    return $p
  }
  $noteSource = { param($p) if ($p -and -not $b.Files.ContainsKey($p) -and -not $movedFrom.Contains($p) -and -not (& $isThere $p)) { [void]$cleanLost.Add($p) } }
  foreach ($k in $a.Files.PSBase.Keys) {
    $new = $a.Files[$k]
    $full = [System.IO.Path]::Combine($a.Root, $k.Replace('/', '\'))
    $old = $null
    $known = $b.Files.TryGetValue($k, [ref]$old)
    $unindexed = (Test-IndexOnly $new) -and -not ($known -and (Test-IndexOnly $old))   # 這次才移出索引
    $sameFrom = $known -and [string]::Equals($old.From, $new.From, [StringComparison]::Ordinal)
    $caseOnly = [string]::Equals($new.From, $k, [StringComparison]::OrdinalIgnoreCase)   # 只差大小寫的更名：新舊檔名在這裡是同一個鍵
    if ($known) {
      $changed = Test-FileChanged $old $new $full $ctx
      # 檔案沒動，git 卻改說它是某個檔更名來的：是那個來源這次不見了，不是這次更名。
      if (-not $changed -and ($sameFrom -or -not $caseOnly)) {
        & $noteSource $new.From
        # 內容沒變、只有狀態碼變（例如被 git add）：不說成修改。
        if ($unindexed) { $n.Other++; $lines.Add('移出 git 索引，檔案還在  ' + $k) }
        else {
          $what = @($(if ($old.Code -cne $new.Code) { $old.Code + ' → ' + $new.Code }), $(if ($old.From -and $new.From -and -not $sameFrom) { '更名來源 ' + $old.From + ' → ' + $new.From })) | Where-Object { $_ }
          if ($what) { $n.Other++; $lines.Add('只有 git 狀態改變（' + ($what -join '，') + '）  ' + $k) }
        }
        continue
      }
    }
    elseif ($b.Mode -eq 'files') { $n.Add++; $lines.Add('新增  ' + $k); continue }
    if (-not $known -and $new.Len -lt 0 -and $movedFrom.Contains($k)) { continue }
    # 派工前就已更名的檔，來源路徑前後相同：這次的變動是改內容或刪除，不是更名。
    $renamed = $new.From -and -not $sameFrom
    # 合併衝突中的檔被刪掉，狀態碼仍是 UU 之類，沒有 D；衝突的 submodule 資料夾還在，不算。
    $gone = ($known -and $old.Len -ge 0) -or ($new.Code -match 'D|U|AA' -and -not ($subs.Contains($k) -and [System.IO.Directory]::Exists($full)))
    if ($new.Len -lt 0 -and $gone) {
      $n.Del++; $lines.Add('刪除  ' + $k + $(if ($renamed) { '（由 ' + $new.From + ' 更名而來）' } else { '' }))
      & $noteSource $new.From   # 更名後又刪掉：派工前就在的是原檔名
    }
    elseif ($renamed) {
      $n.Other++; $lines.Add('更名或複製  ' + $new.From + ' → ' + $k)
      if ($new.Len -ge 0) { $arrived.Add(@{ Key = (Get-MoveKey $new.From $new); Rec = $new; Full = $full }); [void]$arrivedFrom.Add($new.From) }
      if ($known -and $changed -and $old.Len -ge 0) { $replaced.Add($k) }
    }
    elseif ($unindexed -and -not $known) { $n.Other++; $lines.Add('移出 git 索引，檔案還在  ' + $k) }
    elseif (-not $known -and (& $subName $k).Length -lt $k.Length) {
      $sub = & $subName $k
      if (-not $a.Files.ContainsKey($sub)) { $n.Mod++; $lines.Add('修改  ' + $sub) }   # 連移除都 commit 了，status 只剩這一筆
    }
    elseif (-not $known -and $new.Code -match '[?A]') { $n.Add++; $lines.Add('新增  ' + $k) }
    else {
      $n.Mod++
      $lines.Add('修改  ' + $k + $(if ($known -and $b.Mode -eq 'git') { '（派工前就有未提交的變更' + $(if ($unindexed) { '；這次另外移出 git 索引' } else { '' }) + '）' } else { '' }))
    }
  }
  foreach ($from in $cleanLost) {
    if (-not $arrivedFrom.Contains($from)) { $n.Del++; $lines.Add('刪除  ' + $from) }   # 有新的目的檔時，上面已列成更名
  }
  $moved = & $newSet
  if ($arrived.Count) {
    $vanished = @($b.Files.PSBase.Keys | Where-Object { $b.Files[$_].Len -ge 0 -and -not $a.Files.ContainsKey($_) -and -not (& $isThere $_) })
    foreach ($p in @(Get-MovedPaths $arrived ($vanished + $replaced.ToArray()) $b.Files $ctx)) { [void]$moved.Add($p) }
  }
  foreach ($k in $replaced) {
    if ($moved.Contains($k)) { continue }   # 原本的檔搬到別處了，上面已列成更名
    $caseOnly = [string]::Equals($a.Files[$k].From, $k, [StringComparison]::OrdinalIgnoreCase)
    $n.Mod++; $lines.Add('修改  ' + $k + '（派工前就有未提交的變更' + $(if ($caseOnly) { '' } else { '；原內容可能被更名來的檔蓋掉' }) + '）')
  }
  $sources = & $newSet
  foreach ($f in $a.Files.PSBase.Values) { if ($f.From) { [void]$sources.Add($f.From) } }
  foreach ($k in $b.Files.PSBase.Keys) {
    if ($a.Files.ContainsKey($k)) { continue }
    if ($moved.Contains($k)) { continue }   # 上面已列成更名
    $there = & $isThere $k
    # 派工前未追蹤、又不是檔案的是資料夾（巢狀 repo 列成 nest/，git add 後改列 nest）：資料夾還在就不是刪除。
    # 只看這一種：派工前是檔案、現在變成同名資料夾的，原本的檔還是不在了。
    if (-not $there -and $b.Files[$k].Code -eq '??' -and $b.Files[$k].Len -lt 0) {
      $nestDir = [System.IO.Path]::Combine($b.Root, $k.Replace('/', '\'))
      $there = [System.IO.Directory]::Exists($nestDir)
      # 結尾有 / 的是巢狀 repo：資料夾還在、裡面的 .git 不見了，就不是「改回 HEAD 或已 commit」。讀不到不算不見。
      $noRepo = $false
      if ($there -and $k.EndsWith('/', [StringComparison]::Ordinal)) {
        try { [void][System.IO.File]::GetAttributes([System.IO.Path]::Combine($nestDir, '.git')) }
        catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { $noRepo = $true }
        catch {}
      }
      # 排最前面：裡面的檔會改列新增，可能多到把它擠出摘要。
      if ($noRepo) { $n.Del++; $lines.Insert(0, '刪除  ' + $k + '（裡面的 .git 不見了，已經不是 repo；資料夾還在）'); continue }
    }
    # 派工前就不在了，這次只是 git 把它認成更名的來源。
    if (-not $there -and $b.Files[$k].Len -lt 0 -and ($sources.Contains($k) -or ($b.Files[$k].From -and $sources.Contains($b.Files[$k].From)))) { continue }
    if (-not $there -and ($b.Mode -eq 'files' -or $b.Files[$k].Code -eq '??' -or $b.Files[$k].Len -ge 0)) { $n.Del++; $lines.Add('刪除  ' + $k) }
    elseif ($b.Mode -eq 'git') { $n.Other++; $lines.Add('不再是未提交變更（改回 HEAD 或已 commit）  ' + $k) }
    else { $n.Other++; $lines.Add('結果不明（收工後沒掃到）  ' + $k) }
  }
  if ($b.Head -ne $a.Head) {
    $n.Other++; $lines.Insert(0, 'HEAD 改變  ' + $b.Head + ' → ' + $a.Head)
    if ($a.Head -ne $GIT_NO_HEAD) {
      $hints.Add('HEAD 變了，commit 裡的變動不算在上面的數字：用 git ' + $(if ($b.Head -ne $GIT_NO_HEAD) { 'diff --no-ext-diff --no-textconv --stat ' + $b.Head + ' ' + $a.Head } else { 'log --no-ext-diff --no-textconv --stat' }) +
        ' 看（從派工前記下的根目錄跑，見 orchestration「審查時怎麼跑 git」）。')
    }
  }
  $warn = @()
  if ($b.Mode -eq 'git') {
    $notes.Add('.gitignore 忽略的檔')
    # 巢狀 repo 與 submodule 的內容一律沒看（見 Get-GitScan 上面的安全說明）；在 status 裡只是一個資料夾，看得到的只有狀態碼。
    $nested = @(@($a.Files.PSBase.Keys | Where-Object { $a.Files[$_].Len -lt 0 -and $a.Files[$_].Code -notmatch 'D|U|AA' } | ForEach-Object { & $subName $_ }) + @($subs) | Select-Object -Unique)
    if ($nested.Count) { $notes.Add('巢狀 repo／submodule 的內容：' + (@($nested | Select-Object -First 5) -join '、') + $(if ($nested.Count -gt 5) { '…' } else { '' })) }
    $warn = @(@($b.Warn) + @($a.Warn) | Where-Object { $_ } | Select-Object -Unique)
    if ($warn.Count) { $notes.Add('git status 有警告，那些地方可能沒看到：' + (@($warn | Select-Object -First 5 | ForEach-Object { $_.Substring(0, [Math]::Min(200, $_.Length)) }) -join '、') + $(if ($warn.Count -gt 5) { '…' } else { '' })) }
  }
  else {
    $dirs = @($b.Skipped.PSBase.Keys | ForEach-Object { $_ + '（' + $b.Skipped[$_] + '）' }) +
      @($a.Skipped.PSBase.Keys | Where-Object { -not $b.Skipped.ContainsKey($_) } | ForEach-Object { $_ + '（收工後' + $a.Skipped[$_] + '）' })
    if ($dirs.Count) { $notes.Add([string]$dirs.Count + ' 個資料夾：' + (@($dirs | Select-Object -First 5) -join '、') + $(if ($dirs.Count -gt 5) { '…' } else { '' })) }
  }
  if ($ctx.Plain) {
    # 派工前算過雜湊、這次讀不到的要點名：內容可能變了，上面卻沒列。
    $unread = @($a.Files.PSBase.Keys | Where-Object { $a.Files[$_].ContainsKey('NewHash') -and -not $a.Files[$_].NewHash })
    $names = $(if ($unread.Count) { '（派工前比得到、這次讀不到的：' + (@($unread | Select-Object -First 5) -join '、') + $(if ($unread.Count -gt 5) { '…' } else { '' }) + '）' } else { '' })
    $notes.Add([string]$ctx.Plain + ' 個檔只比大小與修改時間，沒比內容' + $names)
  }
  return @{ Lines = $lines; Add = $n.Add; Mod = $n.Mod; Del = $n.Del; Other = $n.Other; Hints = $hints; Notes = $notes; Warn = $warn }
}
function Format-BaseLine([string]$path, $r) {
  return ($r.Code + "`t" + $r.Len + "`t" + $(if ($r.Ticks) { ([datetime]$r.Ticks).ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '-' }) +
    "`t" + $(if ($r.Hash) { $r.Hash } else { '-' }) + "`t" + $path)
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

# 固定的 worker 規則接在簡報前面（2026-12-25）：實際派工的簡報常沒照範本寫，規則放在範本裡送不到 worker。
# 規則檔讀不到只警告、照原簡報派工。
$rulesState = '關閉（-NoWorkerRules）'
if (-not $NoWorkerRules) {
  $rulesFile = [System.IO.Path]::Combine($PSScriptRoot, '..', 'references', 'worker-rules.md')
  $rules = ''
  try { $rules = (Read-TextSmart ([System.IO.Path]::GetFullPath($rulesFile))).Trim() } catch { $rules = '' }
  if ($rules) {
    if ($SingleAgent) { $rules += "`n- **本次限定單人執行**：不開子代理，全部自己做。" }
    $p = $rules + "`n`n---`n`n" + $p
    $rulesState = '已附上'
  }
  else {
    $rulesState = '沒附上（找不到或讀不到規則檔）'
    [Console]::Error.WriteLine('EXEC_WORKER_RULES_MISSING: 讀不到 ' + $rulesFile + '，改用原簡報派工（worker 不會收到固定規則）。')
  }
}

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

# -SingleAgent：Codex CLI 0.179.0 起才有 --no-subagents，舊版會直接報參數錯誤。先問 --help；不支援或問不到就停，
# 不默默改成可開子代理的派工。
$soloArg = ''
if ($SingleAgent) {
  $help = ''
  try { $help = (Invoke-Bounded (Join-Path $env:SystemRoot 'System32\cmd.exe') ('/d /s /c ""' + $codexCmd + '" exec --help"') $env:SystemRoot 60).Out }
  catch { throw "-SingleAgent：查不到 codex exec --help，無法確認有沒有 --no-subagents -- $_ 。**尚未呼叫 codex**。" }
  if ($help -notmatch '(?m)^\s*--no-subagents\b') {
    throw "-SingleAgent：這版 Codex CLI 沒有 --no-subagents（0.179.0 起才有），無法限定單人執行。**尚未呼叫 codex**。請更新 CLI，或拿掉 -SingleAgent。"
  }
  $soloArg = '--no-subagents '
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
$code = $null; $nativeMissing = $false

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
$rootArg = ''; $rootOverride = 'no'; $instrRoot = 'unknown'; $cwdAbs = $null; $gitDir = $null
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

# 派工資訊與基準在呼叫 codex **之前**就寫進逐字稿：程序被強殺時才留得住。任何失敗都不擋派工。
$base = $null; $baseErr = ''
try {
  if (-not $cwdAbs) { throw '-Dir 不存在或不是一般資料夾' }
  $base = Get-DirState $cwdAbs $null
}
catch { $base = $null; $baseErr = "$($_.Exception.Message)" }
try {
  $head = New-Object 'System.Collections.Generic.List[string]'
  $head.Add('===== DISPATCH =====')
  $head.Add('started: ' + (Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz'))
  $head.Add('cwd: ' + $(if ($cwdAbs) { $cwdAbs } else { $Dir }))
  $head.Add('last message: ' + $lastRun)
  $head.Add('worker rules: ' + $rulesState + ' ; single agent: ' + $(if ($SingleAgent) { 'yes' } else { 'no' }))
  $head.Add('===== BASELINE =====')
  if ($base) {
    $head.Add('mode: ' + $base.Mode + ' ; root: ' + $base.Root + $(if ($base.Mode -eq 'git') { ' ; HEAD: ' + $base.Head } else { '（' + $base.Why + '）' }) + ' ; entries: ' + $base.Files.PSBase.Count)
    if ($base.Skipped) { foreach ($k in $base.Skipped.PSBase.Keys) { $head.Add('skipped: ' + $k + '（' + $base.Skipped[$k] + '）') } }
    foreach ($w in $base.Warn) { $head.Add($w) }
    $head.Add("git`tsize`tmtime(UTC)`tsha256(前16碼)`tpath")
    foreach ($k in $base.Files.PSBase.Keys) { $head.Add((Format-BaseLine $k $base.Files[$k])) }
  }
  else { $head.Add('無基準：' + $baseErr) }
  $head.Add('===== CODEX OUTPUT =====')
  Add-Content -LiteralPath $log -Value $head -Encoding utf8 -ErrorAction Stop
}
catch { if ($base) { $base = $null; $baseErr = "基準寫不進逐字稿：$($_.Exception.Message)" } }
# 走 stderr：stdout 留給摘要。主線沒等到完成通知時，靠這一行的時間戳查 codex 還在不在（orchestration「失敗 runbook」）。
[Console]::Error.WriteLine('codex-exec: 開始派工 -- transcript: ' + $log)

try {
  # stderr 導到獨立檔(編號佔位符 {4})；不可用 2>&1(會回灌 stdout)。$LASTEXITCODE 仍是 codex 退出碼。
  # $schemaArg 為空時 {5} 不出現、多帶的 -f 參數無害；有值時併入 --output-schema "{5}"
  # memories 隔離(2026-07-10)：Codex 全域 config 開了 [memories]。派工關掉 memories 讀寫是為
  # (a)可重現：worker 只依本簡報行事，不受過往記憶漂移影響；(b)斷閉環：不把本專案實作細節寫進
  # 全域 memories，否則下次同專案 consult 讀到→反方獨立性被污染。與 consult 對稱處理。
  # 審核者固定 user（2026-12-23）：Codex 0.180.0 起 workspace-write 沒指定審核者時預設自動審查，可能核准 worker 在
  # 沙箱外執行（實測檔案寫到 -Dir 之外）。headless 沒有人可按，固定 user ＝ 這類請求立即被拒，與 0.179.0 以前相同。
  # 用 -c 不用 --approvals-reviewer：舊版 CLI 不認得新旗標會直接失敗；-c 新舊都行，只多印一行棄用警告。
  # $rootArg（專案指示根，見上方）與 $soloArg（-SingleAgent）沒有大括號、不佔 -f 編號；空字串時本行與加入前逐位相同。
  $inner = ('"{0}" exec --sandbox workspace-write --skip-git-repo-check -c approvals_reviewer=user -c memories.use_memories=false -c memories.generate_memories=false ' + $soloArg + $rootArg + '-C "{1}" ' + $schemaArg + '--output-last-message "{2}" < "{3}" 2> "{4}"') -f $codexCmd, $dirArg, $lastRun, $brief, $errFile, $SchemaFile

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
    $code = 127; $nativeMissing = $true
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

# 收工後與基準比對。已經拿到 $code，也已寫完 STDERR 段；這裡的任何失敗都只影響摘要文字，不碰退出碼與 $transcriptErrors。
# 要排在交付 -OutFile 之前，免得本腳本自己寫的檔被列成變動。
$changeLines = New-Object 'System.Collections.Generic.List[string]'
if ($nativeMissing) { }        # codex 沒啟動，不可能有變動
elseif ($base) {
  try {
    $diff = Compare-DirState $base (Get-DirState $cwdAbs $base)
    $how = $(if ($base.Mode -eq 'git') { 'git status 派工前後比對' + $(if ($base.Root -ne $cwdAbs) { '，路徑從 ' + $base.Root + ' 起算' } else { '' }) } else { $base.Why + '，檔案清單派工前後比對' })
    if ($diff.Lines.Count) {
      $changeLines.Add('檔案變動（' + $how + '）：新增 ' + $diff.Add + '、修改 ' + $diff.Mod + '、刪除 ' + $diff.Del + $(if ($diff.Other) { '、其他 ' + $diff.Other } else { '' }))
    }
    else { $changeLines.Add('檔案變動（' + $how + '）：比對範圍內沒有變動') }
    try { Add-Content -LiteralPath $log -Value (@('===== CHANGES =====') + @($changeLines) + @($diff.Lines) + @($diff.Hints) + @($diff.Notes | ForEach-Object { '沒比對到：' + $_ }) + @($diff.Warn)) -Encoding utf8 -ErrorAction Stop; $rest = '個見逐字稿的 CHANGES 段' }
    catch { $rest = '個沒列出，而且清單寫不進逐字稿，請自行核對' }
    foreach ($l in @($diff.Lines | Select-Object -First $BASE_SHOW)) { $changeLines.Add('  ' + $l) }
    if ($diff.Lines.Count -gt $BASE_SHOW) { $changeLines.Add('  …另外 ' + ($diff.Lines.Count - $BASE_SHOW) + ' ' + $rest) }
    foreach ($l in $diff.Hints) { $changeLines.Add($l) }
    if ($diff.Notes.Count) { $changeLines.Add('沒比對到：' + ($diff.Notes -join '；')) }
  }
  catch { $changeLines.Clear(); $changeLines.Add("檔案變動：收工後比對失敗（$($_.Exception.Message)），派工前的基準在逐字稿") }
}
else { $changeLines.Add('檔案變動：無基準（' + $baseErr + '），請自行核對') }

# 本次最終回覆：有內容才算數；有 -OutFile 而且派工成功才交付過去。失敗也交付的話，會蓋掉同一路徑上次成功的結果。
# ⚠️ 這一段在擷取 $code 之後、裁決之前：一律 try/catch，不得讓例外把退出碼蓋成 1。
$lastOk = $false; $lastText = ''
try {
  if (Test-Path -LiteralPath $lastRun -PathType Leaf) {
    $lastText = [System.IO.File]::ReadAllText($lastRun)
    $lastOk = -not [string]::IsNullOrWhiteSpace($lastText)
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
    foreach ($l in $changeLines) { [Console]::Error.WriteLine($l) }
    exit 46
  }
  # codex 成功但沒有本次的最終回覆 → 不得回報成功：主線收工後靠它、git status 與完整變更驗收，缺件等於沒有驗收材料。
  if (-not $lastOk) {
    [Console]::Error.WriteLine('EXEC_LAST_MESSAGE_MISSING: codex 成功 (exit 0)，但沒有產生本次的最終回覆（' + $lastRun +
      ' 不存在或只有空白）。worker 可能已經改檔：先核對 git status／git diff（跑法見 orchestration「審查時怎麼跑 git」）與逐字稿，不要直接重派。' + $staleNote +
      ' transcript: ' + $log)
    foreach ($l in $changeLines) { [Console]::Error.WriteLine($l) }
    exit 46
  }
  if ($deliverErr) {
    [Console]::Error.WriteLine('EXEC_OUTFILE_FAILED: codex 成功 (exit 0)，本次最終回覆在 ' + $lastRun +
      '，但寫不進 -OutFile 目標 ' + $outTarget + ' -- ' + $deliverErr + ' 。' + $outTarget +
      ' 若有內容，是先前留下的。transcript: ' + $log)
    foreach ($l in $changeLines) { [Console]::Error.WriteLine($l) }
    exit 46
  }
  Write-Output ("exec OK -- transcript: $log ; last message: $OutFile" + $rootNote)
  Write-Output '程序：codex 已結束，退出碼 0。這只代表程序跑完，不代表任務完成。'
  # worker 的話原樣引用、每行加「  | 」，不判讀、也不會和本腳本的行混在一起。太長時留頭尾並說明省略多少。
  if ($SchemaFile) { Write-Output 'worker 自述：最終回覆是 JSON（-SchemaFile），請讀 last message 檔。' }
  elseif (-not $Quiet) { Write-Output 'worker 自述：見上方輸出，未經核對。' }
  else {
    $say = ($lastText -replace '\r\n?', "`n" -replace '[\x00-\x08\x0b-\x1f\x7f-\x9f]', ' ').Trim()
    $cut = $say.Length - 3500
    if ($say.Length -gt 4000) { $say = $say.Substring(0, 2500) + "`n…（中間省略 $cut 字，全文在 last message 檔）…`n" + $say.Substring($say.Length - 1000) }
    Write-Output 'worker 自述（原文，未經核對；開頭寫已完成，後面仍可能有缺項）：'
    foreach ($l in ($say -split "`n")) { Write-Output ('  | ' + $l) }
  }
  foreach ($l in $changeLines) { Write-Output $l }
  Write-Output ('worker 規則：' + $rulesState + $(if ($SingleAgent) { '；限定單人執行（已傳 --no-subagents）' } else { '' }))
  Write-Output '還沒驗：驗收條件、測試結果，以及 worker 的說法是否屬實。本腳本都沒有檢查。'
} else {
  # 非零：原樣傳回退出碼，並附上本次有沒有最終回覆，以及 codex 自己的錯誤行。
  [Console]::Error.WriteLine("codex-exec: codex exited [$code]. transcript: $log" + (Get-TranscriptNote) +
    " ; last message: " + $lastNote + $staleNote + (Get-CodexErrorNote $stderrText))
  foreach ($l in $changeLines) { [Console]::Error.WriteLine($l) }
}
exit $code
