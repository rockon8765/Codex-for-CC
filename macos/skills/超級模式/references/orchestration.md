# 超級模式 — Codex 指揮細節與範本（macOS）

SKILL.md 的 §2 / §3 / §3.5 / §5、收尾與失敗處理的詳細範本與程序。用到才讀。

> **授權告示**：本檔 §2、§3、§3.5、§5 有部分規則改寫自 OpenAI codex-plugin-cc v1.0.5–v1.0.6（Apache-2.0），已中譯並修改。逐欄出處與修改說明在 Codex-for-CC repo 根目錄（https://github.com/rockon8765/Codex-for-CC）的 THIRD_PARTY_NOTICES.md 第 1.2 節；授權全文與上游歸屬見同處的 LICENSE 與 NOTICE。

> **三層分工（同一條規則只有一個維護來源）**：
> **SKILL.md ＝ 前置條件**：動手前非知道不可的規則與門檻。核心規則、續行規則與指令速查放在最前面，因為對話壓縮後只會重掛檔案開頭。
> **hook／腳本的訊息 ＝ 當下的復原指令**：撞到時才需要，帶實際工具名與路徑。照訊息做會繞圈的情況列在本檔 §3.5「復原表」。
> **本檔 ＝ 理由、gate 規則、範本與範例**：用到才讀。gate 逐條的字面比對案例、已知誤擋與驗證紀錄在 Codex-for-CC checkout 的 `docs/super-mode-maintainer-reference.md`（安裝副本不含 `docs/`）；本檔提到的 backlog ID 指 checkout 的 `docs/backlog.md`。
> 其他層最多留一句摘要加指向；要改就改維護來源。
> **各平台的實作狀態（哪個平台已有哪個功能）以 [README「功能差距」](https://github.com/rockon8765/Codex-for-CC/blob/main/README.md#功能差距各平台實作狀態) 段為準**，不在 SKILL 或本檔另記一份。

## §2 AGENTS.md 生成（共用規範層 → Codex）

> **AGENTS.md 載入註記**：在支援 AGENTS.md 載入的 session 中，若工作目錄及其上層都沒有 `CLAUDE.md`／`.claude/CLAUDE.md`／`CLAUDE.local.md`，預設會在 session 開始載入每一層的 `AGENTS.md`（也含 `.claude/AGENTS.md`）作為專案指示；使用者層的 `~/.claude/CLAUDE.md` 不算這項檢查。因此在符合此條件的 repo 生成 AGENTS.md，worker 的「不得做架構決策」等限制也會被 Claude orchestrator 自己讀到；workspace-write worker 也能改寫這個檔。載入哪些檔由 `/config` 的 **Project instructions** 決定（預設 `claude-md-or-agents-md`；設 `claude-md` 只讀 CLAUDE.md；設 `claude-md-and-agents-md` 則有 CLAUDE.md 也會一併載入 AGENTS.md）。這是指示載入方向改變的影響，尚未 live 重現；見[官方文件](https://code.claude.com/docs/en/memory#agents-md)與 backlog [`CC-AGENTS-MD`](https://github.com/rockon8765/Codex-for-CC/blob/main/docs/backlog.md#CC-AGENTS-MD)。

第一次要派 Codex 時，從共用規範層**單向生成** repo 根目錄的 `AGENTS.md`（不要雙向手抄，必 drift）。只放精選共用規範，不是整包 skill。
**若 repo 已有 AGENTS.md**：不要整檔覆蓋 — 只維護 `<!-- SUPER-MODE:START -->` … `<!-- SUPER-MODE:END -->` 標記區塊，其餘內容原封不動。範本：

```markdown
<!-- SUPER-MODE:START（由 Claude 單向生成，勿手改此區塊） -->
# AGENTS.md（給 Codex 的共用規範）

## 專案領域
<一兩句：這個 repo 在做什麼、關鍵領域知識>

## Coding style
<語言、格式工具、命名、不可變/錯誤處理等專案慣例>

## 測試與驗收
<測試指令、覆蓋率要求、什麼叫「完成」>

## Commit 格式
<type: description；attribution 是否關閉>

## 限制
以下限制在你收到的訊息以「# 超級模式 worker 規則」（`codex-exec` 自動附上）或「## 任務：」開頭時適用；與簡報衝突時以簡報為準。
- 不得做架構決策，也不得改寫 spec／AC／非目標。
- **只動任務簡報列出的路徑；簡報沒列時，只動完成任務必須改的檔**。需要超出這個範圍 → 回 `BLOCKED:`，不得自行擴張，其餘部分照常完成。
- 缺脈絡先用唯讀工具查；查不到且會影響上述契約 → 回 `BLOCKED: <缺的那一個決定>`，不要自行假設。
- 未經任務簡報明確授權，不得 commit／push／deploy／publish、刪資料、跑 migration、全域安裝或對外發送。
<!-- SUPER-MODE:END -->
```

**既有專案要不要重新生成**：看標記區塊的「## 限制」段，沒提到「# 超級模式 worker 規則」就是舊版。舊版只認「## 任務：」開頭，而 `codex-exec` 會在簡報前面附上 worker 規則，觸發句對不上，限制就不會生效；下次派工前重新生成標記區塊（區塊外的內容不動）。

**非 git 專案以子目錄派工時**：Codex 預設只認 `.git` 當專案根，找不到就只載入 cwd 的 AGENTS.md，專案根這份（含上面的 `## 限制`）會漏載，外表看不出差別。自動附上的 worker 規則與任務簡報的固定核心另外帶了寫入範圍、動作安全與決策邊界，但 coding style、測試與領域規範只在 AGENTS.md。先在專案根放空檔 `.codex-project-root`：`codex-exec.sh`／`codex-consult.sh` 從 `-d` 往上找到它，就單次加 `-c project_root_markers=[".git",".codex-project-root"]`；`-C` 仍是 `-d`，不改 `~/.codex/config.toml`。成功摘要會印 `cwd`、`instructions root` 與 `project_root_markers override`：`instructions root` 是預期的指示根，`none (cwd only)` 代表往上找不到標記，專案根的 AGENTS.md 不會載入。這只是預期值，不是實際載入的證明；限制與實測紀錄見 [README「已知的坑」](https://github.com/rockon8765/Codex-for-CC/blob/main/README.md#已知的坑血淚換來的)。

## §3 任務簡報格式（派工）

**固定規則由腳本送**：`codex-exec.sh` 會把 `references/worker-rules.md`（角色、寫入範圍、動作安全、分工、macOS 沙箱限制）接在每份簡報前面，不靠簡報照範本寫；要改這些規則就改那個檔，不要在簡報重抄。檔案讀不到時印 `EXEC_WORKER_RULES_MISSING`、照原簡報派工。`--no-worker-rules` 關閉自動附加，這時簡報要自己寫動作安全（至少寫明不得 commit、不得刪除既有資料、不得安裝套件）。規則檔不放輸出格式，因為帶 `-s` 時最終回覆只能是 JSON。

**子代理**：預設可以分工，但同一個檔案只由一個代理寫，交回前由主 worker 彙整核對。這裡說的是 Codex worker 自己的子代理；Claude 的子代理仍然不寫檔、也不呼叫 Codex（SKILL 核心規則第 4、5 條）。任務不適合分工（多處改同一個檔、要逐步互相依賴）時帶 `--single-agent`，腳本會多傳 `--no-subagents`，worker 就沒有開子代理的工具（Codex CLI 0.180.0 實測）。CLI 不認得這個旗標（早於 0.179.0）時，腳本在呼叫 codex 前以 exit 2 停下；使用者的 Codex 設定若開了 `features.multi_agent_v2`，這個旗標無效。

**macOS worker 沙箱做不到的事**：預設設定下，綁定本機連接埠（含 127.0.0.1）、啟動瀏覽器或其他圖形程式、查程序（`ps`、`pgrep`）、寫 `-d` 以外的位置（含垃圾桶；系統暫存目錄可寫）可能失敗，越權請求也會立即被拒。需要這些的步驟由主線先做或事後補驗，不要寫成 worker 的驗收條件。移交主線不保證一定能跑：瀏覽器測試還要看當下有沒有可用的工具、過不過得了 gate。

每個交給 Codex 的步驟，產一份**自足**簡報。下面是**固定核心** —— 寫入範圍、決策邊界、分工與授權、AC、完成判準、驗證這幾格不可省略：

```
## 任務：<步驟名>
- 規格依據：<spec 檔:章節>——唯一權源，本簡報不得與它牴觸
- 目標檔案（寫入範圍）：<明確路徑清單>——**只准改這些**；需要動別的檔案 → 回 BLOCKED，不得自行擴張
- 要做什麼：<具體、可驗收的終態>
- 驗收條件（逐條編號 AC-1、AC-2…）：<測試通過 / 行為符合 / lint 乾淨>；完成後 Codex 自審 + 跑測試 + lint，並回報自審結論
- 決策邊界：不得改寫 spec／AC／非目標；不得自行決定公開行為、API/schema、資料格式、依賴、migration、安全邊界或架構。
- 授權內裁量：只有當各選項對**全部 AC 的可觀察結果等價**、且都在寫入範圍內，才可自選並繼續——取「鄰近程式慣例 + 最小 diff + 不引入新依賴」者，並在回報註明選了哪個。其餘一律 BLOCKED。
- 缺少脈絡：repo 事實先用唯讀工具查；查不到且會影響上述契約 → 回 `BLOCKED: <缺的那一個決定>`（單一、具體）。
- 分工與授權：<可開子代理（預設）／限定單人執行（派工帶 `--single-agent`）>；額外授權：<無，或逐項寫明，例如「可安裝套件 X」>。角色、動作安全、分工與沙箱限制的固定規則已由 `codex-exec` 附在前面，這裡只寫本次的例外。規則或 skill 步驟互相衝突而使某條 AC 無法達成時，該 AC 回 BLOCKED。
- 工具持續性：在上述 spec／寫入範圍／安全限制內，只要再一次工具呼叫能實質推進某條 AC 或降低必要的不確定性就繼續；拿到空白或部分結果換一種策略重試。不得藉此擴大需求，也不得原樣無限重試。
- 完成判準：逐條 AC 回報 PASS / FAIL / UNVERIFIED / BLOCKED ＋證據；**全部明列 AC 為 PASS 才可宣稱完成**。上面各格要求回 BLOCKED 時（要動寫入範圍外的檔案、缺少必要決定、涉及未授權動作），只把受影響的 AC 標為 BLOCKED 並列出所缺的決定，其餘不依賴它的 AC 照常完成；不得自行更換交付成果，寫入範圍、決策邊界與動作安全的限制不因此放寬。不要去找 AC 以外的新工作。
- 輸出合約：回報分「已驗證事實」與「推論/假設」兩段，最高價值的結論放最前面。另列「改動檔案」（新增／修改／刪除的完整路徑，沒有就寫無）與「還缺什麼」（沒做、沒驗、要別人決定的事，沒有就寫無）；還有缺項時，第一句不得寫已完成。
- 收工前自驗：跑本次任務指定的測試/lint 指令，把輸出末尾貼進回報；沒跑＝未完成。
```
（驗收條件內建「Codex 自審」→ 第一道審查花 Codex 額度、不花 Claude。）

**選配欄位**（依任務型態加掛；上面的固定核心不可改成選配）：

| 任務型態 | 加掛 |
|---|---|
| 純診斷（唯讀，不派 workspace-write） | 「不得寫檔」＋「列出至少兩個競爭假設，並說明哪個證據能區分它們」 |
| 動到外部 API／依賴升級／安全公告 | 「分開列出：觀察到的事實／推論／未決」＋「重要主張附出處，優先一手來源」 |
| 要貼大段 context（spec 全文、log、外部文件） | **只有這種情況**才用 XML 圈起來（`<spec>…</spec>`）；短欄位維持 Markdown |

**寫 brief 時自己 lint 這五條：**
1. **一次只派一件事**——不相關的工作拆成多次派工，別把「審查＋修＋更新文件」塞同一份。
2. **沒有輸出合約＝沒有驗收**——「調查一下再回報」是最常見的失敗簡報。
3. **別用「想仔細一點／think harder」代替更好的合約**——要提品質先收緊 AC 與驗證規則，不是加 reasoning。
4. **有 placeholder ≠ 任務明確**——`<要做什麼>` 填成「處理一下 X」照樣是 vague task。
5. **別要求沙箱做不到的步驟**——清單見上方「macOS worker 沙箱做不到的事」；寫成前置條件時 worker 會照規矩停下，整輪白跑。

> **設計理由**：「授權內裁量」只在各選項對全部 AC 的可觀察結果等價時才成立——放寬成「低風險歧義可自行續行」等於授權 worker **解讀規格契約**。`codex exec` 是**單輪背景任務**，沒有「停下來問 Claude」這回事，所以缺脈絡的正確語義是回 `BLOCKED` 而非提問；簡報也不設進度回報欄位——背景執行＋逐字稿落地已覆蓋。派工簡報以上方固定核心為底，官方 `codex:gpt-5-4-prompting` 的 recipe 範本不適用——其檔頭「診斷／修復類預設 write mode」與 SKILL §1 spec-first 相衝。`codex-exec` 走 stdin 純文字、路徑上沒有 XML parser，所以只有大段附件才用 XML 圈起來（見上表）。

派工方式（擇一）：
1. **Codex CLI 可用** → 先確認有 20 分鐘內諮詢憑證（exec 受 gate 攔，沒憑證會被擋）。第一次派工到某個目錄前，先照下面「審查時怎麼跑 git」第 1 步記下根目錄。用 Write 工具把簡報寫進 scratchpad（gate 豁免路徑），用 Bash 工具跑 `scripts/codex-exec.sh -d <repo> -f <brief> -q -o <本次專用路徑>`，**一律 `run_in_background: true`**（重任務常超過前景時限）。逐字稿存 `~/.claude/super-mode-logs/codex_exec_<ts>.txt`，最終回覆落地 `codex_exec_<ts>_last.txt`（`--output-last-message`，`-o` 可另存一份，只在派工成功時寫入，失敗時該檔不動；`-s <schema.json>` 可讓最終回覆符合固定 JSON schema、好機器驗收）。帶 `-s` 時，簡報的「輸出合約」那一格改寫成以該 schema 為輸出格式：最終回覆只輸出符合 schema 的 JSON，不保留兩段式分段，「改動檔案」與「還缺什麼」要有對應欄位。收工後照下面「交回後怎麼核對」；逐字稿只在驗收證據不足、退回重做或除錯時抽段讀。
2. **無 CLI** → 把 `references/worker-rules.md` 與簡報一起輸出給使用者，貼到 Codex 執行。

### 交回後怎麼核對
`exec OK` 只代表 codex 程序以 0 結束，而且交回了最終回覆。腳本不判讀 worker 說了什麼，worker 說沒完成也是 `exec OK`。

**先讀摘要**：帶 `-o <檔>` 時讀 `<檔>.report.txt`；沒帶時在背景工作的 stdout（失敗時在 stderr）。完成通知只給退出碼，不會帶到摘要。
- 報告一開始就寫成「尚未收尾（可能仍在執行，也可能已中斷）」，收尾時整份換掉，成功或失敗都換。第二行 `run:` 是本次識別碼，和逐字稿檔名的時間戳相同；對不上就不是這次的報告。
- 每次派工用不同的 `-o`。兩次平行派工共用同一個時，回覆與報告可能來自不同次。
- `-o` 指進專案目錄時，報告也會留在專案裡；建議放 scratchpad。
- 同名的檔不是派工報告、是符號連結，或已換成別次派工的，腳本就不覆寫，在 stderr 印 `EXEC_REPORT_UNAVAILABLE`，退出碼不變。

摘要分三塊看：
- **worker 自述**：stdout 裡每行以 `  | ` 開頭的是原話，未經核對；報告不重抄，直接讀 `-o`。要讀完整段，開頭寫「已完成」、後面才列缺項的情況實際發生過；摘要註明省略時，去讀 last message 全文。沒帶 `-q` 時原話就在上方輸出，帶 `-s` 時只在 last message 檔。
- **檔案變動**：派工前後的比對，與 worker 自己列的「改動檔案」互相對照；對不上就查清楚。派工失敗時也有。
- **還沒驗**：AC 與測試一律由 orchestrator 核對。

基準在呼叫 codex 之前就記下；完整差異在逐字稿的 `CHANGES` 段：

| 工作目錄 | 怎麼比 | 看不到什麼 |
|---|---|---|
| git | HEAD 與 `git status --porcelain`（逐檔列未追蹤的檔）；派工前就有未提交變更的檔另比大小與時間 | `.gitignore` 忽略的檔；巢狀 repo／submodule 的內容（一律不進去看，因為它們的 git 設定 worker 改得到）；標成 `skip-worktree`／`assume-unchanged` 的檔 |
| 非 git（或 git 用不了、整個目錄被忽略、git 頂層是家目錄或它的上層） | 檔案清單的大小、mtime、ctime，比新增、修改、刪除；`cp -p` 這類保留舊時間的複製也看得到 | 內容有沒有真的不同；超過 100 萬個項目或 60 秒（收工後放寬）而放不下的資料夾；符號連結指到的內容；`.git`；空資料夾 |

- **非 git 目錄沒有 `git diff`**：先看檔案變動清單，再直接打開清單上的檔，逐條對 AC；清單外但簡報要求產出的檔也要確認存在。基準不留舊內容，需要還原或逐行比對的檔，派工前自己先複製一份。
- 只比大小與時間、不算雜湊：內容沒變、只碰過時間的檔也會列成「修改」。大小與修改時間都沒變、只有 ctime 變的另外計數，多半是權限、屬性或雲端同步，但也可能是改完又把時間改回去。
- 摘要的「沒比對到」不是「沒變」，那些範圍要自己查。
- 顯示「無基準」時（例如 `-d` 是磁碟根或家目錄、頂層就超過上限、找不到 node）照樣派工，這次沒有清單可對，改用 worker 列的檔案與修改時間核對。
- 顯示「收工後比對失敗」時也一樣自行核對，括號裡是原因：工作目錄頂層讀不到或走訪逾時、基準檔壞了，或工作目錄的 git 目錄在派工期間換了（worker 在裡面建了自己的 repo；這時照下面「審查時怎麼跑 git」第 4 步停下）。退出碼與 `-o` 不受影響。
- git 目錄比對時停用了所有 filter，以免執行 worker 寫進 git 設定的指令。代價是 Git LFS 這類檔只要大小或時間變過，就可能列成修改，即使內容相同。
- `-d` 不要包含 `~/.claude/super-mode-logs/`（例如把 `~/.claude` 當 `-d`）：基準放在那裡，就是因為預設沙箱寫不到；`-d` 包含它時，worker 改得到基準，比對結果不能信，上面的防護也會失效。
- worker 自己 commit 時，commit 裡的變動不算在數字裡，摘要會給出 `git diff --stat` 指令，同樣從記下的根目錄跑。
- **分不出是誰改的**：比對只看派工前後的差異。使用者、同步軟體、別的 session 或平行派工同時在改同一目錄時，也會列進來，不能全算成 worker 的改動。

### 審查時怎麼跑 git
交回後的 git 在沙箱外、以使用者的權限執行，而 git 設定可以指定要執行的指令（filter、fsmonitor、hook、textconv）。worker 建得出自己的 repo，也換得掉 submodule 的 `.git`；在那裡跑 `git status` 或 `git diff`，就會執行它寫的指令。所以看完變更之前，git 一律照下面跑：

1. **第一次派工到某個目錄之前**，記下它的根目錄與 git 目錄，和重派紀錄寫在同一處；平行派工時每個 worktree 各記一份：
   ```bash
   git -C <-d 的目錄> rev-parse --show-toplevel --absolute-git-dir
   ```
   失敗就記「非 git」。之後只用這份紀錄，不用派工後才查到的值，也不用摘要或 `BASELINE` 段的 `root`：再次派工時，那可能已經是 worker 建的 repo。
2. **只從記下的根目錄跑**，不在 `-d` 子目錄、submodule 或巢狀 repo 裡跑：
   ```bash
   git -C <根> -c core.hooksPath=/dev/null -c core.fsmonitor=false status --untracked-files=all --ignore-submodules=dirty
   git -C <根> -c core.hooksPath=/dev/null -c core.fsmonitor=false diff --no-ext-diff --no-textconv --ignore-submodules=dirty
   ```
   看已 staged 的變更時，第二條加 `--cached`；只看統計加 `--stat`；限定檔案時在最後加 `-- <路徑>`。gate 放行這些寫法。根目錄路徑含空白時 `-C "<根>"` 會被擋，改成 `cd "<根>" && git -c …`。記的是「非 git」時，就算現在看得到 `.git` 也不跑 git，照檔案變動清單核對。
3. **submodule 與巢狀 repo 裡的檔直接打開看**：上面的指令只看得到 submodule 指到哪個 commit。worker 說改了裡面的檔，或任務碰得到那裡時，開檔核對；摘要把 submodule 列在「沒比對到」只表示沒看，不表示沒變。
4. **git 目錄換了就停**：摘要寫「工作目錄的 git 目錄換了」，或重跑第 1 步的指令、結果和紀錄不同時，不在那個目錄跑其他 git 指令，也不再派工到那裡，先回報使用者，附上新的 git 目錄在哪、它的 `config` 檔寫了什麼（用 Read 打開）。第 1 步的指令不會執行設定裡的指令，可以放心重跑。
   - 兩個值都要比。worker 的設定可以把根目錄指回原處，只有 git 目錄會不同。
   - 沒看到 `.git` 不代表沒換：把 `HEAD`、`objects`、`refs`、`config` 直接放在目錄裡，git 就會當成 repo。
   - 摘要只比同一次派工的前後，沒有這個警告不代表沒換過。無基準、派工失敗、中途中止，或要再派工到同一個目錄時，先重跑第 1 步的指令來比。
5. **仍然擋不住的**：
   - 根目錄自己的 git 設定引用工作樹裡的檔或腳本時（例如 `include.path`、`includeIf`，或 filter 的指令是 repo 裡的腳本），上面的旗標關不掉 filter。第一次派工前用 `git -C <根> config --list --show-origin --name-only` 看一次（只列名稱，免得把權杖印進對話）；有 `include.path`、`includeif.<條件>.path` 或 filter 時，再用 `git -C <根> config --get-all <名稱>` 看值（`--get` 只會顯示最後一個）。指向工作樹裡的檔或腳本，就不跑 git，直接開檔核對；條件目前不成立或檔案還不存在也一樣，因為 worker 可以之後才建那個檔。相對路徑的起點不一樣：`include.path` 與 `includeIf` 從那個設定檔所在的目錄算起，filter 的指令則在工作樹的根目錄執行，所以 `~/.gitconfig` 裡寫 `./clean` 也是指到工作樹裡。
   - 驗收測試、建置與 commit hook 本來就會執行工作樹裡的程式，看完變更再跑。上面的旗標只用在審查；使用者授權的 commit 照常跑，不停用 hook。
   - IDE、桌面 app 與 shell 提示字元會自己在目錄裡跑 git，這裡管不到。

### 逾時與長跑（細節）
規則在 SKILL §3；這裡是例外與時限。
- **前景逾時會自動轉背景**，完成後通知。不會轉背景的情況：設了 `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`，或以 `--bare` 執行；這時逾時直接停。
- **背景指令的時限只套用在 unattended session**（`-p`、Agent SDK、CI、cloud）：預設 30 分鐘，或 `run_in_background` 時帶的 `timeout`（最多 2 小時）；前景逾時才轉入背景的指令從轉入起算；以文字 prompt 執行的 `-p` 兩者預設都是 10 分鐘；環境變數只能調高。terminal、Desktop app、VS Code 不受這個時限約束。
- 前景子代理裡轉入背景的指令，會在該子代理結束時一併停掉。Claude Code 退出時會要求背景指令停止，1.5 秒後仍在跑就強殺。
- consult 的耗時依 Codex 端模型與 effort 而定；`ultra` 下通常超過 6 分鐘的前景 timeout，所以預期會轉背景。「一律背景跑」是未裁決的提案（backlog E13），目前不採用。

### 派工前置 — 確認 Codex 版本與能力面
跑 `scripts/codex-check.sh`：比對 `codex --version` 與 `npm view @openai/codex version`、印出 UP-TO-DATE / BEHIND / AHEAD / CURRENT / UNKNOWN 判定、做 read-only smoke test，並把能力面（外掛/MCP/features/hooks/依賴旗標）與 `~/.claude/.codex-check-baseline` 做機器 diff、漂移時醒目警示。外掛清單要連線抓完整的遠端目錄，Codex 自己的目錄快取（3 小時）過期時約 2 到 4 分鐘（2026-12-24 macOS 實測約 220 秒），時限 240 秒；MCP 與 features 各 60 秒。逾時或遠端目錄抓不到都標成「查詢失敗」並繼續往下跑。遠端目錄抓不到多半是連線問題，稍後重跑即可；逾時則是清單太大或網路太慢，中止時不留快取，照原樣重跑多半一樣：設環境變數 `CODEX_CHECK_LIST_TIMEOUT_SEC`（1 到 9999 秒，會同時換掉外掛與 MCP／features 兩個時限）調高後再跑，例如 `CODEX_CHECK_LIST_TIMEOUT_SEC=500 <路徑>/codex-check.sh`，工具的前景 `timeout` 也要跟著調高（上限 600000ms），更久就用背景跑。超級模式開著時，前面加了賦值就不走免憑證放行，要先有憑證。**24 小時內查過會略過 smoke、直接回上次結果**（能力面盤點仍每次都跑；存 `~/.claude/.codex-check-last`；smoke 失敗會刪快取，壞掉的 codex 不會被舊快取報成 OK；版本變更自動作廢），`-f` 強制重查。**BEHIND＝中性情報、不是更新指令**：新版可能造成參數/外掛/行為漂移，要不要更新由使用者決定（更新 global 工具屬系統變更，**先問使用者**）：`npm install -g @openai/codex@latest`。**更新後必重跑 `codex-check.sh -f`**、檢視漂移警示，確認符合預期再以 `--update-baseline` 接受（唯一更新途徑；等 smoke 通過才落檔，結果看輸出行 `UPDATE_BASELINE=OK / REFUSED / NOT_APPLIED`——被拒回 exit 2，但 smoke 失敗 passthrough 也可能是 2，勿只看 exit code）。唯一有問題的段是 hooks「無法判定」（例如 `config.toml` 只剩空的 `[hooks.state]`）、而且已有 baseline 時，其他段照常更新，hooks 沿用舊值並標成未確認：哨兵是 `UPDATE_BASELINE=OK（hooks 未確認…）`，在 hooks 恢復可判定之前，每次盤點都列為 UNKNOWN，代表 hooks 沒有被接受，要另外人工確認。壞了就 `npm install -g @openai/codex@<舊版>` 釘回去。

## §3.5 advice-gate 諮詢簡報範本

**每里程碑一份簡報，批次列出本里程碑所有待決問題**（別每個小判斷各發一次，見 SKILL §3.5 節奏）：

```
你是對抗式第二審查者，不是執行者。請挑戰我的假設。
這次諮詢只查證、不動手：不得執行未經授權的外部操作（例如寄信、封存或改標信件、建立或修改文件／頁面／行事曆／自動化），工具不要求核准也一樣。
- 里程碑目標：<這個里程碑要交付什麼>
- 現況 / 數據：<關鍵事實>
- 待執行動作（逐項裁決）：
  A1. <動作與範圍、我的初判與理由>
  A2. <動作與範圍；依賴 A1>
- 一般討論題（給意見就好，不算裁決）：
  Q1. <候選方案 A / B、我的初判與理由>
  Q2. <風險 / 審查重點：…>
請：(1) 每個待執行動作各標 `ALLOW` 或 `BLOCK`；標 `BLOCK` 的要寫解除條件（我能自行核實的具體條件，寫不出來就寫「須重問」），並列出依賴它、因此也不能做的動作。(2) 逐題指出我漏掉或高估的點、各給單一排序建議、明說你和我哪裡不同。
反方規則：(a) 攻擊面優先——往「昂貴失敗」找：資料遺失、權限/認證、競態、rollback 不可行、空狀態、版本/介面漂移；不挑 style。(b) 每個 finding 必答四問：什麼會壞？為何此路徑脆弱？影響多大？具體怎麼改？(c) 校準——一個強 finding 勝過多個弱的；判斷安全就直說，不准硬湊反對。(d) 事實紀律——推論要標注「推論」；勿把我方敘述當已驗證證據，以 repo 現況為準。
你的最終回覆第一行必須是 `ALLOW: <20 字內理由>` 或 `BLOCK: <20 字內理由>`，之前不得有任何字元。這一行是整體摘要：任何一個待執行動作是 `BLOCK`，第一行就寫 `BLOCK`；沒有待執行動作時，針對整體方向裁決。第二行起照上面的要求逐題寫出分析，不要只回一行。
```

簡報**一律用 Write 工具寫進 scratchpad**，理由有二，都是實際會被擋的路徑：
1. **為什麼是 scratchpad**：它在 gate 豁免路徑內；shell 寫檔**不在**豁免內，用 shell 產簡報會被擋成繞圈。
2. **為什麼不用 inline `-p`**：簡報含 `;` `|` `&` 等標點時，會被 gate 的指令解析誤判成串接指令。`-p` 已 deprecated（stage 1：仍可跑但出警告；同時給 `-p` 與 `-f` 直接報錯），一律用 `-f`。

用 Bash 工具跑 `scripts/codex-consult.sh -d <repo> -f <brief.txt>`（設定 `--sandbox read-only --ephemeral`，但不等於完全隔離，見下方「諮詢權限界線」；timeout 360000ms）。Claude 統合後決定；逐字稿自動存 `~/.claude/super-mode-logs/codex_consult_<ts>.txt`。

**諮詢權限界線**（維護來源在這裡，SKILL §3.5 只留摘要；追蹤項是 backlog `EXECPOLICY-ALLOW-INHERIT` 與 `CONNECTOR-EXPOSURE`）：consult 設定了 `--sandbox read-only --ephemeral`，但這不代表整體唯讀，也不代表只存取你給的證據。
- **sandbox 只約束受沙箱保護的指令**：使用者 execpolicy `.rules` 裡命中 `decision="allow"` 的指令會在沙箱外執行（機制見下一段）。
- **不能由 `--sandbox read-only` 推論 MCP／apps／hooks 的外部副作用受到同樣限制**：consult 與一般 `codex exec` 一樣，會載入使用者 `~/.codex/config.toml` 的 MCP server 與帳號 app（connector），工具核准不受 `--sandbox read-only` 影響。下列工具可免核准執行（讀碼推論，未 live 驗證）：① 預設 `auto` 下標為唯讀（`readOnlyHint: true`）的 MCP／帳號 app 工具；② 預設 `auto` 下同時標 `destructiveHint: false` 與 `openWorldHint: false` 的工具（Codex 0.180.0），其中有會改變狀態的操作，例如封存 Gmail、在 Notion 建頁；③ 使用者設為 `approval_mode = "approve"` 或在互動版按過「永遠允許」而持久化核准的工具，也可能改變狀態（例如在瀏覽器執行任意程式碼）。`gmail.send_email` 標為 `openWorldHint: true`，不屬於②，`auto` 下仍需核准。所以簡報範本固定寫明不得執行未經授權的外部操作；要不要停用個別 app 由使用者決定。其餘需核准的工具在審核者為預設 `user` 時會被拒。
- **approval 跟隨使用者的 Codex 設定**：`codex exec` 採用設定的 approval，不強制 `never`，wrapper 也不覆寫核准政策（只固定審核者，見下一條）。Windows 維護機（`config.toml` 沒有 `approval_policy` 行）的有效值是 `on-request`：banner 印 `approval: on-request`，stderr 帶一則 human-approval 警告，需要人類審核的請求立即被拒。
- **諮詢與派工都固定人工審核**：Codex 0.180.0 起，`workspace-write` 沒指定審核者時預設改成自動審查，可能核准 worker 在沙箱外執行（2026-12-23 Windows 實測：檔案寫到 `-d` 之外）。`codex-exec.sh` 與 `codex-consult.sh` 因此固定帶 `-c approvals_reviewer=user`，這類請求仍立即被拒；繞過腳本直接跑 `codex exec` 就沒有這層保護。它管不到既有的例外：execpolicy `allow`、Codex 的 PermissionRequest hook，以及 MCP／app 自己的核准設定仍可放行。
- 所以 consult 不只可讀 repo，實際能力取決於使用者的 Codex 設定，skill 本身不限制這些工具。驗收時實測過帳號 connector MCP 會註冊、工具目錄含寫入操作（checkout 的 `docs/ACCEPTANCE-capability-boundary-2026-09-14.md`）；認證後能否實際呼叫、敏感讀取與外部寫入仍未驗，上述核准行為依讀碼、未 live 驗證。

execpolicy 的 `prefix_rule` 是 **argv 前綴比對**——允許的前綴後面附加任意參數仍判 `allow`，前綴本身不同才不命中（`codex execpolicy check` 0.162.1 在 Windows 維護機實測；比對邏輯不分平台）。所以一條 allow 的實際放行面是「以該前綴開頭的所有指令」，不是字面上那一條；consult 命中它就在沙箱外執行（macOS live 證實，codex-cli 0.156.1）。要判斷某條指令會不會被放行，用 `codex execpolicy check --resolve-host-executables --rules <rules 檔> <argv…>`——它是純評估器，不會執行該指令。**旗標別省**：runtime 會開啟主機可執行檔解析（Codex 0.162.1 讀碼），以路徑呼叫的程式（含 `./python3`）會依檔名回退比對——例如 allow `python3 --version` 時，`<任意路徑>/python3 --version` 也判 `allow`，repo 內若有同名腳本就會在沙箱外執行；rules 若以 `host_executable(name="python3", paths=[…])` 限定路徑，清單外的路徑就不經回退命中；但**裸名 `python3` 仍直接比對第一個 token、不檢查清單**，所以它收窄不了裸名規則——要保留沙箱外版本查詢，改用工作區無法改寫的完整路徑規則。不加旗標時同一指令顯示不命中，會低估放行面。（回退比對與 `host_executable` 的行為依 Codex 0.162.1 讀碼；評估器先在 Windows 實測，之後在 macOS 以 codex-cli 0.163.0 實測，前綴比對、以路徑呼叫的回退（`./python3` 在 cwd 沒有該檔時也判 `allow`，評估時不會執行它）、`host_executable` 收窄與裸名不檢查清單、不加旗標顯示不命中，都與上文相同。Windows 版另會先去掉 `.exe`／`.cmd` 等可執行副檔名，非 Windows 平台沒有這一步（macOS 實測 `python3.exe` 與 `.cmd` 形式都不命中）。macOS 上 runtime 的回退比對與 `host_executable` 行為仍未實測。）

**首行裁決是鑄證契約**（維護來源在這裡，SKILL §3.5 只留摘要）：超級模式的每一次里程碑諮詢（不只是不可逆動作前那次）都會鑄造憑證，而鑄證判準（Windows／macOS 共用的 `lib/consult-answer.js`）要求回覆第一行符合 `^(ALLOW|BLOCK)\s*:`——大小寫敏感，動詞與冒號之間允許空白，例如 `ALLOW :` 也算（以實作為準）。codex 進程 exit 0 但回覆空白、過短或首行不是裁決格式時，`codex-consult.sh` 以 exit 43 結束、不鑄造憑證（既有憑證不動），整趟諮詢白跑；所以上面的範本固定含那一句。範本同時要求第二行起寫出分析：首行理由限 20 字內，只回那一行達不到判準的長度門檻（整份回覆至少 40 個字母或數字），同樣是 exit 43。
- 這道檢查只擋「沒取得足量且形式合格的輸出」：不保證諮詢真的發生過（真諮詢也可能只回短答），不判斷答得對不對，也不強制 SKILL 核心規則第 2 條。憑證是諮詢收據、不是動作授權：gate hook 只看憑證的 mtime 與 repo 綁定、不讀裁決，所以 `BLOCK:` 一樣會鑄造憑證並解鎖 20 分鐘。收到 `BLOCK` 怎麼做只靠 orchestrator 遵守，見下一條。
- **收到 `BLOCK` 怎麼辦**（SKILL 核心規則第 2 條的完整版）：
  1. 批次諮詢時，明列每個待執行動作。`BLOCK` 涵蓋被否決的動作及依賴它的後續動作。其他明確獲准、可獨立執行且已有使用者授權的工作可以繼續。未獲回答的重大動作不得自行視為 `ALLOW`。
  2. 收到 `BLOCK` 時先回報。若裁決已明列可自行核實的解除條件，完成並記錄驗證後可繼續。其餘情況只針對修正後的爭議動作重問一次，仍有爭議就交由使用者裁決。
  3. Claude 可以反駁、調和及提出替代方案，但不得自行推翻仍有效的 `BLOCK`。
- 兩個模式有各自的門檻：討論模式（`-n`／`--no-credential`）只要求非空，不套字數與裁決門檻；`-s`／`--schema-file` 模式只要求原始輸出是 strict JSON——合法的短 JSON（例如 `{"ok":true}`）會直接通過並鑄證，不驗首行裁決、不驗 40 字，也不驗真的符合那份 schema。這兩種模式的簡報可省略首行裁決那一句。
- 找不到 node 或判準模組時 fail-closed（exit 45、不鑄造）：驗不了就不當成驗過。

**硬性強制（consult-gate）**：超級模式啟用時（`scripts/super-mode.sh on [--scope <專案根>]`），PreToolUse hook（`~/.claude/hooks/super-mode-consult-gate.js`）照下列規則判定。這裡是操作時需要的規則；逐條的字面比對案例、已知誤擋清單與驗證紀錄在 checkout 的 `docs/super-mode-maintainer-reference.md`。

- **範圍**：不帶 `--scope` 是全域攔。帶 `--scope` 時，hook 輸入的 `cwd` 與環境變數 `CLAUDE_PROJECT_DIR`（有才看）正規化後都在 scope 外、都不是 scope 的上層目錄、也都不在 `~/.claude` 內，才算 scope 外 session（`cwd` 缺失、相對路徑、含 `..` 或無法正規化都不算）。
  - scope 外 session 的 shell／Monitor（不論唯讀與否）、外發／排程／worktree 內建工具、沒有 path policy 的 MCP 工具都不管。
  - 例外：shell／Monitor 指令字面提到 scope 路徑，或提到 gate 自己的檔（路徑裡的 `.super-mode-*`、`.codex-check-*`，以及家目錄的 `.claude` 本身與其 `hooks`、`settings*`、`skills/超級模式`），就照原規則判。提到 scope 的指令拿 scope 專案的憑證也算數；同一條指令也提到 gate 自己的檔時，要用 session 所在專案的憑證（開頭直接呼叫已安裝的 `codex-exec.sh` 本身不算提到 gate 的檔）。這時的拒絕訊息會寫「請用該專案的憑證」並列出專案根，照它諮詢，不要為目前目錄另鑄憑證。
  - 這道字面比對是啟發式：會漏（變數、相對路徑、跳脫空白、路徑中段的大括號），也會誤擋（`scp host:<scope>`、commit 訊息或 Monitor 查詢文字裡寫到 `~/.claude/settings.json`）。漏掉的寫法不是可用的繞法。
  - 檔案工具一律看 `file_path`：scope 外一般路徑放行；`~/.claude` 內與安全關鍵檔不因 scope 外而豁免，仍依下面的豁免規則判定。scope 內 session 全管。
  - 旗標裡的 scope 行前後有空白時，整個旗標當全域處理（backlog `GATE-SCOPE-TRIM`）。
  - 旗標與憑證各為全機單一檔，兩個 session 都開超級模式時會互相覆寫（backlog `GATE-SCOPE-SHARED-STATE`）。
- **攔截面**（工具名必須同時出現在 settings 的 PreToolUse matcher，否則 hook 根本不會被叫起；`tests/matcher-contract.test.js` 把兩邊釘在一起）：
  - **檔案工具**：Edit／Write／MultiEdit／NotebookEdit。
  - **Bash**：唯讀白名單自動放行（git status／log／diff、ls／cat／rg／grep／`sed -n`、`pgrep`／`ps`／`shasum`、npm test／pytest／`python3 -m unittest`／cargo test 等），其餘 default-deny。白名單裡的指令帶了明示會寫入的參數就不算唯讀（`lint:fix`、`--fix`、`test -u`、`go env -w`、`git diff --output=…`、`git reflog expire`）；只認常見寫法，`lint:fix-all`、`--update-snapshots`、加了引號的 `"--fix"` 仍會放行（已知缺口）。指令前面有 `NAME=值` 賦值就不算唯讀；`env NAME=值 <指令>` 看後面的指令。命令替換（`$(...)`、反引號）與寫檔重導向不算唯讀；只有目標完整等於 `/dev/null`、`$null` 的重導向與 `2>&1` 算丟棄輸出。`&&`、`||`、`;`、`|`、背景 `&` 與換行只當分段符，每段都命中白名單才放行；PowerShell 腳本區塊 `{` 後面的第一個指令也要命中，所以 `ForEach-Object { rm $_ }`、`Measure-Command {…}` 要憑證。執行括號算出來的程式（`& (Join-Path …)`）、`gh api` 帶欄位或 `--input` 而沒明寫 GET、graphql mutation 也要憑證。破壞性與收尾字樣的檢查排在白名單之前：`grep "git push" x.log` 這類字面含這些字樣的指令，實際唯讀也要憑證，放行後還會消耗憑證（已知誤擋）。
  - **唯讀 runner**（pytest／npm test／node…）的指令文字若字面含暫存根或 `~/.claude` 路徑（`/tmp`、`os.tmpdir()` 的絕對路徑、`~/.claude` 或其絕對路徑，不分大小寫），仍要憑證，用來堵「先寫 conftest.py 到豁免區再 pytest 它」。它只做字面子字串比對：不展開變數或萬用字元，也不看 cwd，所以 `pytest $TMPDIR/x`、`pytest $HOME/.claude/x` 會放行，cwd 已在豁免區時不帶路徑的 runner 也放行。這些是已知缺口，不是可用的寫法。帶 `--scope` 時，cwd 在 scope 外的唯讀指令走範圍捷徑免憑證，但這道檢查排在捷徑之前，碰到上述路徑的唯讀 runner 仍要憑證；只有「範圍」那條不管的 scope 外 session 不經這道檢查。
  - **MCP 工具**：名稱含寫入／外發字樣（create／update／delete／submit／send／click／type／trigger…）的攔，未知工具也 default-deny，只有明確唯讀字樣或 benign 白名單放行。被攔的 MCP 工具不是有憑證就放行：production 的 path-bound policy 是空的，只有 hook 內 `MCP_PATHLESS_ALLOW` 列名的工具在憑證窗內放行，其餘寫入／已知副作用（讀名誤導）／未知 MCP 工具即使有憑證也直接拒（怎麼處理見復原表第 6 列）。桌面 app 的純 UI 工具 `mcp__ccd_turn__update_plan`、`mcp__ccd_turn__wrap_up` 以完整名稱精確放行，任何模式都不擋。
  - **外發／排程／worktree 內建工具**：RemoteTrigger、PushNotification、CronCreate、CronDelete、Artifact、ScheduleWakeup、EnterWorktree、ExitWorktree。
  - **Monitor**：scope 外 session 依「範圍」處理（含純 WebSocket）。其餘情況，有 `command` 時走同一套唯讀分類器與 runner 檢查，但沒有 Bash 那條「cwd 在 scope 外的唯讀指令」捷徑。沒有 `command`（純 WebSocket）一律要憑證。
- **豁免**：
  - **檔案工具寫入 scratchpad（`/private/tmp/claude-*` 與系統暫存，hook 已處理 `/tmp`↔`/private/tmp` 等價）與 `~/.claude`** 免憑證；shell 寫檔不在豁免內。兩類檔不豁免：安全關鍵檔（`settings.json`、`settings.local.json`、`hooks/`、`.super-mode-*` 旗標與憑證、`.codex-check-last`、`.codex-check-baseline`；防自我提權），以及會被自動載入執行的檔名（`conftest.py`、`pytest.ini`、`package.json`、`Makefile`、`*.sh` 等）。
  - 判定順序造成兩個邊角：帶 `--scope` 時，scope 外暫存路徑上的「自動執行檔名」雖不豁免，接著仍會被範圍捷徑放行；專案本身放在暫存根底下時，scope 內的一般檔會被暫存豁免直接放行、不需憑證（豁免判定排在範圍判定之前）。
  - **腳本呼叫**：`codex-consult.sh`／`codex-check.sh`／`super-mode.sh` 的呼叫免憑證；`codex-exec.sh`（workspace-write 執行者）不在其中，派工要先有憑證。只放行直接呼叫：指令開頭（可選的 `sh`／`bash`／`zsh`，可帶 `/bin/`）就是腳本路徑；路徑含空白或括號要加引號。`bash "<路徑>/codex-consult.sh" …` 可以，`zsh -c "…"`、`timeout 600 bash …`、`chmod +x …/codex-check.sh` 這類前面有別的指令或旗標的不行，照一般指令判。串接、替換、破壞性字樣只檢查腳本檔名之後的參數尾巴，而且判定不理會引號：參數（含 `-d` 路徑）裡的 `& ; | < >`、反引號或 `$(` 即使在引號內也算串接，諮詢本身因此可能在無憑證時被擋（復原表第 3 列）。
- **憑證**：`codex-consult.sh` 成功後寫 `~/.claude/.super-mode-consult-ok`（JSON，`repo`＝諮詢綁定的專案；腳本對 `-d` 指定的目錄 `cd` 後取絕對路徑），有效 20 分鐘；hook 要求後續動作的路徑落在該 `repo` 底下。舊格式（純時間戳）的憑證只驗時間。
  - **比對的是哪個路徑**：Bash／PowerShell／Monitor 比 session `cwd`，不看指令裡的 `cd`、`git -C` 或腳本的 `-d`；檔案工具比 `file_path`。拒絕訊息「本動作在 …」印的就是這個路徑，憑證的 `repo` 要同時涵蓋兩者。
  - **收尾動作**（git commit／push／merge／rebase，中間夾 `-C <dir>`、`--no-pager` 這類全域選項也算；npm／pnpm／yarn／cargo／uv／poetry publish、twine upload、docker push、deploy、terraform apply、gh pr create／merge、gh release create）放行後，憑證的剩餘有效期縮短為最多 3 分鐘（原本剩不到 3 分鐘的不會延長）；同一條指令內的 `git commit ... && git push` 不受影響，下一個里程碑要重新諮詢。內建工具中 `Artifact`（發佈）同樣消耗憑證，`ScheduleWakeup`／`Enter·ExitWorktree` 不消耗。
  - **內建工具是 pathless（刻意）**：`Artifact` 的 `file_path` 常在 scratchpad、`ScheduleWakeup` 沒有路徑，所以憑證對這些工具只做時間綁定、不做 repo 綁定（與 MCP 的 pathless-allow 同語義）：repo A 的憑證會放行 repo B 的 Artifact。這是取捨，不要讀成 repo-bound。
  - **動姊妹目錄或專案外的 worktree**（session cwd 在主專案）：`--scope` 與諮詢的 `-d` 用同一根（都給主專案，或都給姊妹目錄）時，`codex-exec.sh -d <姊妹目錄>` 與寫姊妹目錄的檔都放行（都給姊妹目錄時靠的是「範圍」的例外：指令字面提到 scope 路徑，scope 的憑證才算數）。兩者不同根會卡一邊：`--scope` 主專案配 `-d` 姊妹目錄時 exec 被拒，反過來寫檔被拒。全域模式沒有 scope 外捷徑，只有共同上層目錄同時涵蓋兩者。session cwd 在專案上層時，`-d` 要給該上層目錄。用 `mcp__ccd_directory__change_directory` 切 cwd 行不通：它是未知 MCP 工具，有憑證也拒。
- **防殘留與失敗方向**：
  - 旗標超過 8 小時視為上個 session 忘了關，hook 自動解除。這從 `on` 起算、不看活動（mtime 只有 `on` 會更新），工作中的 session 也會被解除；任何進 hook 的動作（含唯讀）都會觸發：旗標與憑證一起刪、放行、不輸出任何訊息。續作時怎麼查見 SKILL §0；退出時跑 `super-mode.sh off`。
  - **fail-open**：沒旗標、hook 輸入無法解析或判定過程拋例外，一律放行（一般模式不受影響）。
  - **例外是檔案工具的路徑正規化，刻意 fail-closed**：lstat（ENOENT 以外的錯誤）／realpath 出錯，或連 `~/.claude` 本身都無法正規化（這時每筆檔案工具寫入都受影響）時，跳過所有豁免與 scope 捷徑、一律要憑證，而且憑證的 `repo` 須涵蓋原始 `file_path`：落在專案外 scratchpad 或 `~/.claude` 的這類寫入，帶本專案憑證也會被拒。
  - **含 `..` 段或非絕對路徑有憑證也拒**：含 `..` 的路徑一律判為不在範圍內（連 repo=`/` 也一樣），相對路徑也比不進絕對路徑的 `repo`；憑證比對拿原始 `file_path` 做前綴比對、不摺 `.` 段，`repo` 之前的 `.` 段也會被判成另一個專案。讀不到非空字串 `repo` 的憑證（舊格式純時間戳是其中一例）會略過範圍比對而放行，但這不是可用的脫困方式。
  - `os.tmpdir()` 正規化失敗則只停用該暫存根的豁免，字面 `/tmp` 根的豁免仍保留。
  - 怎麼脫困見下方復原表。

**復原表**：下列是照 hook 拒絕訊息做會繞圈或被誤導的情況，其餘照訊息做。表中的 `\|` 就是直線字元。

| # | 症狀 | 原因 | 怎麼做 |
|---|---|---|---|
| 1 | 「需要 20 分鐘內的諮詢憑證」 | 還沒諮詢、憑證滿 20 分鐘，或上一個收尾動作（commit／push／merge／publish／deploy、`Artifact`）把剩餘有效期縮短為最多 3 分鐘 | 先看訊息的「觸發的是…」：其實是唯讀指令就照第 9 列，不必諮詢。其餘是正常流程：把待決問題寫成簡報（Write 工具、scratchpad），跑一次 `codex-consult.sh`；回 `BLOCK` 照上面「收到 `BLOCK` 怎麼辦」。長派工之後的回寫、同里程碑的下一步都可能再遇到一次 |
| 2 | 「現有諮詢憑證的範圍是另一個專案」 | 憑證的 `repo` 沒涵蓋這個動作比對的路徑 | 訊息若寫「先單獨跑一次 cd …」，照做再重試，不必重新諮詢：前一條 `cd` 把 session cwd 帶到專案外了；`cd <專案根> && git commit` 寫在同一條沒有用，gate 比的是執行前的 cwd。沒有這句時，先分清三個路徑：shell／Monitor 比 **session cwd**；檔案工具比 **`file_path`**；腳本的 **`-d`** 只決定 Codex 在哪裡跑與憑證綁哪裡。用同時涵蓋 cwd 與目標檔的 `-d`（與 `--scope` 同一根）重新諮詢。訊息若寫「請用該專案的憑證」（scope 外 session 的指令提到 scope），照它列的專案根諮詢，不要為目前目錄另鑄憑證。姊妹目錄、worktree、cwd 在專案上層的組合見上面「憑證」 |
| 3 | 「被擋的是腳本後面接的東西」；或諮詢指令照訊息再諮詢還是被擋 | 諮詢／查版／開關腳本前面或後面換行接了別的指令（註解行也算），或參數（含 `-d` 路徑）含 `&`、`;`、`\|`、`<`、`>`、反引號或 `$(`（這些在引號內也算），或引號外的括號，或 `git push`、`tee`、`Remove-Item` 這類指令字樣（檔名也算） | 不必為此先諮詢：把腳本單獨成一條指令重跑（簡報用 `-f`，檔名含指令字樣就換個名字），後面只接得了 `2>&1`、`\| tail -N`、`; echo "EXIT=$?"`（接了 `tail`，`$?` 與工具回報的都是 `tail` 的退出碼，要看腳本的退出碼就不要接；不收 `head`：讀滿就關管線，腳本可能中途被打斷、來不及鑄證）。例如 `codex-consult.sh -d "/path/to/proj&x" -f brief` 與 `cd "<該路徑>" && codex-consult.sh …` 都會被擋。先確認 Bash 的 cwd 就是預定專案根，再用 `codex-consult.sh -d . -f <brief>`（其餘參數也不能含這些字元）；腳本會對 `-d` 指定的目錄 `cd` 後取絕對路徑綁定憑證。`ls`／`cat`／`grep`／`git -C` 帶該絕對路徑也會被判為非唯讀，唯讀查看改用相對路徑或 Read／Grep 工具 |
| 4 | 「檔案寫入(可疑路徑)」；有憑證時又說成「另一個專案」 | `file_path` 含 `..` 段或不是絕對路徑：有憑證也拒。`.` 段不算可疑，正規化時會摺掉，但憑證拿原始路徑做前綴比對，`.` 段落在 `repo` 前綴裡面（例如 `/work/./app/a.txt` 對 `repo=/work/app`）就會被說成另一個專案 | 重複諮詢解不了。改用不含 `.`／`..` 段的絕對路徑重試，再照新的拒絕訊息做 |
| 5 | 路徑無法正規化而被擋 | lstat／realpath 出錯（例如 dangling symlink），或 `~/.claude` 本身無法正規化；這時跳過所有豁免，憑證的 `repo` 還須涵蓋原始路徑 | 個別路徑出錯：改寫到能正規化的路徑。原始路徑在本專案 `repo` 底下時，本專案憑證照常放行。在專案外（scratchpad、`~/.claude`）時，不要照「另一個專案」訊息改用別的 `-d` 諮詢：用本專案 `-d` 拿到的憑證範圍一樣、照樣被拒，改用涵蓋該路徑的 `-d` 又會蓋掉本專案憑證。`~/.claude` 本身無法正規化：沒有憑證就連 scratchpad 的諮詢簡報也寫不進去，直接回報使用者，經同意再跑 `super-mode.sh off` |
| 6 | MCP 工具被拒，訊息說有憑證也一樣 | 不在 `MCP_PATHLESS_ALLOW` 的寫入／已知副作用／未知 MCP 工具一律拒 | 不必諮詢：停止重試，回報使用者。拒絕訊息提到「關閉超級模式或把工具加進白名單」是在說明選項，不是授權；要不要做由使用者決定 |
| 7 | 剛諮詢過卻被擋，或 gate 突然不見 | 旗標與憑證各為全機單一檔：別的 session 的諮詢會覆蓋憑證，別的 session 的 `on`／`off` 會覆蓋或清掉旗標；旗標滿 8 小時（從 `on` 起算）自動解除，沒有提示 | 跑不帶參數的 `super-mode.sh` 查狀態。OFF → 重跑 `super-mode.sh on --scope <專案根>`，確認顯示 ON 與預期範圍後再諮詢。ON 但 scope 已被別的 session 改成其他專案 → 先告知使用者，單純重新諮詢恢復不了原本的 scope。憑證被覆蓋 → 重新諮詢。有別的 session 同時在用超級模式時，先告知使用者 |
| 8 | 子代理被擋 | 四則拒絕訊息裡，只有「需要 20 分鐘內諮詢憑證」與「被擋的是腳本後面接的東西」兩則會提醒子代理停手 | 撞到任何一則都回報主線就停手；不自行諮詢、派工、關模式或改白名單 |
| 9 | 唯讀查看或跑測試卻被要求諮詢（唯讀被誤擋） | gate 只看字面：引號裡的 `\|`、`;`、`&` 照樣切段，`>` 照樣算寫檔，`git push`、`tee` 這類字樣也算；指令前面的 `NAME=值` 賦值，以及不在白名單的測試指令（`make test`、`uv run …`、`npx jest`）都要憑證 | 訊息的「觸發的是…」會指出是哪一段或哪個字樣。確定只是唯讀查看就不必諮詢：改用 Read 工具，或拿掉引號內的那些字元與字樣，例如 `grep -E 'a\|b' f` 拆成 `grep -e a -e b f`。測試指令前面的賦值可以拿掉，或寫成 `env NAME=值 pytest …`。不在白名單的測試指令要先有憑證：諮詢後先跑完測試，再決定要不要 commit |

**先天限制（設計上，別誤以為滴水不漏）：**
- Bash 動作分類是**啟發式**（curated 清單）；做窄會漏、做寬會煩，按需自行增修。
- 只綁 repo + TTL；macOS 版憑證寫有 `session` 欄，但 hook 只讀 `repo`，`session` 只當 audit。而且腳本讀的是舊名 `CLAUDE_SESSION_ID`，Claude Code 在 Bash 子程序提供的是 `CLAUDE_CODE_SESSION_ID`，未另設舊名時會記成 `unknown`（見 backlog [`CREDENTIAL-SESSION-ENV`](https://github.com/rockon8765/Codex-for-CC/blob/main/docs/backlog.md#CREDENTIAL-SESSION-ENV)）。
- **擋不到 Codex 子程序自己寫的檔**——`codex-exec.sh` 一放行，Codex CLI 之後的檔案改動不逐一經過 Claude Code hook。
- **Claude Mods 可以推翻或短路這道 gate**：使用者自裝、處理 `tool.check` 的 mod 可以把這道 gate（非 managed settings 的 PreToolUse hook）的拒絕改判為核准；`tool.call` 中介的 mod 若不呼叫 `next`，gate 根本不會被叫起。內建 guard `sec-default@builtin` 載入時（預設條件：有 managed settings、有 `managed-mcp.json`，或該 session 以 Team／Enterprise 帳號 `/login`），mod 的 `tool.check` 核准推翻不了任何 settings 檔的 PreToolUse 擋下；但 `tool.call` 短路仍成立，管理員也能改 guard 選項或把它整個移除，所以不能當成「guard 在，gate 就是最終決定」（backlog `CC-MODS-GATE-OVERRIDE`）。
- **matcher 沒列到的工具與已放行程序內部的動作不進 hook**：例如跨 session 外發的 `SendMessage`，以及 test runner 生出的子程序、shell／MCP 自己再呼叫的東西。攔不到不等於規則允許（SKILL 核心規則第 3 條）；要圍堵蓄意繞過得靠 OS sandbox 與 Claude permission。

**註冊（部署）**：把下面合併進 `~/.claude/settings.json`（官方 settings 文件稱檔案變更會即時載入、每次變更觸發 `ConfigChange` hook；本 repo 未實測，仍以重跑 `matcher-contract --live` 為準）。
⚠️ **合併的完整步驟照 Codex-for-CC checkout 裡的 [`docs/AI-INSTALL.md`](https://github.com/rockon8765/Codex-for-CC/blob/main/docs/AI-INSTALL.md) 步驟 2 做，這裡刻意不複述**
（skill 裝到 `~/.claude/` 後不含 `docs/`，要回 checkout 看）。那一節有兩道 probe，動手前與合併後各一次；**兩者各自的理由寫在那一節，本檔刻意不複述**
（先前這裡抄過一份，共用模組上線後就過時了——那正是不該複述的原因）。
⚠️ **不要放 `settings.local.json`**——家目錄那份**不是** user scope，只有從家目錄啟動 Claude Code 時才生效
（那時它剛好就是專案層的檔案）。躲進不會被載入的檔案，只是把「被覆寫」換成「從來沒生效」。
任何工具改動該檔之後（包含 Claude Code 自己的 plugin manager——它同樣寫這個檔）的正解是重跑
`node ~/.claude/skills/超級模式/tests/matcher-contract.test.js --live`
——它找不到已註冊的 hook 會 FAIL。
詳見 [`docs/verify-settings-scope.md`](https://github.com/rockon8765/Codex-for-CC/blob/main/docs/verify-settings-scope.md)：
```json
{
  "hooks": {
    "PreToolUse": [
      { "matcher": "Edit|Write|MultiEdit|NotebookEdit|Bash|PowerShell|Monitor|RemoteTrigger|PushNotification|CronCreate|CronDelete|Artifact|ScheduleWakeup|EnterWorktree|ExitWorktree|mcp__.*",
        "hooks": [ { "type": "command", "command": "node /Users/user/.claude/hooks/super-mode-consult-gate.js" } ] }
    ]
  }
}
```
然後每次工作用 `super-mode.sh on --scope <dir>` 開、`super-mode.sh off` 關。
**測試**：`node ~/.claude/skills/超級模式/tests/run-gate-tests.js`（案例回歸）＋ `node ~/.claude/skills/超級模式/tests/matcher-contract.test.js --live`（hook 清單 vs settings matcher 一致性）＋ `bash ~/.claude/skills/超級模式/tests/run-e2e.sh`（stdin 端到端）。改 hook 前先在 `tests/gate-cases.json` 加會 fail 的新案例，改完全綠才算數。

## §5 Ultracode 疊用分工

| 階段 | 用 ultracode (Workflow)? | 用法 |
|---|:--:|---|
| Spec-first（理解現況 / 比稿設計） | ✅ | 平行 agent 讀碼 + judge panel 比設計，再合成 spec |
| 指揮 Codex 派工 | ❌ | `codex exec` 單線結構化下令 |
| 審查 Codex 產出 | ✅ 但**分級** | **預設單線** diff 審查（輸入：派工摘要、worker 最終回覆、`git status`（含未追蹤與已 staged 的檔）、完整變更集合（`git diff`、`git diff --cached` 與未追蹤新檔）的 stat 與針對性 hunks、測試輸出；git 怎麼跑見 §3「審查時怎麼跑 git」；未追蹤的新檔 `git diff` 看不到，要直接讀。其餘不整檔重讀，驗收證據不足時才補讀相關檔案或逐字稿）；**三鏡頭對抗審查（正確性 / 安全 / 符合 spec）只在**碰安全敏感面（auth / 支付 / 使用者資料 / 檔案系統 / 外部 API / 加密）或架構層 diff 才升級。有異議退回。 |
| 里程碑回寫 | ❌ | 單線做即可 |

**單一 writer 與子代理（條文是 SKILL 核心規則第 4、5 條，此處只講理由與做法）：**
- **單一 writer pool**：`isolation: 'worktree'` 是 Claude 子代理的參數；本流程禁止 Claude 子代理派工，因此不適用於這裡的 Codex 派工。平行的 `codex exec` 必須各自在獨立的 git worktree 執行，由 orchestrator 以 `git worktree add` 建立，再用腳本的 `-d <worktree>` 指向它，避免共用 working tree 互相覆蓋。`-d <worktree>` 只決定 Codex 在哪裡跑，gate 比的仍是 session cwd；諮詢的 `-d` 與 `--scope` 照舊用同一根，不必改成 worktree（見 §3.5「憑證」）。Codex CLI 有原生 `codex exec --worktree`（在新的受管 git worktree 執行；功能常駐，`worktrees` 這個 feature 開關已無作用、僅為相容保留。`--worktree` 不能與 `--ephemeral`、`--ignore-user-config` 併用，`exec resume`／`exec review` 執行時也會拒絕，雖然兩者的 `--help` 仍列出這個旗標），本 skill 的腳本尚未接入。Codex 進程內的子代理另計：worker 預設可以自己開子代理分工，靠 `worker-rules.md` 要求同一個檔案只由一個代理寫；這是文字約定，不是強制隔離。effort 為 `ultra` 時，Codex 自帶的指示會讓 worker 主動分工，幾乎每次都會開，和全域 `~/.codex/AGENTS.md` 有沒有鼓勵委派無關；摘要看不出開了幾個。要限定單人執行就帶 `--single-agent`（效力與例外見 §3；背景見 backlog [`EXEC-NO-SUBAGENTS`](https://github.com/rockon8765/Codex-for-CC/blob/main/docs/backlog.md#EXEC-NO-SUBAGENTS)）。（`--disable multi_agent` 對宣告 multi_agent v2 的模型無效，不要拿來代替。）
- **平行 worktree 的帶入與收回**（worker 不 commit，成果只在 worktree 裡）：
  1. 帶入：新 worktree 只有已 commit 的檔。剛生成的 `AGENTS.md`、spec 若還沒 commit，worker 讀不到，而且不會報錯。使用者已授權 commit 就先 commit 再 `git worktree add`；否則把檔案複製進去，收回時排除它們。
  2. 審查：在該 worktree 照 §3「審查時怎麼跑 git」看 status 與 diff（`<根>` 用建立 worktree 後、派工前記下的值；未追蹤的新檔直接讀），看完再於該 worktree 跑驗收測試。在主 repo 跑 `git status` 看不到成果，不代表 worker 沒做事。
  3. 收回：經使用者授權後，在 worktree 只 `add` 這次的檔並 commit，再回主 repo `git merge <branch>`；沒先 commit 就 merge 會顯示 `Already up to date.`。不想 commit 時，在 worktree `git add` 後用 `git -C <worktree> diff --cached --binary --output=<patch 絕對路徑>` 產生 patch，再於主 repo `git apply <patch>`。
  4. 移除：確認主 repo 已有成果，刪掉第 1 步複製進去的檔（蓋過已追蹤檔的，改用 `git -C <worktree> restore <檔>` 還原），再 `git worktree remove <worktree>`。走 commit＋merge 時，git 拒絕移除代表裡面還有沒收回的變更，先回頭查，不要加 `--force`，加了就永久丟失。走 patch 時變更沒有 commit，git 一定會拒絕：先確認 `git apply` 成功，且 `git -C <worktree> status --short` 沒有 `??`、第二欄也沒有字母（代表全都放進 patch 了；旗標照 §3「審查時怎麼跑 git」，submodule 裡的變更這樣看不到，要另外確認），再 `git -C <worktree> reset --hard`，然後移除。被 `.gitignore` 忽略的產物不會觸發拒絕，會直接一起刪掉，要留的先搬走。
  5. 憑證：第 3、4 步都要憑證，排在同一次諮詢後連續做完（commit、merge 之後最多只剩 3 分鐘）；第 1 步的 commit、`git worktree add` 與派工用派工前那次諮詢。
- **Claude 的子代理不得自行諮詢／派工**：代價有三層——N 個平行子代理各自諮詢會燒 Codex 額度；任一子代理的諮詢會 mint **全機**憑證（憑證不分代理）；其中任一次 commit 會把**全體**憑證降到 3 分鐘。所以由主線統一諮詢與派工，審查子代理要跑的 build / verify（如 `npm run build`、`go build`）也交主線在有憑證時跑。consult-gate 在子代理內同樣會觸發；「需要 20 分鐘內諮詢憑證」那則拒絕訊息含「子代理請回報 orchestrator 後停手」的分支，但「憑證屬於另一個專案」與 MCP 硬拒兩則訊息沒有（前者直接叫人重新諮詢），子代理撞到任何一則都照本條回報主線、不要自行諮詢。
**審查產出 findings 後先呈報使用者選擇要修哪些，勿自動批次修。**
審查型派工帶 `-s "$HOME/.claude/skills/超級模式/references/review-output.schema.json"`（相對 schema 路徑是依**呼叫端 cwd** 解析，不是 skill 根目錄，也不是 `-d` 指定的 worker 目錄；因此範例使用已安裝位置的絕對路徑），收工用 JSON 解析驗收 findings；驗證失敗 fallback 讀全文。這份 schema 不必另加「改動檔案」「還缺什麼」欄位：審查不改檔，沒做或沒驗的寫進 `next_steps`。

**模型與 effort — 為什麼是「靜默繼承」**（規則在 SKILL §5，此處只講理由）：session 的模型與 effort 是**使用者依任務自己調的旋鈕**，skill 在派工時自行分層，等於覆蓋掉使用者當下的判斷。而「唯讀階段就降一階省額度」是錯的直覺——**唯讀 ≠ 低風險**：安全與架構審查一旦降階，漏判率就上升，省下的額度遠不夠賠。所以預設一律繼承，降階要有具體理由。

**effort 與 model 的覆寫**（SKILL §5 的「靜默繼承」只在沒有其他覆寫時成立）：沒有 `effort` 欄位或參數的子代理，effort 依序看 `CLAUDE_CODE_EFFORT_LEVEL`（優先於自訂子代理 frontmatter，也優先於 Agent 工具的單次 `effort` 參數）→ 派出它的子代理的 `effort`，或只對當回合有效的等級 → `CLAUDE_CODE_SUBAGENT_EFFORT`（適用子代理與 workflow agents，不適用 fork、forked skill、teammate）→ 都沒有時，與主對話同模型才跟 session；模型不同時用該模型的儲存值或預設值。例如 Fable session 下內建 `Explore` 跑 Opus（限訂閱、Console，或經 `ANTHROPIC_BASE_URL` 的 gateway），它的 effort 就不跟 session。model 的覆寫來源有：自訂子代理 frontmatter 的 `model`、`CLAUDE_CODE_SUBAGENT_MODEL`，以及 Workflow 子代理的 `CLAUDE_CODE_WORKFLOW_SUBAGENT_MODEL`。

**Ultracode 的啟用條件與成本**：UltraCode 相對「不開」更花 Claude（子代理都是 Claude）；單價隨 session 模型而定、不同模型可能差一倍以上，換模型時查當時的牌價再判斷，別假設「新的＝更貴」。`Workflow`／ultracode 能不能用看 Dynamic workflows 開關，不看 effort 上限：`/config` 關掉 Dynamic workflows（Pro 要先在這裡打開）、`"disableWorkflows": true`（含 managed settings）或 `CLAUDE_CODE_DISABLE_WORKFLOWS=1` 任一成立就失效；模型不支援 `xhigh` 時 ultracode 開關也不可用。ultracode 是 `/effort` 裡的獨立開關，effort 上限（含 `maxEffortLevel`）只壓等級、不關 ultracode。常用開法：session 層 `/effort ultracode`（`/effort ultracode off` 關，不改 effort 等級），或只對單一任務在自己輸入的 prompt 帶 `ultracode` 關鍵字（或直接要求用 workflow）；另有 `claude --effort ultracode`（同時設 `xhigh`）與 settings 的 `"ultracode": true`。關鍵字在哪些輸入不觸發、怎麼關掉，見官方 workflows 頁（https://code.claude.com/docs/en/workflows）。要靠它派多代理之前，先確認當下 session 真的有 `Workflow` 工具。

## §5.1 官方 codex plugin 的指令（超級模式內；有安裝才適用）

**不用的部分與理由**（條文在 SKILL §5）：`/codex:rescue` 與 `/codex:transfer` 不用——`codex:codex-rescue` 是會呼叫 Codex 的子代理，description 標了 proactive（主線可能不待你開口就派它），且預設帶 `--write`＝workspace-write 卻沒有 spec／brief／驗收條件，同時違反「子代理不呼叫 Codex」與 spec-first。官方的 Stop review gate（`/codex:setup --enable-review-gate`）不開——它 fail-closed、本 gate fail-open，兩套語義相反且都叫 Codex。不把 `codex-companion.mjs` 加進 gate 白名單——`status` 與 `task --write` 只差參數尾巴，前綴白名單＝提權。

**審查類指令可用**，在諮詢憑證窗內直接跑、不必關超級模式：要指向本里程碑 AC 的重點審查用 `/codex:adversarial-review`（收 focus 文字、輸出結構化 findings）；`/codex:review` 不收 focus，只當通用缺陷掃描。操作規則：一律 `--wait` 前景跑；審查前先確認 `codex-exec` 真的結束、測試已跑完；spec／AC 驗收不外包，AC 的 PASS／FAIL／UNVERIFIED 對照表由 Claude 維護。不必每個里程碑都審（consult＋exec＋review 是每個里程碑三次 Codex 呼叫）：額外的 plugin 審查用在安全敏感（auth／支付／個資／secret／crypto）、刪除／migration／schema／public API、installer／hook／跨平台、測試跑不動或 flaky、diff 跨 3 個以上 production 檔；低風險里程碑聚合 2–3 個一次審，排在 merge／push／deploy 前，不是每個本機 commit 前。原生的 `codex exec review` 尚未驗收，而且不能搭 `--output-schema`（這個組合會報錯）。各條規則的理由、兩支指令的差異表、背景 job 的限制與原生替代路徑的未驗項目，在 checkout 的 `docs/super-mode-maintainer-reference.md`；只禁 rescue／transfer 的裁決背景在 `docs/plugin-reeval-2026-08.md`。一般模式（超級模式 OFF）不受本節限制，但全域「Codex 討論夥伴」規則照舊走討論模式。

## 收尾與清理（SKILL「收尾」的細節）
- `super-mode.sh off` 清旗標與憑證、解除 consult-gate，並刪掉 `~/.claude/super-mode-logs/` 頂層、檔名符合 codex-consult／codex-exec 產生格式（`codex_consult_<時間戳>.txt`／`codex_exec_<時間戳>.txt`／`codex_exec_<時間戳>_last.txt`，以及中途被殺才會留下的派工前基準 `codex_exec_<時間戳>.base`／`.base.head`）且超過 14 天（`find -mtime +14`；macOS 預設的 find 對天數捨去取整，實際滿 15×24 小時才刪，依 Apple `shell_cmds` 與 `Libc` 原始碼）的逐字稿。不進子目錄、不碰其他檔名；刪除或列舉失敗會在 stderr 印 `OFF_CLEANUP_ERROR`，`off` 仍照常完成。有符合條件的檔時，`super mode: OFF` 之後多印一行 `transcript cleanup (off): deleted=<n> failed=<n>`；沒有可清的檔時不印。要保留的舊逐字稿或驗收證據，跑之前先移出頂層或另行備份（子目錄內的檔不會被清；backlog `OFF-CLEANUP-RECURSIVE`）。
- `super-mode.sh cleanup` 只清逐字稿：範圍與 `off` 相同、不碰旗標與憑證；`cleanup --dry-run` 只報符合條件的檔數與位元組數；刪除或列舉失敗在 stderr 印 `CLEANUP_ERROR` 並 exit 1。適用於日常只跑討論模式（`codex-consult.sh -n`）、從不開關超級模式的情況。

## 失敗 runbook（SKILL「Codex 失敗時」的細節）
- **沒等到派工的完成通知，或主動中止了派工**：不直接重派，先確認 codex 停了沒有。
  1. 找出這次的識別碼 `<ts>`：帶 `-o` 時看 `<-o>.report.txt` 的 `run:` 行；沒帶時看 `codex-exec` 一開始在 stderr 印的 `開始派工 -- transcript: …codex_exec_<ts>.txt`；都找不到就看 `~/.claude/super-mode-logs/` 裡最新的 `codex_exec_*.txt`，開頭的 `DISPATCH` 段有 `started` 與 `cwd`。
  2. 先看逐字稿寫到哪一段。還沒有 `===== CODEX OUTPUT =====` → 多半還在記基準，約兩分鐘後再查。那時仍沒有這一行，不能當成 worker 沒有改檔：逐字稿寫不進去時也不會有這一行，codex 可能已經跑完。照第 3 步查程序，查不到就照第 4 步核對，不直接重派。有獨立一行 `===== STDERR =====` → codex 程序已結束（不等於成功），照「交回後怎麼核對」處理；這時報告若仍是「尚未收尾」，可能還在比對檔案，最長約 3 分鐘，稍後再看；到時仍沒收尾才當成中途被中止，改看逐字稿的 `CHANGES` 段與 `_last.txt`，沒有 `CHANGES` 段就照第 4 步補做比對。worker 的回覆本身也可能含 `===== STDERR =====` 這一行（例如任務就是改這支腳本），有疑慮就照第 3 步查程序，以程序為準。
  3. 有 `CODEX OUTPUT`、沒有 `STDERR` → 查程序，把 `<ts>` 換成實際值，單獨跑這一條、不接管線（gate 免憑證放行；`pkill`、`kill` 不放行）：
     ```bash
     pgrep -fl codex_exec_<ts>_last.txt
     ```
     有輸出 → 還在跑，等它結束，不重派。腳本若已被殺，codex 可能獨自繼續改檔，結束後逐字稿也不會再出現 STDERR 段，所以要重查程序，不要等那一行。worker 起的 shell 指令是另外的程序，這條查不到；codex 停了、檔案卻還在變時，用 `ps -axo pid,ppid,command` 找。
  4. 查不到 → 結果不明：補做比對後回報使用者。逐字稿 `BASELINE` 段的 `state:` 是派工前的基準，和逐字稿放在同一個目錄，腳本中途被殺時會留下來，可以直接用（這條要憑證）；逐字稿沒有 `BASELINE` 段時，`<state>` 用同目錄的 `codex_exec_<ts>.base`：
     ```bash
     node ~/.claude/skills/超級模式/lib/exec-report.js after <state 的路徑> <逐字稿路徑>
     ```
     git 目錄只有 `<state>.head`、沒有 `<state>` 本身，屬正常，直接跑就好；印出 `ENOENT` 才代表基準已經不在。核對完可以刪掉 `<state>` 與 `<state>.head`；不刪的話，`off`／`cleanup` 會在 14 天後清掉。
     基準已不在時，非 git 目錄改用 `find <cwd> -name .git -prune -o -type f -newermt <started> -print`（看不到刪除、保留舊時間的複製，也看不到和 `started` 同一秒的檔），git 目錄照 §3「審查時怎麼跑 git」看目前狀態，與 `BASELINE` 段列的 HEAD 與狀態核對（最多列 2,000 筆，其餘只在 `<state>.head`）。`_last.txt` 一開始就會被建成 0 bytes，存在不代表做完；有內容代表 worker 交回了最終回覆，但沒有退出碼可證明程序正常結束。
  2026-12-26 macOS 實測：用 Claude Code 的 TaskStop 中止，stub 與真的 Codex CLI 0.180.0 都整棵停，包括 worker 起的 shell，檔案不再變動（各一次）；只強殺腳本程序時（stub，兩次），codex 會繼續跑、繼續寫檔。
- **重派上限**（同一個步驟累計，不因改名、拆步或換簡報檔重算；紀錄寫在規格 md，沒有規格 md 就寫在新簡報開頭。腳本不計次，只在每次收工時印條件）：
  - 重派前先寫出上次為什麼失敗、這次改了什麼。原因沒變就不重派；唯一例外是模型容量不足、登入失效這類暫時性失敗，可以原樣重試一次，照樣計次。
  - **啟動或程序失敗**（非零退出碼、exit 46、結果不明）累計三次 → 停下回報使用者。模型容量不足仍受下面「連續失敗 2 次就停」限制，先到先停。
  - **品質返工**（程序正常、AC 沒過）不看次數，看進展：未通過的 AC 要比先前最少的那一次更少，否則停下回報。AC 輪流通過又退步不算進展。
  - **補上缺少的決定**（worker 回 `BLOCKED`、使用者或 orchestrator 給了答案後重派）不計次。
- **疑似額度／認證失敗**：判準是 tuple——exit 42 且 stderr 出現 `CONSULT_UNAVAILABLE_QUOTA`，兩者缺一不可。只看到 exit 42 而沒有哨兵，是 codex 自己的退出碼（`exit 42` 的命名空間本來就會撞），照一般失敗處理。命中 tuple 也只代表「疑似、未確證」：判準是逐字稿尾端的 codex 錯誤行命中配額／認證字樣，手上沒有真正的配額失敗樣本可以校準它，所以把哨兵訊息與逐字稿路徑原樣轉述，不對使用者斷言「額度用盡」。命中時停手、不重試諮詢，向使用者回報現況與選項；討論模式（`-n`）到此為止，本輪以純 Claude 結論交付；超級模式是本 session 開的，才可在使用者同意、先保全逐字稿之後跑 `scripts/super-mode.sh off` 降級為一般模式，由 Claude 完成剩餘工作（旗標與憑證是全機共用的單一檔，不是自己開的就不要關）。連續諮詢失敗 2 次以上也回報使用者。
- **exit 46**＝逐字稿或暫存 I/O 不可用或寫壞，屬環境問題、不是額度問題，不會鑄造新憑證（既有憑證不動）。不能只看裸 exit 46，要看哨兵與訊息寫的階段：`CONSULT_TRANSCRIPT_FAILED`＝codex 已以 exit 0 結束、但逐字稿寫壞；`CONSULT_TRANSCRIPT_UNAVAILABLE` 寫「尚未呼叫 codex」＝諮詢沒有送出，寫「codex 已執行完畢」＝codex 跑完後判準的暫存檔建不出來，訊息附本次逐字稿路徑。codex 已執行的兩種情況，輸出都未經判準驗證，不能當成有效諮詢。派工（`codex-exec`）的 46 另有 `EXEC_LAST_MESSAGE_MISSING`（沒有最終回覆）與 `EXEC_OUTFILE_FAILED`（寫不進 `-o`）：codex 都已執行過，照 SKILL 核心規則第 6 條先核對檔案。
- **一般失敗的原因**：`codex exited [n]` 訊息會附上 stderr 尾 40 行裡最後一條行首 `ERROR` 的原文（去控制字元、截到 300 字）；沒有 ERROR 行、也沒看到 codex 啟動橫幅時改附 stderr 第一行，通常是找不到 codex。腳本只轉述、不判斷原因，下面兩條與登入失效都要看訊息內容分辨。登入失效（`access token could not be refreshed`）也走這裡、不算 42：2026-10-24 的實例重跑一次就成功；再失敗就請使用者重新登入。
- **模型容量不足**：訊息是 `Selected model is at capacity. Please try a different model.`，屬暫時性。可隔一會兒重試一次，計入「連續失敗 2 次就停」的上限；不照訊息的建議自行換模型。派工重試前先核對 worker 有沒有改檔（SKILL 核心規則第 6 條）。
- **安全政策拒答**：headless 的 consult／exec 遇到 Codex 端的安全 safeguard 拒答（cyber／bio 政策錯誤）時，stderr 尾端是 `ERROR: <伺服器訊息>`，內容提到 cybersecurity 風險這類字樣（帶安全稽核味的簡報可能命中）。判準是內容，不是外形：別的伺服器錯誤也長那樣。Codex 直接結束，CLI 不自動重試。這是具名的非配額失敗：照一般失敗處理，把訊息與逐字稿路徑原樣回報使用者，不算配額，也不自行重試或換模型。Codex TUI 對模型目錄標示 Daybreak 不適用的模型（例如 gpt-6.3-astra）另有一則通知，那是互動介面的文案，headless 不會出現，以實際錯誤訊息判讀。

## 本機備註（腳本已封裝的坑）
Codex CLI 經 Homebrew 的 npm global 安裝，直接在 PATH 上（`codex`），不需指定路徑。簡報一律落地暫存檔後用 `< file` 餵 stdin ＋ `--skip-git-repo-check`（否則卡讀 stdin／報「Not inside a trusted directory」）；stderr 導獨立檔併入 log（絕不 `2>&1` 回灌 stdout）。沙箱：諮詢用 `--sandbox read-only --ephemeral`、派工用 `--sandbox workspace-write`。落後更新：`npm install -g @openai/codex@latest`（先問使用者）。腳本旗標是 POSIX 寫法，Windows 版的拼法（`-Off`、`-NoCredential`、`-SchemaFile` 這類）腳本不接受，會以 exit 2 結束。
