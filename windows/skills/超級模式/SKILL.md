---
name: 超級模式
description: 重型工程協作工作流的「明確開關」——spec-first 規劃、Claude 當指揮(orchestrator)、Codex CLI 當執行(worker)、里程碑回寫 md 當合約。只在使用者明確說「超級模式 / super mode / 雙 harness」，或明確要對大型 / 跨 session / 多檔案 / 需回測或交付的專案、大規模重構啟用時才用。不要用於單檔修改、快速問答、一次性腳本、純探索——這是開關不是預設。啟用後第一步先做 30 秒「值不值得」閘門，不值得就退出。
---

# 超級模式 (Super Mode)

重型工程協作：Claude 規劃指揮 (orchestrator)、Codex CLI 執行 (worker)，全程以 md 規格當合約。

> **consult-gate 的定位**：它是諮詢紀律提醒，幫合作的 Claude 動手前先諮詢、少漏流程；不是安全邊界。它可被 `-Off` 關掉，不攔 test runner 或 shell／MCP 的子程序副作用，使用者自裝的 mod 也能推翻或短路它。hook 內部出錯時放行（fail-open）；例外是沒有 Git Bash 的 Windows，hook 啟動失敗會擋下呼叫。要圍堵蓄意繞過或被 prompt injection 挾持的 agent，靠 OS sandbox 與 Claude permission。細節見 `references/orchestration.md` §3.5「先天限制」。

**通過 §0 閘門後宣告一句：**
> 「已進入超級模式 — 本次採 spec-first → 指揮 Codex → 里程碑回寫 md。」

## 0. 啟用閘門（先做 30 秒自評，不值得就退出）
超級模式很燒 token，只給大型工作用。啟動後先自評：
- ✅ 跨多 session、多檔案、要回測／交付、規格會反覆改、大規模重構 → 宣告進入，跑 `scripts/super-mode.ps1 -On -Scope <專案根>` 開啟 consult-gate。建議都帶 `-Scope`，scope 外的 session 才不受管；WSL／UNC 專案省略 `-Scope`、用全域強制（範圍細節見 orchestration §3.5「範圍」）。旗標與憑證各為全機單一檔，兩個 session 同時開超級模式會互相覆寫。
- ❌ 單檔改動、一次性腳本、3 步內完成、純探索／問答 → 說「這個任務不需要超級模式，建議直接做」並退出。

**與 UltraCode 的分辨**：超級模式省 Claude 額度（實作外包給 Codex）；UltraCode 換品質（派更多 Claude 子代理，更花 Claude）。兩者獨立、互不觸發：大量實作只想省額度 → 只開超級模式；只要更嚴謹的分析或審查 → 只開 UltraCode；又大又要嚴謹 → 都開（分工見 §5）；小事 → 都不開。

**續作、對話壓縮之後、或工作接近 8 小時**：先重新呼叫本 skill 還原全文（壓縮後只保留本檔開頭，長 session 可能整份都不在），再跑不帶參數的 `scripts/super-mode.ps1` 查 gate 狀態。gate 可能已經無聲關閉：旗標滿 8 小時（從 `-On` 起算、不看活動）後，下一個進 hook 的動作（唯讀也算）會把旗標與憑證一起刪掉並放行，沒有提示；任何 session 跑 `-Off` 也會清掉這兩個檔。顯示 OFF → 重跑 `-On -Scope <專案根>`（WSL／UNC 專案不帶 `-Scope`）再諮詢；顯示 ON 但 age 接近 8 小時 → 重跑同一條重置計時（不動憑證）。

**全文還原前只做唯讀核對與查 gate 狀態。** 壓縮後看得到的只有本檔開頭，下列規則在後面的章節：實作要有使用者確認過的 spec（§1）；派工只給共用規範與自足簡報，不給指揮層（§2）；送出簡報前先做資料最小化與去識別化（§3.5）；官方 codex plugin 的禁用項在 §5；Codex 失敗時照「Codex 失敗時」處理，不自行降級。

## 核心規則（hook 不替你守，只靠自律）
gate 只檢查諮詢憑證的時效與 repo 綁定：它不讀裁決、不驗證使用者授權、不分辨誰在寫檔，也看不到 matcher 沒列到的工具。所以下列規則靠你遵守，不因 gate 放行而失效：

1. **不可逆動作前先諮詢**（commit／push／deploy／刪除；不確定算不算不可逆 → 先問）。節奏與簡報見 §3.5。
2. **Codex 回 `BLOCK` 時先回報使用者，被否決的動作與依賴它的後續動作都不做。** 批次諮詢時，明列每個待執行動作；其他明確獲准、可獨立執行且已有使用者授權的工作可以繼續，未獲回答的重大動作不得自行視為 ALLOW。裁決已明列可自行核實的解除條件時，完成並記錄驗證後可繼續；其餘情況只針對修正後的爭議動作重問一次，仍有爭議就交由使用者裁決。Claude 可以反駁、調和及提出替代方案，但不得自行推翻仍有效的 BLOCK。憑證是諮詢收據、不是動作授權：`BLOCK:` 一樣會鑄造憑證並解鎖 20 分鐘。首行不合格式時整份回覆都不算裁決：照 §3.5 重問，取得合法首行前不執行。
3. **攔不到不等於允許。** matcher 沒列到的內建工具（例如跨 session 外發的 `SendMessage`）與已放行程序內部衍生的動作（test runner 的子程序、shell／MCP 自己再呼叫的東西）不會進 hook；會改變狀態就照第 1 條先諮詢。
4. **每一步只有一個 worker pool 寫檔。** 預設 Codex 寫程式，worker 可以自己開子代理分工，但同一個檔案只由一個代理寫；要限定單人執行，派工帶 `-SingleAgent`。Claude 的 Workflow agents 與子代理只做不寫檔的研究、規劃、審查（§5）。
5. **子代理不呼叫 Codex。** Workflow／subagent 不跑 `codex-consult.ps1`／`codex-exec.ps1`；被 gate 擋下時回報主線就停手，由主線統一諮詢與派工，也不自行關模式或改白名單。子代理要跑 build／verify 同樣交給主線。
6. **Codex 交回後一定 review**（正確性／符合 spec／安全），不合格退回重做（先看重派上限，見續行規則）。`exec OK` 只代表程序跑完，不代表任務完成。先核對 worker 最終回覆全文（`_last.txt`）、`git status`（含未追蹤與已 staged 的檔）與完整變更集合，再逐條驗收 AC；審查時的 git 只從第一次派工前記下的根目錄跑，並帶固定旗標，否則可能執行 worker 寫進 git 設定的指令（orchestration §3「審查時怎麼跑 git」）；非 git 目錄改用摘要的檔案變動清單，直接打開檔案核對（orchestration §3「交回後怎麼核對」）；驗收證據不足時補讀相關檔案或逐字稿。`codex-exec` 回非零碼（特別是 exit 46）時結果不明，worker 可能已經改檔：先核對上述狀態與外部狀態，不自動重派。派工失敗就退回重派或回報使用者；未經使用者同意，Claude 不接手實作。

## 續行規則
在已授權範圍內持續完成可獨立進行的工作，直到驗收與回寫完成。背景執行中（consult 逾時轉背景、exec 派工）不重派、不宣告完成，等完成通知。沒等到派工的完成通知、中止了派工，或要重派之前，先照 orchestration「失敗 runbook」確認已停工、沒超過重派上限。遇到 BLOCK、必要授權缺失或執行結果不明時，依例外程序處理：BLOCK → 核心規則第 2 條（先回報，不受影響的已獲准工作照做）；授權缺失 → 回報使用者；結果不明 → 核心規則第 6 條；被 gate 擋下 → 下方「被擋時」。

## 指令速查
用 PowerShell 工具直接呼叫腳本（不要用 Bash 包 `powershell -Command`）。簡報用 Write 工具寫進 scratchpad，再以 `-PromptFile` 傳入（inline `-Prompt` 已 deprecated）。`-Dir` 給專案根的絕對路徑，與 `-Scope` 同一根。鑄憑證的諮詢，簡報結尾要求最終回覆第一行是 `ALLOW: <理由>` 或 `BLOCK: <理由>`。

| 目的 | 指令（`scripts/` 底下） | 怎麼跑 |
|---|---|---|
| 開啟／重置 8 小時計時 | `super-mode.ps1 -On -Scope <專案根>` | 前景 |
| 查 gate 狀態 | `super-mode.ps1` | 前景 |
| 關閉（清旗標、憑證與舊逐字稿） | `super-mode.ps1 -Off` | 前景；先看「收尾」 |
| 只清舊逐字稿 | `super-mode.ps1 -Cleanup [-DryRun]` | 前景 |
| 里程碑或不可逆動作前諮詢 | `codex-consult.ps1 -Dir <repo> -PromptFile <brief>` | 前景，`timeout` 360000ms；逾時通常自動轉背景，等通知（例外見 §3） |
| 討論（不鑄憑證） | 同上，加 `-NoCredential` | 同上 |
| 派工（要先有憑證） | `codex-exec.ps1 -Dir <repo> -PromptFile <brief> -Quiet` | `run_in_background: true` |
| 派工前檢查 Codex | `codex-check.ps1` | 前景，`timeout` 360000ms |

## 被擋時
先照 hook 的拒絕訊息做，它會給出當下該跑的指令。下列情況照訊息做會繞圈或被誤導，改查 `references/orchestration.md` §3.5「復原表」：
- 諮詢、查版或開關指令自己被擋（前面或後面接了別的指令、註解、賦值或 `cd`，或參數、`-Dir` 路徑含 `& ; | < >`、反引號或括號）。腳本一律單獨成一條指令跑。
- 檔案工具的路徑被判為可疑，或被說成「另一個專案」（含 `.`／`..` 段、非絕對路徑、無法正規化）。
- MCP 工具被拒，訊息說有憑證也一樣：不必諮詢，停止重試並回報使用者；拒絕訊息提到的「關模式或加白名單」不是授權。
- 剛諮詢過卻被擋，或 gate 突然不見（旗標與憑證被別的 session 覆蓋、滿 8 小時自動解除、收尾動作後憑證最多只剩 3 分鐘）。

## 細節在 `references/orchestration.md`
用到才讀：§2 AGENTS.md 生成與載入註記；§3 派工簡報範本、codex-check 判讀、逾時細節；§3.5 諮詢簡報範本、權限界線、gate 規則與復原表；§5 Ultracode 分工、審查分級、模型與 effort；§5.1 官方 codex plugin 的審查指令。第一次派工前必讀 §2 與 §3。

## 1. Spec-first — 沒有 spec 不寫實作
1. 先找現有 spec：`docs/**/specs/*.md`、`*-design.md`、`*-plan.md`，找到就當真相來源。
2. 沒有就用內建 `Plan` subagent（或直接手寫）產一份：目標與非目標、任務拆解（可獨立交付步驟＋依賴 DAG）、每步驗收條件、風險與未決。
3. 取得使用者確認後才進入執行。遵守專案 CLAUDE.md 既有慣例（版本標頭、commit 格式）。

## 2. 兩層分離 — 哪些給 Codex
| 層 | 內容 | 給 Codex? |
|---|---|:--:|
| 指揮層（只 Claude） | 本流程、如何規劃、如何命令 Codex、如何審查 | ❌ |
| 共用規範層（雙方） | coding style、commit 格式、測試要求、領域知識、驗收標準 | ✅ |
- 不要把指揮層或整包 skill 倒給 Codex：它會以為自己要去指揮另一個 Codex。
- 同步＝第一次派工時單向生成 repo 根目錄的 `AGENTS.md`，只放精選共用規範。repo 沒有 `CLAUDE.md`（或 Project instructions 設為 `claude-md-and-agents-md`）時，Claude Code 也可能把這份 AGENTS.md 當專案指示載入給 orchestrator 自己（條件見載入註記）；生成前先讀 orchestration §2 的載入註記與範本。

## 3. 指揮 Codex CLI（執行層）
- **逾時與長跑**：`codex-consult.ps1`／`codex-check.ps1` 前景跑，工具 `timeout` 設 360000ms（6 分鐘）。consult 耗時依 Codex 端模型與 effort 而定，`ultra` 下通常超過 6 分鐘；超過時工具自動轉背景、完成後通知，照續行規則等通知。進行中的諮詢逐字稿是 0 bytes 屬正常（stdout 只承載最終回覆），不要以空檔判失敗；派工的逐字稿在呼叫 codex 之前就寫好 `DISPATCH` 與 `BASELINE` 段，之後到 codex 結束前不再增加也屬正常。不會自動轉背景的情況（`--bare`、`CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`）與 unattended session 的背景時限見 orchestration §3「逾時與長跑」。`codex-exec.ps1` 派工用 `run_in_background: true`（重任務常超過工具 10 分鐘上限）。逐字稿與最終回覆落地 `~/.claude/super-mode-logs/`。
- **派工前確認 Codex 版本與能力面**：跑 `scripts/codex-check.ps1`。「有新版」是情報、不是更新指令：更新可能造成參數、外掛或行為漂移，先問使用者。漂移警示是提醒、不是閘門。快取與 `-Force`／`-UpdateBaseline` 的判讀見 orchestration §3。
- **派工也要憑證**：`codex-exec.ps1` 是 workspace-write 執行者，gate 不會無條件放行，派工前要有 20 分鐘內的憑證（先做 §3.5 諮詢）。每步產一份自足的任務簡報；少了驗收條件或輸出合約，交回的東西無法機器驗收（格式見 orchestration §3）。
- **交回後的審查**照核心規則第 6 條。分級見 orchestration §5：預設單線審查，安全敏感或架構層變更才開三鏡頭。逐字稿只在驗收證據不足、退回重做或除錯時抽段讀。

## 3.5 諮詢節奏（advice gate）
**每個里程碑諮詢一次，另在任何不可逆動作前諮詢一次。** 里程碑內的例行判斷（要不要退回、diff 疑點、下一步順序）併入下一次里程碑諮詢批次問。可不問：純閒聊、純狀態回報、純唯讀探索（Read／Grep／ls）。
- **節奏不是憑證期限**：憑證是與里程碑無關的 20 分鐘硬限，收尾動作（commit／push／merge／publish／deploy）放行後剩餘有效期縮短為最多 3 分鐘，`codex-exec` 派工也不延長它；長派工後的回寫或同里程碑的下一步可能要再諮詢一次。里程碑收尾的回寫排在 commit 前那次諮詢之後，就不必多問；中途可能逾時的，把待決問題併進同一份簡報。
- **簡報**：一次批次列出本里程碑所有待決問題（現況數據、候選方案、你的初判，請它挑戰假設）；待執行動作與一般討論題分開列，每個待執行動作都要求逐項裁決、解除條件與相依關係。結尾固定要求「最終回覆第一行必須是 `ALLOW: <理由>` 或 `BLOCK: <理由>`」。範本見 orchestration §3.5。
- **首行裁決**：格式是 `^(ALLOW|BLOCK)\s*:`，大小寫敏感，動詞與冒號之間允許空白。首行不合格式、回覆空白或過短時，`codex-consult` 以 exit 43 結束、不鑄造憑證；既有憑證不動，但不得憑它執行原動作。首行不合格式時整份回覆都不算裁決，內文標 ALLOW 的項目也不算：照 `CONSULT_NO_VERDICT` 訊息在簡報結尾補上首行裁決要求後重問一次，取得合法首行前不執行；重問仍不合格就不做並回報使用者；回 `BLOCK` 照核心規則第 2 條。批次諮詢的首行只是整體摘要，能做哪些看內文的逐項裁決。回覆空白或過短（`CONSULT_UNUSABLE_ANSWER`）通常代表諮詢沒有發生，照「Codex 失敗時」處理。這道檢查只確認輸出形式合格，不判斷答得對不對，也不強制核心規則第 2 條。討論模式（`-NoCredential`）、`-SchemaFile` 模式的門檻與 exit 45 見 orchestration §3.5「首行裁決」。
- **憑證綁路徑**：shell 動作（含 `codex-exec.ps1`）比對 session cwd，不是腳本的 `-Dir`；檔案工具比對 `file_path`。諮詢的 `-Dir` 要同時涵蓋兩者，寫法與之後動作的路徑相同（`-Dir .`、8.3 短名、junction 都會被當成另一個專案）。要派工到姊妹目錄、worktree，或 session cwd 在專案上層時，先看 orchestration §3.5「憑證」。
- **Claude 負責裁決，但不得自行推翻仍有效的 BLOCK**：對照、調和、必要時反駁或提替代方案，再決定；有分歧向使用者說明。BLOCK 怎麼解除見核心規則第 2 條。
- **consult 不是隔離的顧問**：簡報會送到 Codex 並落地逐字稿，全域規則的隱私條款照舊適用（只放最小必要證據，敏感個資／財務明細先去識別化）。`--sandbox read-only` 只約束受沙箱保護的指令：命中使用者 execpolicy allow 規則的指令在沙箱外執行，也不能由它推論 MCP server、帳號 app 與 hooks 的外部副作用受到同樣限制；consult 的實際能力取決於使用者的 Codex 設定（orchestration §3.5「諮詢權限界線」）。
- **gate 攔什麼**：matcher 列到的狀態改變動作（檔案寫入、非唯讀或無法判定唯讀的 shell／Monitor、MCP 寫入／外發、外發／排程／發佈／worktree 內建工具）要 20 分鐘內的憑證。免憑證的只有唯讀動作、`codex-consult`／`codex-check`／`super-mode` 的腳本呼叫，以及 scratchpad 與 `~/.claude` 的檔案工具寫入；例外與完整規則見 orchestration §3.5「硬性強制」。
- **非超級模式的日常討論**走全域規則（`~/.claude/CLAUDE.md`「Codex 討論夥伴」）：決策型輸出交付前用討論模式（`-NoCredential`）：不鑄憑證，不會替並行的超級模式 session 解鎖動作。超級模式啟用時以本節節奏優先、照常鑄憑證，不雙重諮詢。

## 4. 里程碑回寫 md
每完成一步或里程碑，立即回寫規格 md：勾掉項目、記錄決策與偏差、升版、更新未決。回寫時在 md 的續作註記帶一句「續作前先重新呼叫超級模式 skill，並查 gate 狀態」；每個里程碑開始前自己也照 §0 查一次。可提議接 Stop／PostToolUse hook 強制回寫。

## 5. Ultracode 疊用
ultracode 開啟時：理解／設計／審查階段用 Workflow 多代理（唯讀分析），派工仍走 `scripts/codex-exec.ps1`。單一 writer 與子代理的規則是核心規則第 4、5 條；分工表、理由與 ultracode 的啟用條件、成本見 orchestration §5。要靠 Workflow 派多代理前，先確認當下 session 真的有 `Workflow` 工具。
- **超級模式期間不用官方 codex plugin 的 `/codex:rescue` 與 `/codex:transfer`（若有安裝）**，不開它的 Stop review gate（`/codex:setup --enable-review-gate`），也不把 `codex-companion.mjs` 加進 gate 白名單。審查類 `/codex:review`／`/codex:adversarial-review` 可在憑證窗內直接用、不必關超級模式。理由與操作規則見 orchestration §5.1。
- **fan-out 只用在真正獨立的工作分支**（多檔平行調查、彼此無依賴的研究線）。是否派子代理取決於 harness 與任務；主線幾個工具呼叫內做得完的事別外包，N 個平行子代理各自撞 gate、各自回報只會拖慢主線。
- **模型與 effort 靜默繼承**：Workflow／Agent 呼叫不指定 `model`，也不指定 `effort`，那是使用者依任務自己調的旋鈕。「省略時跟隨 session 值」只在沒有其他覆寫時成立（自訂子代理 frontmatter、`CLAUDE_CODE_SUBAGENT_MODEL`、`CLAUDE_CODE_EFFORT_LEVEL`、`CLAUDE_CODE_SUBAGENT_EFFORT` 等環境變數），而且子代理模型與主對話不同時 effort 不跟 session；清單與優先序見 orchestration §5。
- **不自行降階**：降階要有具體理由，不是「唯讀階段就降一階省額度」的反射動作。本機姿態：Sonnet 可接受、Haiku 不可（理由見 orchestration §5）。
- 子代理的工具權限由 `agentType` 決定（唯讀階段用 `Explore`／`Plan` 這類唯讀 agent type）；call-time 沒有 `tools` allowlist、`permissionMode`、`maxTurns` 這些參數，別憑空發明。

## 收尾
一輪結束回報：完成了哪些步驟、改了哪些檔、md 規格升到哪版、還有哪些未決與下一步、是否該退出超級模式（任務收斂就建議退出）。
- 退出時跑 `scripts/super-mode.ps1 -Off`（清旗標與憑證、解除 consult-gate）。忘了跑會殘留擋到之後的 session；hook 的 8 小時自動解除只是最後保險（§0）。
- `-Off` 會順手刪掉 `~/.claude/super-mode-logs/` 頂層超過 14 天的 consult／exec 逐字稿；要保留的逐字稿或驗收證據，跑之前先移出頂層或另行備份。
- 只想清逐字稿、不關模式：跑 `scripts/super-mode.ps1 -Cleanup`（`-DryRun` 只預覽）。不要為了清檔去跑 `-Off`：它會清掉全機共用的旗標與憑證，可能關掉別的 session。清理範圍與錯誤哨兵見 orchestration「收尾與清理」。

## Codex 失敗時
不自行換模型、不斷言原因：把腳本印出的哨兵訊息與逐字稿路徑原樣回報使用者。連續諮詢失敗 2 次以上就停下回報，不在額度最稀缺時空轉；§3.5 的首行格式重問只算一次。
- **疑似額度／認證失敗**＝exit 42 且 stderr 有 `CONSULT_UNAVAILABLE_QUOTA`，兩者缺一不可；只有 exit 42 是 codex 自己的退出碼，照一般失敗處理。命中也只是疑似，不要對使用者斷言「額度用盡」。命中時停手、不重試諮詢；討論模式（`-NoCredential`）就以純 Claude 結論交付，不要提議 `-Off`：旗標與憑證是全機共用的。超級模式是本 session 開的，才可在使用者同意、先照「收尾」保全逐字稿之後跑 `-Off` 降級為一般模式，由 Claude 完成剩餘工作。
- **exit 46**＝逐字稿或暫存 I/O 不可用或寫壞，屬環境問題，不鑄造新憑證（既有憑證不動）。看哨兵分辨諮詢有沒有送出；Codex 已執行但輸出未經判準驗證的，不能當成有效諮詢。
- **安全政策拒答**＝`ERROR:` 訊息的內容提到 cybersecurity 這類安全字樣；只看外形（stderr 只有一行 `ERROR:`）不算，容量不足、登入失效也長那樣。它不是配額訊號：原樣回報使用者，不自行重試或換模型。
- **模型容量不足**（`Selected model is at capacity`）是暫時性的：可隔一會兒重試一次，計入連續失敗 2 次就停的上限，不自行換模型。派工（`codex-exec`）重試前先照核心規則第 6 條核對 worker 有沒有改檔。

判讀細節見 orchestration「失敗 runbook」。

---
**本機備註：** Codex 沙箱進不到 WSL UNC 路徑（`\\wsl.localhost\...`）：改由 Claude 讀檔，把證據餵給 consult 提供第二意見（權限界線見 §3.5）。腳本怎麼呼叫 Codex CLI 見 orchestration「本機備註」。

> **授權告示**：本檔「核心規則」第 6 條句尾的規則（未經使用者同意不接手實作）改寫自 OpenAI codex-plugin-cc v1.0.5–v1.0.6（Apache-2.0），已中譯並修改。見 Codex-for-CC repo 根目錄（https://github.com/rockon8765/Codex-for-CC）的 LICENSE、NOTICE 與 THIRD_PARTY_NOTICES.md。
