# 上游漂移稽核（增補）：超級模式 skill vs Claude Fable 5.2／gpt-6.3-astra、Claude Code 2.1.345／2.1.346、Codex CLI 0.177.4（2026-12-14）

> 版本：v1.0（2026-12-14）｜狀態：**稽核當下唯讀**（未動產品碼、未改既有文件、未 commit）；之後依使用者裁決執行了 §5 的一部分，見下面的執行紀錄｜受 [`AGENTS.md`](../AGENTS.md)「個人工具模式」約束
> 接續：[`AUDIT-upstream-drift-2026-10-17.md`](AUDIT-upstream-drift-2026-10-17.md)（以下稱「10/17 稽核」）。10/17 稽核與之後登錄進 [`backlog.md`](backlog.md) 的項目都是 baseline，**本檔只列差異**。
> 觸發：使用者要求「因為模型更新了不少，請針對 Fable 5.2 和 gpt-6.3-astra 做一次稽核，感覺應該可以簡化不少」。所以本輪比前幾輪多一個問題：**哪些文字與機制可以拿掉**。
> 方法：3 條研究線（Claude Code changelog 與文件、Codex release 與原始碼、兩家官方模型指引）→ 3 個對抗驗證者逐條重讀一手來源、預設嘗試推翻（42 條判決：18 確認、24 修正、0 推翻）→ 主線親跑本機 probe 與量測 → Codex 反方諮詢 → Claude 裁決。證據狀態沿用：`CONFIRMED`＝親讀一手來源或親跑指令；`CANDIDATE`＝只有第三方報告或讀碼推論；`INCONCLUSIVE`＝證據矛盾。
>
> **出處**：本檔引用的 Codex CLI 文案出自 openai/codex（Apache-2.0）；見 repo 根目錄的 [`LICENSE`](../LICENSE)、[`NOTICE`](../NOTICE) 與 [`THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md)。
>
> **執行紀錄（2026-12-15 補記）**：§5 第 1、2 批在 commit `8ded38b` 執行；第 3 批第 2 項（審查輸入）屬 §6.1，同一個 commit 做掉。第 3 批第 4 項在 `03b70ca`（PR [#16](https://github.com/rockon8765/Codex-for-CC/pull/16)）。第 3 批第 1、3、5 項與第 4 批第 1 項在 PR [#17](https://github.com/rockon8765/Codex-for-CC/pull/17)。不在稽核範圍內、但屬同一個配額判準的 workspace 額度文案在 PR [#18](https://github.com/rockon8765/Codex-for-CC/pull/18)。尚未執行：第 3 批第 6 項、第 4 批第 2 項、「量測後再議」與「交使用者裁決」各項。逐項現況以 [`backlog.md` 的 2026-12-14 登錄](backlog.md#drift-1214)為準；本檔其餘內容維持撰寫當時的敘述，沒有回頭改寫。

---

## 0. 結論

**介面面：主要 wrapper 依賴的介面未遭移除；但有多項條件式的行為變更**（措辭採 Codex 反方第 1 點），其中 approval 是本機逐字稿直接證明的主要漂移。wrapper 用到的 `codex exec` 旗標在 0.177.4 都還在；Claude Code PreToolUse 的 exit 2 契約不變；`tests/run-windows-suite.ps1 -Mode repo` 20／20 通過；`codex-check -Force` UP-TO-DATE、smoke `CODEX_OK`。與前幾輪一樣，這只覆蓋「介面存在＋基本執行」。

**「可以簡化不少」成立，但簡化的是文字與資訊分層，不是機制，也不是 Codex 的權限設定。** 平常要讀的內容可以少掉一半左右；靠「刪歷史」能拿掉的只有一小部分，其餘要靠重排、去重與搬移：

| 類別 | 量 | 處置 |
|---|---|---|
| 純歷史（舊版本差異、過往實測、訂正沿革） | `SKILL.md` 11%、`orchestration.md` 5%（Codex 逐段標記重算；我的句子層級算法得 23%／17%，那是「要改寫的句子」上限，不是可刪量） | 可刪：改寫成只描述現況 |
| 維護追蹤連結、逐欄出處 | `SKILL.md` 6%、`orchestration.md` 16% | 可搬：併入 `THIRD_PARTY_NOTICES.md` 與維護者文件 |
| gate 邊界枚舉（`orchestration.md:136–142`） | `orchestration.md` 的 34% | **只能搬一部分**：完整枚舉搬走，但安裝副本要留一張簡短復原表（§8 第 6 點） |
| 同一規則在 `SKILL.md`、`orchestration.md`、hook 訊息、全域規則各寫一份 | 未量化 | 去重：每條規則只留一個維護來源 |
| gate、憑證、單一 writer、不可逆動作前諮詢、首行裁決、AC 與完成判準 | — | **不因模型升級而刪**：補的是 harness 限制，不是模型能力 |

模型升級支持的改動都是「改寫」而不是「刪除」：

- **Fable 5.2**：含 never 的禁令被當成絕對規則，累積的謹慎條文會讓它多要核准（`SKILL.md` 有 98 處粗體、28 個絕對用語）；長任務有時提早結束回合，而目前的文字有大量停止條件、沒有一條總體續行規則。越照字面遵守，文字裡的小漏洞越會變成實際錯誤，例如「收工後只讀 `_last.txt`＋`git diff`」會漏掉未追蹤的新檔。
- **gpt-6.3-astra**：官方指引有一段直接支持「部分受阻時完成其餘工作、改交不同成果前先問」，所以 worker 簡報的 `BLOCKED` 可以明確成「只擋受影響的 AC」。放寬決策邊界、刪自驗要求則沒有依據，repo 內也沒有 prompt 行為的 eval。

**行為面差異**（依處置順序；嚴重度另列）：

| # | 一句話 | 證據 | 嚴重度 |
|---|---|---|---|
| D1 | **`SKILL.md` 實測 13,936 tokens，壓縮後只重掛前 5,000**。切點在第 45／46 行：§3.5 諮詢節奏整段、§5 三條鐵則、收尾與額度 runbook 都在切點之後。官方解法是把最要緊的規則放最上面，或重新呼叫 skill 還原全文 | CONFIRMED（官方 skills 文件＋`count_tokens` 實測）／壓縮後實際行為未 live | 中 |
| D2 | **`codex exec` 不再強制 `approval_policy=never`**（0.174.0）。本機 consult 與 smoke 的 banner 自 0.174.0 起是 `approval: on-request`，並印出「configured to ask a human for approval」警告。`SKILL.md:55`、`README.md:22`、`backlog.md:224` 的 `approval_policy=never` 已不成立。兩種設定下「需要人類核准的請求」在 headless 都是被拒，差別在未信任專案與自動審查流程（§8 第 4 點）；對 workspace-write worker 的實際影響未量測：12-04 之後沒有任何派工逐字稿 | CONFIRMED（上游 PR＋312 份逐字稿 banner）／對 worker 的影響是推論 | 中 |
| D3 | **gpt-6.3-astra／`ultra` 的 consult 全部超過 6 分鐘**：9 份、9.2–16.4 分鐘。`SKILL.md:44` 的前景 timeout 6 分鐘在目前設定下必定轉背景，文內的耗時樣本全是已退役模型 | CONFIRMED（逐字稿時間戳）／多份同時起跑，單跑耗時未隔離 | 低～中 |
| D4 | **`SKILL.md:70` 的 effort 繼承敘述缺兩項**：`CLAUDE_CODE_SUBAGENT_EFFORT`（changelog 記 2.1.316，env-vars 頁寫 2.1.315）；2.1.317 起子代理模型與主對話不同時，effort 用該模型的儲存值或預設值，不跟 session。Fable session 下內建 Explore 跑 Opus（限訂閱、Console、或經 `ANTHROPIC_BASE_URL` 的 gateway） | CONFIRMED（changelog＋文件）／版本歸屬一處 INCONCLUSIVE | 低 |
| D5 | **Mods 但書要改寫**（`SKILL.md:10`、`:56`，backlog `CC-MODS-GATE-OVERRIDE`）：「只有 managed settings 的 hook 是最終決定」過於簡化。現況是內建 guard `sec-default@builtin` 載入時（預設條件：managed settings、`managed-mcp.json`、或該 session 以 Team／Enterprise 帳號 `/login`），mod 的 `tool.check` 核准推翻不了任何 settings 檔的 PreToolUse 擋下；`tool.call` 不呼叫 `next` 的短路仍成立 | CONFIRMED（文件，只有現況、無版本歸屬） | 低 |
| D6 | **Claude 自寫的 mod 會落在 gate 的寫入豁免內**：2.1.321 起 auto／bypass 模式下不詢問就啟用，存在 `~/.claude/dev-mods/<session-id>/`；mod 的 `$.fs`／`$.process` 可略過 PreToolUse hook。gate 原始碼（`windows/hooks/super-mode-consult-gate.js:731–744`、`:808–822`）在 `~/.claude` 下只把旗標、憑證、`settings*.json`、`.codex-check-*`、`hooks\` 與特定檔名（`*.ps1`、`package.json` 等）排除在豁免之外，`dev-mods\` 不在其中；同理 `skills\**\hooks\hooks.json`（skills-directory plugin 的 hook）也不在。gate 的定位本來就不是安全邊界，所以這是「自律提醒有個洞」，不是新的越權。Codex 另以記憶體模擬呼叫兩平台 hook 的 `decide()`（旗標開、無憑證）：寫入 `dev-mods/…/plugin.json`、`hooks.json`、`register.js` 都放行 | CONFIRMED（文件＋讀碼＋Codex 模擬）／Claude 端是否真的載入並執行未 live | 低～中（待驗） |
| D7 | **`-c/--config` 標為棄用**（0.175.0），只接受凍結清單內的舊鍵。wrapper 用到的 `memories.*`、`project_root_markers` 都在清單內，短期不會壞；但上游明講清單不再加新欄位，之後要加的控制得走專用旗標或 config 檔 | CONFIRMED（PR＋0.177.4 原始碼＋`--help`） | 低 |
| D8 | **Codex 小項**：`-o` 輸出檔在執行前就開檔並拒絕 symlink、reparse point、多重硬連結（0.168.0）；API key 的 spend-limit 文案不在 `codex-consult.ps1` 的配額 regex 內；`exec review` 搭 `--output-schema` 由「接受但忽略」改為報錯（0.176.0） | CONFIRMED | 低 |

**10/17 的項目狀態**：D1（無 Git Bash fail-closed）不變，另有 2.1.309／2.1.316 修正「在 PowerShell 跑的 hook exit 2 不擋」，與本 gate 的關係未驗。D2-a（#47464）與 D3（#53943）兩個 issue 都仍 open、無維護者確認。D5（consult 跑在 `ultra`、渲染主動委派文字）在 0.177.4 與 gpt-6.3-astra 下重測，結果相同。

---

## 1. 受驗 tuple

| 項目 | 值 | 來源 |
|---|---|---|
| repo | `claude/ecstatic-sammet-20b4c8` @ `910819e`，working tree 乾淨（本檔除外） | `git status` |
| Claude Code（**實際執行 hook 的**） | Desktop 內建 `2.1.345` | 執行中的 `claude.exe` 路徑 |
| Claude Code（CLI） | `2.1.346`（npm latest 2.1.346、stable 2.1.332） | `claude --version`；`npm view` |
| Claude 端模型 | Fable 5.2（`claude-fable-5-2`）；Claude Code 內預設 effort `medium` | session；官方 model-config 頁 |
| Codex CLI | `0.177.4`（npm latest；alpha 0.178.0-alpha.5） | `codex --version` |
| Codex 有效設定（smoke banner） | model `gpt-6.3-astra`、sandbox `read-only`、approval **`on-request`**、reasoning effort **`ultra`**；帶 human-approval 警告 | `codex-check.ps1 -Force` |
| `~/.codex/config.toml` | `model="gpt-6.3-astra"`、`model_reasoning_effort="ultra"`、`service_tier="default"`（10/17 是 `"priority"`）、頂層 `sandbox_mode="workspace-write"`、`notify=[…,"turn-ended"]`、`[windows] sandbox="elevated"`；沒有 `approval_policy` 行 | 唯讀 grep |
| `codex-check` baseline | 2026-11-06／0.167.0 → plugins +5、features +24／−2；未更新 baseline | `codex-check.ps1 -Force` |
| 安裝副本 vs repo | hook 相同；`SKILL.md`（差 1 行）、`scripts/super-mode.ps1`、`tests/off-cleanup.tests.ps1` 是舊版。超級模式目前 OFF | 檔案比對 |

---

## 2. 方法與限制

- 研究線與驗證者都是唯讀；依全域規則，子代理不發起 Codex 諮詢。主線以外的 Claude 工作依使用者當日指示改用 Claude API 計費（headless `claude -p`，模型固定 `claude-fable-5-2`，輔助模型環境變數一併釘住），Codex 諮詢照舊走 Codex 額度。
- 驗證判決：Claude Code 11 條（2 確認、9 修正）、Codex CLI 18 條（9 確認、9 修正）、模型指引 13 條（7 確認、6 修正）。沒有整條被推翻的；修正集中在三類：把窗口前就有的功能當成新功能、掉了限定詞、把推論寫成來源原文。本檔只採用驗證後的敘述。
- 本機 probe 只用離線指令：`codex exec --help`、`codex features list`、`codex debug models`、`codex debug prompt-input`、Anthropic `count_tokens` 端點（不產生內容）；並讀 `~/.claude/super-mode-logs/` 的逐字稿 header。
- **未做任何 live 重現**：壓縮後 skill 重掛的實際截斷、approval 改變對 workspace-write worker 的影響、dev-mods 是否繞過 gate、skill frontmatter hook 是否在子代理內觸發、`--ignore-rules` 與 profile 檔的實際效果，全部只到文件或讀碼層。
- **覆蓋缺口**：Claude Code changelog 窗口內 4,198 條只讀了 1,650 條（關鍵字過濾）；npm 上有 6 個版本沒有 changelog；Codex 0.177.4 的 release notes 是空的、所有 alpha 沒有 notes；OpenAI 與 claude.dev 的頁面只透過抓取工具的摘要讀到，不是逐字原文；gpt-6.3-astra 上市才 3 天，「官方沒有 6.3 專屬 prompting 指南」只能算「沒找到」。
- **程序事故**：(1) API 子行程第一版用 `--bare`，沒有網頁工具，兩趟驗證白跑（3.48 美元）。(2) Claude Code 驗證的網頁版被要求重掃 1.6 MB 的 changelog，撞到 15 美元上限、沒有產出（15.31 美元）；改成只讀研究線已存在本機的原文後，同一份工作 1.89 美元完成。(3) 網頁內容中有三處寫給 AI agent 的文字（文件頁檔頭的搜尋端點指示、`llms.txt` 導覽註記、指南內的 system prompt 節錄），都當資料處理，沒有照做。
- API 花費合計約 37 美元，全部只用到 `claude-fable-5-2`。

---

## 3. 上游變更

### 3.1 Claude Code 2.1.302 → 2.1.346

| 項目 | 現況 | 證據 | 對 skill 的影響 |
|---|---|---|---|
| PreToolUse exit 2、matcher 語義、背景指令時限 | 契約不變。窗口內的相關修正：2.1.309、2.1.316 修「在 PowerShell 跑的 hook exit 2 不擋」；2.1.319 修 Desktop 忽略以 connector 名稱寫的 matcher；2.1.326 讓 JSON `decision: block` 在更多情況成立 | CONFIRMED（changelog） | `SKILL.md:28`、`:41`、`:44`、`:56` 的現況敘述仍正確 |
| `shell: "powershell"` 的 hook | 2.1.309：無 Git for Windows 時，帶 `shell: "powershell"` 的 PreToolUse hook 不再 fail-open | CONFIRMED | 10/17 PROPOSAL「snippet 明設失敗語義」的三種寫法少一個差異 |
| 子代理 effort（D4） | `CLAUDE_CODE_SUBAGENT_EFFORT`；2.1.317 起模型不同時不跟 session effort | CONFIRMED／版本一處 INCONCLUSIVE | `SKILL.md:70` 事實句要補 |
| Mods 與 guard（D5） | guard 載入條件決定 `tool.check` 核准能否推翻 settings hook；管理員可改 guard 選項或整個移除 | CONFIRMED（文件，無版本） | `SKILL.md:10`、`:56` 改寫；不能寫成「guard 在就最終」 |
| Claude 自寫 mod（D6） | 2.1.321：auto／bypass 模式不詢問就啟用；`dontAsk` 不載入；`disableSideloadFlags` 可擋。`$.tool.call`／`$.mcp.call` 文件只說略過 permission rules 與詢問，沒說略過 PreToolUse hook | CONFIRMED（文件） | gate 的 `~/.claude` 寫入豁免涵蓋 `dev-mods/`（推論） |
| skill frontmatter `hooks` | 2.1.0 就有，不是窗口新增。叫用 skill 後才註冊，到退出或 `/clear`、`/resume` 才移除；2.1.304 加上每來源上限，**超限時整個 skill 的 hook 靜默不註冊**；2.1.345 起 auto mode 忽略 skill hook 的核准。官方 skills 文件自己建議「每次都必須成立的規則」放 settings 或 plugin hook | CONFIRMED；是否在子代理內觸發找不到依據 | 不能取代 settings gate（§7） |
| skills-directory plugin | `~/.claude/skills/` 下帶 `.claude-plugin/plugin.json` 的資料夾會當 plugin 載入；2.1.327 起 `/status` 列出永遠不會命中的 matcher | CONFIRMED；`${CLAUDE_PLUGIN_ROOT}` 在這種 plugin 的寫法未確認 | 打包替代方案（§7） |
| Code Mode | 2.1.323：實驗性、預設關、只在互動式 terminal（Desktop 不支援）。工具名 `REPL` 出自文件，不在 changelog | CONFIRMED | matcher 未涵蓋 `REPL`，但對 Desktop 無意義 |
| fork 子代理 | 2.1.302：Desktop、VS Code、`-p`、Agent SDK 預設開；Desktop 主對話派出的子代理一律背景 | CONFIRMED | `SKILL.md:65`「子代理被擋就回報主線」的路徑不變 |
| Windows 孤兒程序 | 2.1.337（退出時指令比 Claude Code 活得久，限高負載機器）、2.1.341（退出 app 後續跑、rewind 後的背景指令）。2.1.336 修的是「被停止後續跑」，不是退出情境 | CONFIRMED | 10/17 D4 的「程序樹未驗」可部分降級；整棵 `PowerShell → cmd → codex` 仍未 live |
| MCP `built_in` 欄位 | 2.1.337 changelog 提到，但 hooks 文件全檔找不到這個欄位 | INCONCLUSIVE | 10/17 PROPOSAL「改讀 `mcp_server.source`」目前沒有欄位形狀可依 |
| 安全公告 | 10/13 之後只有 GHSA-5xjx-9qx6-jcrv（macOS Edit TOCTOU，2.1.251 修） | CONFIRMED | 無影響 |
| 官方 Codex 整合 | 無新增；`openai/codex-plugin-cc` 仍是 v1.0.6（2026-07-08） | CONFIRMED | 無影響 |

matcher 未涵蓋、名稱看來能對外或改狀態的內建工具（`SendMessage`、`SendUserFile`、`ShareOnboardingGuide`、`Agent`、`Workflow`、`Skill` 等）都不是窗口內新增，屬 baseline 已登錄的 `SENDUSERFILE-SURFACE` 類。

### 3.2 Codex CLI 0.164.0 → 0.177.4

| 項目 | 現況 | 證據 | 對 skill 的影響 |
|---|---|---|---|
| approval（D2） | 0.174.0（PR #63515）：exec 對新 thread 採用設定的 approval；需要人類審核時在 stderr 警告並立即拒絕。0.175.0 曾在四個條件同時成立時預設 `auto_review`，0.176.0 改回交給使用者。「trusted 專案預設 `on-request`」只見於原始碼，不在 PR 或文件 | CONFIRMED（PR＋banner） | `SKILL.md:55` 等三處要訂正。**不建議** wrapper 明傳 `-c approval_policy="never"`（§7） |
| gpt-6.3-astra | 0.177.3（12-11）成為 bundled 目錄的預設，需要 CLI ≥0.177.0。effort：`low`、`medium`（預設）、`high`、`xhigh`、`max`、`ultra`、`persistent`（預算 86,400 秒，只有這個模型宣告） | CONFIRMED（release＋目錄 JSON＋`codex debug models`） | `SKILL.md:44` 的樣本、`:77` 的 Daybreak 段（目錄標 `daybreak_availability: unavailable_for_model`） |
| `-c` 棄用（D7） | 0.175.0（PR #65357）。官方指名的替代是專用旗標或 `config.toml`，沒有提 profile | CONFIRMED | wrapper 現用鍵不受影響 |
| `-p/--profile`、`--ignore-rules`、`--ignore-user-config` | **都早於本窗口**（0.163.0 就有，10/17 已列為候選）。profile 檔是 `~/.codex/<name>.config.toml`，疊在 user config 之上；`agents.enabled`、`notify`、MCP、plugin 能否放進去，文件沒寫。`--ignore-user-config` 會連 `model` 與 effort 一起丟掉 | CONFIRMED（文件）／profile 內容 UNVERIFIED | 簡化候選（§5 第 2 批） |
| 多代理控制 | `features.multi_agent` 棄用（0.168.0）；`agents.enabled=false` 是官方文件唯一的關閉方式；`multi_agent_v2` 開時優先序較高 | CONFIRMED | 10/17 E2 的但書不變 |
| `-o` 輸出檔（D8） | 0.168.0：執行前開檔並持有 handle，拒絕 symlink、reparse point、多重硬連結 | CONFIRMED；「祖先目錄任一層 junction 就失敗」只有 0.177.4 讀碼 | macOS 把 `~/.claude` 做成 symlink 的使用者可能受影響（推論） |
| `exec --json` | 0.176.0：新增 `spawn_agent` 事件與訊息的 `phase`。`item.completed` 是合成的，不代表子代理做完；`phase` 是選填 | CONFIRMED | 只能回答「有沒有派」；最終回覆仍以 `-o` 檔為準 |
| Windows PowerShell hook 退出碼 | 0.174.0（PR #64013）修了 PowerShell `-Command` 的退出碼；#54072 同日關閉但沒有連結 PR，兩者的關聯是從日期推的；#48183（`pwsh`）仍 open | INCONCLUSIVE | 10/17 E4 的 Windows fail-open 不能視為已修 |
| 錯誤處理 | 0.172.0：cyber／bio 政策錯誤直接結束、不重試；API key 的 spend-limit 文案是「Your API key has reached its spend limit.」 | CONFIRMED | `codex-consult.ps1` 的配額 regex 不命中這句（只影響 API key 登入） |
| 其他 | `exec resume` 還原沙箱與 cwd（0.172.0）；未信任目錄不載入專案層 config 與 MCP、新增 `--trust`（0.169.0）；hook `onFailure: block`（0.173.0）；`exec review` + `--output-schema` 報錯（0.176.0） | CONFIRMED | 10/17 E14、E19 的前提更新 |
| #47464、#53943 | 都仍 open、無維護者確認 | CANDIDATE | 不變 |

### 3.3 模型指引

**Claude Fable 5.2**（2026-11-09 推出，有專屬 prompting 頁）：

| 指引 | 限定詞 | 對 skill 的意義 |
|---|---|---|
| 含 never 的指示被當成絕對規則；想保留模型判斷的規則，改寫成「先徵求核准」 | 前提是你希望模型仍對該動作負責 | 本來就該絕對的規則維持絕對；其餘去強調語並補範圍與理由 |
| 謹慎指示經記憶、筆記、指示檔累積後，模型嚴格照做而多要核准、擱置例行工作 | 「可能」；多代理情境是早期測試的觀察 | `SKILL.md` 與全域規則的重複警語是候選 |
| 長的多步任務有時提早結束回合，`low`／`medium` 更常見 | Claude Code 對 Fable 5.2 的預設是 `medium` | orchestrator 在預設 effort 下可能在里程碑中途停手 |
| 是否派子代理取決於 harness 與任務 | `xhigh`／`max` 下自派審查子代理是 Anthropic 在一個產品裡的觀察 | `SKILL.md:67`「新一代模型更傾向主動派子代理」要改寫 |
| 壓縮後每個 skill 重掛前 5,000 tokens、合計 25,000，從最近呼叫的往回填 | 只管 `SKILL.md` 本身；`references/` 是工具讀進來的，走一般壓縮 | D1 |
| `/doctor prompt-audit` 找為舊模型寫的指示 | 需 2.1.283；預設範圍不含 skill 目錄，要傳路徑 | 可在改寫前跑一次當第二意見 |

**gpt-6.3-astra**（2026-12-11 推出）：官方只有 API 指南裡約 500 字的一節；Codex prompting 指南仍停在 6.2。那一節說的是：格式、coding style、前端設計三類籠統指示可以一次拿掉一條試；卡住時在範圍內換做法（帶例外：使用者指示、政策、真正的技術相依）；改交不同成果前先問使用者。〈Rethinking skills and prompts〉寫的是舊的 GPT-6 Astra，套到 6.3 都是沿用推論。

**effort**：官方 Codex models 頁沒寫 6.3 在 Codex 的預設 effort，只說多數任務不需要 Max／Ultra、Ultra 用子代理平行處理。API 指南的 effort 表是通用表，不是 6.3 專屬建議。

**一處文件與本機矛盾**：官方 subagents 頁說主動委派只在 web 版，本機客戶端要有直接要求或 AGENTS.md／skill 指示才派。但本機 0.177.4 在 `ultra` 下實際渲染出主動委派文字（§4.3），目錄也把 `ultra` 描述成自動委派。本機行為以本機證據為準；文件那句標 `INCONCLUSIVE`。

---

## 4. 本機觀察

### 4.1 `SKILL.md` 的 token 量（Anthropic `count_tokens`，`claude-fable-5-2`）

| 檔案 | 字元 | tokens |
|---|---|---|
| `windows/skills/超級模式/SKILL.md` | 17,258 | **13,936** |
| `macos/skills/超級模式/SKILL.md` | 17,021 | 13,688 |
| `windows/skills/超級模式/references/orchestration.md` | 30,152 | 24,131 |
| `windows/CLAUDE-global-rule.md`（每個 session 常駐） | 2,286 | 2,073 |

`SKILL.md` 逐行累計：到第 28 行 2,588；第 41 行 3,557；第 44 行 4,666；**第 45 行 4,891、第 46 行 5,157**；第 52 行 6,777；第 56 行 9,773；第 66 行 10,821；第 77 行 13,387。單行最重的是第 55 行（約 1,800）、第 56 行（約 1,200）、第 77 行（約 1,125）、第 44 行（約 1,110）、第 52 行（約 1,100）。

所以壓縮後還在的是：定位段、§0 啟用閘門、UltraCode 分辨、§1、§2、§3 的前兩條。不在的是：派工前要有憑證（第 46 行）、Codex 交回後一定要 review（第 47 行）、§3.5 全段、§4、§5 三條鐵則、收尾與 runbook。gate hook 本身不受影響（它在 settings 裡），受影響的是「為什麼被擋、該怎麼做」的說明，以及只靠自律的規則（「BLOCK 就不做」、單一 writer、子代理不呼叫 Codex）。

### 4.2 approval banner（逐字稿 stderr header）

10/17 以來的 316 份 consult 逐字稿，312 份讀得到 header：

| Codex 版本 | 份數 | `approval:` |
|---|---|---|
| 0.163.0–0.173.0（9 個版本） | 263 | 全部 `never` |
| 0.174.0、0.175.0、0.177.3 | 32、8、9（共 49） | 全部 `on-request`＋human-approval 警告 |

翻轉點與上游 0.174.0 一致，沒有例外。12-04 之後沒有 `codex_exec_*` 逐字稿，所以 worker 端是否出現新的拒絕沒有樣本。

### 4.3 `codex debug prompt-input`（0.177.4、gpt-6.3-astra、離線）

| 變因 | bytes | items | 主動委派文字 | `spawn_agent` 字樣 |
|---|---|---|---|---|
| 預設（`ultra`） | 84,339 | 7 | 有 | 8 |
| effort `high`／`xhigh` | — | 7 | 無 | 8 |
| effort `persistent` | 91,557 | 9 | 無 | — |
| `-c agents.enabled=false`（`ultra`） | 72,862 | 5 | 無 | 0 |
| `--disable multi_agent` | 同預設 | 7 | 有 | 8 |

prompt 層與 10/17 相同。**實際嘗試派子代理的比例在 6.3 明顯下降**：逐字稿裡有 `collab spawn failed`（`--ephemeral` 造成的失敗，代表模型嘗試過）的份數，gpt-6.2-astra／`ultra` 在 0.174.0 是 26／26、0.175.0 是 8／8；gpt-6.3-astra／`ultra` 在 0.177.3 是 2／9。樣本小、同一天同一批，那批簡報是否明令禁止派子代理沒有核對，所以只能說「觀察到下降」，不能歸因於模型。

### 4.4 consult 耗時（檔名時間戳 → 檔案 mtime）

| 版本／模型／effort | 份數 | 最短／中位／最長（分鐘） | 超過 6 分鐘 |
|---|---|---|---|
| 0.163.0 gpt-6.1-sol／`ultra`（10-17～10-22） | 20 | 0.2／4.2／6.9 | 2 |
| 0.164.0 gpt-6-astra／`ultra` | 40 | 1.0／5.4／12.9 | 17 |
| 0.165.0 gpt-6-astra／`high` | 23 | 0.4／4.4／9.8 | 6 |
| 0.166.0 gpt-6-astra／`ultra` | 51 | 0.1／6.8／17.3 | 28 |
| 0.166.0 gpt-6-astra／`xhigh` | 7 | 10.1／11.6／18.8 | 7 |
| 0.167.0 gpt-6-astra／`ultra` | 31 | 0.6／6.9／13.4 | 19 |
| 0.171.0–0.173.0 gpt-6.2-astra／`ultra` | 20 | 6.0／—／12.7 | 19 |
| 0.174.0 gpt-6.2-astra／`ultra` | 26 | 2.9／6.5／13.3 | 14 |
| 0.174.0 gpt-6.2-astra／`high` | 6 | 2.7／2.9／10.3 | 2 |
| 0.175.0 gpt-6.2-astra／`ultra` | 8 | 4.1／5.0／8.2 | 3 |
| **0.177.3 gpt-6.3-astra／`ultra`（12-13）** | **9** | **9.2／11.3／16.4** | **9** |

逐筆資料在 scratchpad 的 `consult-timeline.tsv`（316 列，未取樣）。12-13 那 9 份分兩批同時起跑（5 份與 4 份），單跑耗時沒有隔離；短於 1 分鐘的樣本多半是失敗或極短簡報，沒有剔除。`ultra` 從 gpt-6-astra 起就有一半以上超過 6 分鐘，6.3 是把「常超過」變成「這批全部超過」。本輪的 Codex 反方諮詢（0.177.4、單獨執行、需重算三組數字的長簡報）是 12.4 分鐘。

### 4.5 文字組成

`measure-history.ps1`（句子層級：含版本號、ISO 日期、「事實訂正」、backlog／docs 連結、舊模型名的句子）：`SKILL.md` 33／306 句、4,053 字（23%），其中 5 段帶日期的事實訂正佔 1,140 字；`orchestration.md` 40／586 句、5,052 字（17%）。粗體：98 與 141 處；絕對用語（鐵則、一律、不得、必須、絕不、永遠別、勿）：28 與 46 次。

---

## 5. 簡化提案（撰寫時**未執行**；之後的執行狀況見檔頭「執行紀錄」）

> 排序採 Codex 的替代排序（§8）：先訂正已變的事實，再重排，再搬移；Codex 權限相關的旗標全部移出預設方案。每一批都是 Windows＋macOS 一起改，`linux/` 不動。

### 第 1 批：事實訂正（純文件）

§6.1 全部。這批與要不要簡化無關，不改就是錯的。

### 第 2 批：`SKILL.md` 重排、去重、去歷史（純文件）

1. **重排，讓要緊的內容落在前 5,000 tokens 內**（用 `count_tokens` 驗收，不用估的）。驗收標準是「下列內容的結尾在 5,000 之前」，不是全檔壓到 5,000；全檔以減半為設計目標。順序：定位與啟用閘門 → 只靠自律的規則（不可逆動作前諮詢、BLOCK 就不做、單一 writer、子代理不呼叫 Codex、Codex 交回一定 review）→ **續行規則**（新增，見下）→ 指令速查（`-On`／`-Off`／consult／exec／check 與 timeout）→ 復原表的入口 → 指向 `orchestration.md`。
   - 續行規則（Codex 建議稿）：「在已授權範圍內持續完成可獨立進行的工作，直到驗收與回寫完成。背景執行中不重派、不宣告完成。遇到 BLOCK、必要授權缺失或執行結果不明時，依例外程序處理。」
   - 5,000 是重掛上限，不是保證：預算從最近呼叫的 skill 往回填，長 session 開頭啟用的超級模式可能整份不重掛。所以續作程序與里程碑回寫都要帶一句「重新呼叫 skill、查 gate 狀態」。
2. **去歷史**：帶日期的事實訂正併成現況句（以目前版本為下限，不再寫「某版起」）；`SKILL.md:28` 的 ultracode 版本沿革、`:32` 的卸載註記、`:44` 的已退役模型耗時、`:52` 的「2026-08-18 起」都改成現況。歷史留在稽核文件與 backlog。
3. **去重**：同一條規則目前在 `SKILL.md`、`orchestration.md`、hook 拒絕訊息、全域規則各有一份。每條只留一個維護來源，其餘留一句摘要加指向（`orchestration.md:7–11` 的三層分工已經這樣規定，只是沒有落實）。
4. **去強調語**：保留絕對性的只有確實要絕對的幾條；其餘改成一句理由加範圍。官方說的是 never 會被當成絕對，中文的「一律」「鐵則」與粗體是否同樣效果沒有量過，這是編輯假設。
5. **`orchestration.md`**：出處逐欄註（`:85–99`）併入 `THIRD_PARTY_NOTICES.md`，檔內只留檔頭那一行告示；§5.1 plugin 審查指令在沒裝官方 plugin 的機器上是死文字，縮成兩行並指向 `docs/plugin-reeval-2026-08.md`。
6. **gate 邊界枚舉（`:136–142`）只搬一部分**。完整的 regex 案例、歷史驗證矩陣、已知誤判清單搬到 repo 的維護者文件；**安裝副本留一張簡短復原表**，因為安裝副本沒有 `docs/`，而且「照 hook 拒絕訊息做」在三種情況會繞圈或誤導（§8 第 6 點）。復原表至少七列：無憑證／過期／收尾後降為 3 分鐘；憑證 repo 不符時分清 session cwd、檔案路徑、腳本 `-Dir`；路徑含特殊字元時兩平台各自的安全寫法；可疑路徑與正規化失敗不能靠重複諮詢解；MCP 硬拒絕時停止重試並回報；旗標與憑證被別的 session 覆蓋、8 小時解除；子代理不得自行諮詢、關模式或改白名單。

### 第 3 批：worker 簡報與審查輸入（純文件；屬待評測的候選）

1. **`BLOCKED` 明確成「只擋受影響的 AC」**：範本第 54、59、60 行的「回 BLOCKED」沒說是整個任務還是單條 AC。改成：缺少必要決策、越出寫入範圍或涉及未授權動作時，把受影響的 AC 標為 `BLOCKED` 並列出所缺決定，完成其餘不依賴它的 AC，不得自行更換交付成果。授權邊界一條不減。
2. **審查輸入的漏洞**：`SKILL.md:47`「收工後只讀 `_last.txt`＋`git diff`」與 `orchestration.md:187`「禁止全檔重讀」會漏掉未追蹤的新檔與已 staged 的內容。改成：先核對 worker 最終回覆、工作樹狀態（`git status`）與完整變更集合，再逐條驗收 AC；需要時補讀相關檔案或逐字稿。
3. **AGENTS.md 範本的 `## 限制`**（`orchestration.md:37–41`）與簡報固定核心重複，而且在沒有 `CLAUDE.md` 的 repo 會被 orchestrator 自己讀到。加上適用條件「收到超級模式派工簡報時適用」，完整契約只留在簡報。
4. **首行理由與 40 字門檻**：`orchestration.md:122` 要求首行理由 20 字內，`lib/consult-answer.js:43` 要求整份至少 40 個字母或數字。模型照字面只回一行就會 exit 43、整趟白跑。範本補一句「第二行起提供實質分析」，不動驗證器。
5. 指定 `-SchemaFile` 時，簡報寫明以 schema 為輸出格式（與第 64 行的固定分段不衝突）。
6. 其餘（「授權內裁量」改寫、「工具持續性」加停止條件、自驗去重）有道理但沒有量測，等有小型 eval 再動。Codex 提供了一份精簡版候選稿，收在逐字稿裡。

### 第 4 批：獨立小修（要改腳本或 hook）

1. 配額 regex 補 `spend limit`（Windows `codex-consult.ps1:570–572`、macOS `codex-consult.sh:380`；三種文案都不命中，Codex 已驗）。
2. 評估把 `~/.claude/dev-mods/` 列入 gate 的安全關鍵路徑（D6）。

### 量測後再議（一次只改一個變因）

- consult 前景／背景、effort、`agents.enabled` 的比較。至少涵蓋：普通唯讀諮詢、長數據驗算、workspace-write 新增檔案、部分 AC 受阻、需要核准的工具、未信任專案、gate 到期後續作；同時記錄耗時、有效權限、AC 完成率、誤判 `BLOCKED`、額外測試與委派事件。
- 若之後改成一律背景跑 consult，**不能照抄 `timeout: 360000`**：在有背景時限的環境（`-p`、Agent SDK、CI、cloud），`run_in_background` 帶的 timeout 會變成背景總壽命，6.3-astra／`ultra` 的 9 份樣本會全部被提前終止（條件式推論；互動式 Desktop 不適用）。要改的地方有三處：`SKILL.md:44`、兩平台 `CLAUDE-global-rule.md:9、11`、macOS hook 第 437 行寫死的 360000。
- consult 與 exec 的 approval 與 rules 隔離策略分開評估。`codex-check` 的 smoke 走暫存目錄、read-only，不經 consult 的完整旗標組合，也不經 workspace-write，所以 `CODEX_OK` 驗不了這類變更。

### 交使用者裁決，不自動做

- consult／exec 是否帶 `-c agents.enabled=false`，以及 consult 是否固定 effort 或改成一律背景執行。使用者 10-17 曾裁決固定 `high` 並關子代理，同日改回「跟隨 `config.toml`」；本輪只補新數據（§4.3、§4.4），不重新裁決。
- 全域規則片段（常駐 2,073 tokens）的「失敗處理」段約佔一半，可把判讀細節移到腳本哨兵訊息裡。這會動到 `~/.claude/CLAUDE.md`，照 `AGENTS.md` 需要備份與同意。
- 安裝副本落後 repo（§1），要不要同步。

---

## 6. 處置清單

### 6.1 DOC-FIX（事實已變，與是否簡化無關）

| 位置 | 現文 | 應改為 |
|---|---|---|
| `SKILL.md:55`、`README.md:22`、`backlog.md:224` | 「即使 `approval_policy=never`…」「實測觀察到…`approval_policy=never`」 | 0.174.0 起 exec 採用設定的 approval；本機有效值是 `on-request`，需要人類審核的請求立即被拒 |
| `SKILL.md:44` | 耗時樣本（gpt-5.6-sol、gpt-6-astra、gpt-6.1-sol） | 換成 §4.4；或只留一句「`ultra` 下一律會超過前景 timeout」 |
| `SKILL.md:70` | effort 繼承的例外清單 | 補 `CLAUDE_CODE_SUBAGENT_EFFORT` 與「模型不同時不跟 session」 |
| `SKILL.md:10`、`:56` | 「只有裝在 managed settings 的 hook 是最終決定」 | guard 條件（§3.1）；`tool.call` 短路仍成立 |
| `SKILL.md:67` | 「Opus 5 起；as-of 2026-09 現為…Fable 5.1」 | 去掉模型名；寫成「是否派子代理取決於 harness 與任務」 |
| `SKILL.md:71` | 「as-of 2026-09：Sonnet 5／Haiku 4.5」 | Sonnet 5.5／Haiku 5.5，或去掉版本只留姿態 |
| `SKILL.md:77` | Daybreak 段 | gpt-6.3-astra 的目錄標示 Daybreak 不適用；0.172.0 起政策錯誤直接結束。可縮成一句 |
| `orchestration.md:91`、`:92` | 「GPT-5.4 prompt guidance」 | 屬出處，隨第 2 批第 5 項搬走 |
| `orchestration.md:221`（macOS `:212`） | `codex exec review` 可搭 `--output-schema <file>` | 0.176.0 起這個組合直接報錯 |
| `SKILL.md:47`、`orchestration.md:187` | 「只讀 `_last.txt`＋`git diff`」「禁止全檔重讀」 | 看不到未追蹤的新檔；見 §5 第 3 批第 2 項 |
| `SKILL.md:44` | 「超時自動轉背景」的例外只列環境變數 | 補：`--bare` 也停用自動轉背景 |
| `README`「已知的坑」 | — | 補 `-o` 輸出檔在 worker 啟動前就開檔，logs 路徑是 symlink、reparse point 或多重硬連結時直接失敗（0.168.0） |

macOS 版對應行一起改。

### 6.2 BACKLOG-NEW 候選

| ID（建議） | 摘要 | 嚴重度 | 證據 |
|---|---|---|---|
| `SKILL-COMPACTION-CUTOFF` | D1 | 中 | CONFIRMED／未 live |
| `EXEC-APPROVAL-ONREQUEST` | D2；派工驗收時要看 stderr 有沒有新的拒絕 | 中 | CONFIRMED／影響未量測 |
| `CC-DEVMODS-EXEMPT-PATH` | D6；先 live 確認「超級模式開、無憑證、auto mode」下寫 mod 是否不被擋，再決定要不要把 `~/.claude/dev-mods/` 列入安全關鍵路徑 | 中（待驗） | 推論 |
| `CODEX-CONFIG-FLAG-DEPRECATED` | D7 | 低 | CONFIRMED |
| `CODEX-O-FILE-PRECHECK` | D8 的 `-o` 開檔檢查 | 低 | CONFIRMED／推論 |
| `QUOTA-REGEX-SPEND-LIMIT` | D8 的 spend-limit 文案 | 低 | CONFIRMED（Codex 以實際 regex 對三種文案驗過） |
| `REVIEW-INPUT-UNTRACKED` | 審查輸入限 `git diff` 會漏未追蹤檔與 staged 內容 | 中 | CONFIRMED（讀文） |
| `VERDICT-LINE-VS-MINCHARS` | 首行 20 字內理由 vs 整份 40 字門檻；Codex 直接呼叫兩平台 `testConsultAnswer()`：`ALLOW:` 加 20 個中文字 → exit 43 | 低～中 | CONFIRMED（Codex 模擬＋主線讀碼） |
| `RECOVERY-MESSAGE-LOOPS` | 照拒絕訊息做會繞圈的三種情況（路徑含 `&`、`file_path` 含 `.` 段、未列名 MCP 寫入）；MCP 拒絕訊息建議「關模式或加白名單」，可能被照字面當成授權 | 中 | CONFIRMED（Codex 模擬）／主線未重跑 |
| `UNTRUSTED-DIR-PROJECT-CONFIG` | 0.169.0 起未信任目錄不載入專案層 config 與專案 MCP，跨 repo 派工時行為會變；不要自動補 `--trust` | 低～中 | CONFIRMED（release） |

### 6.3 BACKLOG-UPDATE

- **`CC-MODS-GATE-OVERRIDE`**：D5。
- **`CC-NOBASH-FAILCLOSED`**：補 2.1.309（`shell: "powershell"` 不再改變失敗語義）與 2.1.309／2.1.316 的 PowerShell exit 2 修正。
- **E1／E2／`EXEC-NO-SUBAGENTS`**：0.177.4 重測結果相同；`features.multi_agent` 已棄用，`agents.enabled=false` 是官方文件唯一的關閉方式。
- **E13**：6.3-astra／`ultra` 的 9 份樣本全部超過前景 timeout。
- **E14**：`exec review` + `--output-schema` 現在報錯。
- **E4**：0.174.0 修了一種 PowerShell 退出碼問題，但與 #54072 的關聯未證實，`pwsh` 的 #48183 仍 open。
- **`REQUIREMENTS-SANDBOX-OVERRIDE`、`WIN-SANDBOX-MULTILINE`**：issue 仍 open，無變化。
- **10/17 PROPOSAL「改讀 `mcp_server.source`」**：`built_in` 欄位形狀未確認，暫緩。

### 6.4 已查、無差異

wrapper 用到的 exec 旗標與 stdin；`memories.*`、`project_root_markers` 鍵；PreToolUse exit 2 與 matcher 語義；背景指令時限；ultracode／Workflow 啟用條件（`SKILL.md:28`）；AGENTS.md 載入規則（`SKILL.md:41`）；`openai/codex-plugin-cc` 無更新；兩個 Claude Code 版本都高於窗口內的 GHSA 修補版。

---

## 7. 考慮過但不採的判斷

- **因為模型變強就刪 gate、憑證或單一 writer 規則**：這些補的是 harness 限制（hook 看不到的動作、憑證不讀裁決、兩個 writer 互相覆寫）。官方指引支持的是改寫語氣與搬位置，沒有支持刪除。
- **用 skill frontmatter `hooks` 取代全域 hook＋旗標檔**：沒有原生的「關」（只有退出、`/clear`、`/resume`），對不上跨 session、8 小時到期與 `-Scope`；超限時靜默不註冊；官方文件自己建議必須成立的規則放 settings 或 plugin hook。
- **改成 skills-directory plugin 打包**：旗標檔與憑證仍要留，省的只有手貼 settings snippet；`${CLAUDE_PLUGIN_ROOT}` 在這種 plugin 的寫法未確認。可留作安裝流程的獨立提案。
- **wrapper 明傳 `-c approval_policy="never"`**（我的初判第 2 批，已撤回）：收益只有消掉警告。兩種設定下需要人類核准的請求在 headless 都是被拒；`never` 反而可能放寬未信任專案裡本來要核准的普通沙箱指令（0.177.4 `exec/src/approval_warning.rs:21–22` 的註解明寫），也會改掉使用者設的自動審查流程；非 ephemeral 的 exec thread 還會把這個覆寫存下來，影響之後的 resume／fork。
- **consult 無條件加 `--ignore-rules`**（同上，已撤回）：它略過整層 user／project execpolicy，不只 `allow`，連 `prompt` 與 `forbidden` 規則一起拿掉；MCP、apps、hooks、notify 也不因此隔離，所以權限界線的說明還是得留。本機 `~/.codex/rules/default.rules` 是 11 條 `allow`、0 條 `forbidden`，所以在這台機器上沒有「拿掉禁止規則」的問題，但 repo 是給兩個平台、不只一台機器用的。要做就做成明確選項並先 live 驗證。
- **對 gpt-6.3-astra 放寬 worker 簡報的決策邊界、刪「工具持續性」或自驗要求**：沒有 6.3 專屬依據，repo 內也沒有任何 prompt 行為的 eval，改了無法知道是變好還是變壞。（「`BLOCKED` 只擋受影響的 AC」不在此列：它有 6.3 官方指引的直接依據，而且不放寬任何授權，見 §5 第 3 批。）
- **把 `--ignore-user-config` 加進 consult**：會連 `model` 與 effort 一起丟掉，與「跟隨 `config.toml`」的既有裁決衝突。
- **引用官方文件背書「prompt 禁令不是硬控制」**：文件沒這樣說。`agents.enabled=false` 是有文件依據的開關；「prompt 禁令不夠」只能當設計理由。

---

## 8. Codex 反方立場與 Claude 裁決

逐字稿：`~/.claude/super-mode-logs/codex_consult_20261214_163510_eb1021.txt`（discussion mode、`-NoCredential`、read-only；Codex 0.177.4／gpt-6.3-astra／effort `ultra`；12.4 分鐘，單獨執行；34 次 shell 呼叫全部成功）。單輪：Codex 反對我的第 2 批，我核對後接受，雙方不再有相反結論，所以沒有開第二輪。

**Codex 的總立場**：同意可以大幅縮短，但要改結論與順序——「最值得簡化的是指揮流程的文字與資訊分層，最不值得為了簡化而改動的是 Codex 的權限設定」。

**Codex 自行重算的三組數字**（它標示為「自己算過」）：approval 依版本的分布（263 份 `never`、49 份 `on-request`，翻轉點 0.174.0）與 6.3-astra／`ultra` 耗時（9／9 超過 6 分鐘，中位 11.34）都與主線一致；歷史內容佔比它用逐段人工標記重算，得純歷史 7.55%（兩檔合計），與我的句子層級 23%／17% 不同。**它標示「無法驗算」的是 token 數**（沒有可證明與 Fable 5.2 相符的 tokenizer）；§4.1 的數字是主線用 Anthropic `count_tokens` 端點量的，Codex 沒有複核。20／20 測試、smoke、Desktop 版本與 prompt-input 結果它沿用簡報，沒有重跑。

| # | 我的初判 | Codex 立場（信心） | 驗證 | 裁決 |
|---|---|---|---|---|
| 1 | 介面沒壞；唯一已證實的行為改變是 approval | 部分反對：還有 `-o` 預先綁定、`exec review`＋`--output-schema` 報錯、未信任目錄不載入專案設定、spend-limit 漏判（高） | 屬實：四項都在研究線與驗證判決裡，我在簡報把它們歸成「小項」 | **採納**：§0 改寫為「主要 wrapper 依賴的介面未遭移除；多項條件式行為變更」，並補 §6.1、§6.2 |
| 2 | 歷史約佔四分之一，可直接刪 | 反對：把「含歷史資訊的句子」當成「可刪的歷史內容」；純歷史只有 11%／5%（高） | 屬實：我的算法以句子為單位，含現行規則的句子也整句計入 | **採納**：§0 的表改用 Codex 的數字，我的數字降為「要改寫的句子上限」 |
| 3 | 歷史以外只能靠搬移 | 反對低估：還有三類能實質縮減——同一規則多份副本、AGENTS.md 範本的 worker 限制反過來約束 Claude、審查輸入限 `git diff` 會漏新檔（高） | 屬實：`SKILL.md:47`、`orchestration.md:187`、`:37–41` 原文如此；`git diff` 預設不顯示未追蹤檔 | **採納**：§5 第 2 批第 3 項、第 3 批第 2、3 項 |
| 4 | 第 2 批：wrapper 明傳 `approval_policy="never"` | 反對（高）：驗證稿說舊的 `never` 會讓危險指令與要求核准的規則直接執行，是錯的——0.177.4 原始碼在 `never` 下是拒絕或判 forbidden；`never` 還可能放寬未信任專案的限制、改掉自動審查、被非 ephemeral thread 存下來 | 部分驗證：`approval_warning.rs:21–22` 的註解我親讀屬實；`exec_policy.rs`、`mcp_tool_call.rs` 我沒有重讀，屬 Codex 讀碼 | **採納，撤回**：改列 §7。D2 的影響描述同步下修 |
| 5 | 第 2 批：consult 加 `--ignore-rules` | 反對（高）：它略過整層規則，連 `prompt`、`forbidden` 一起拿掉，不是只拿掉 `allow`；MCP、apps、hooks、notify 不因此隔離 | 屬實（官方 non-interactive 文件）；另查本機 rules 是 11 條 `allow`、0 條 `forbidden` | **採納，撤回**：改列 §7；保留為需 live 驗證的選項 |
| 6 | 第 1 批：gate 邊界枚舉搬出安裝副本，執行時照 hook 拒絕訊息做 | 有條件同意（高）：這是文件改版最高風險。它以記憶體模擬驗了三種照訊息做會繞圈或誤導的情況；MCP 拒絕訊息直接建議關模式或加白名單，可能被當成授權 | Codex 模擬（主線未重跑）；安裝副本不含 `docs/` 屬實 | **採納**：只搬完整枚舉，安裝副本留七列復原表（§5 第 2 批第 6 項）；登錄 `RECOVERY-MESSAGE-LOOPS` |
| 7 | 模型升級只支持去強調語、前移、更新、去重；6.3 的 `BLOCKED` 不動 | 部分反對（高）：(a) Fable 5.2 還支持補一條「何時繼續」，正好對上 9／9 超過前景時限的情境；(b) 6.3 官方指引有直接依據支持「部分受阻時完成其餘」，可在不放寬授權的前提下把 `BLOCKED` 限定到受影響的 AC；(c) never 的說明不能直接推到中文的「一律」「鐵則」與粗體 | 屬實：驗證判決第 4、9 條已確認這兩段官方文字，是我在初判裡收得太緊 | **採納** (a)(b)(c)；放寬決策邊界、刪自驗仍不動（Codex 也同意） |
| 8 | 把要緊規則移到前 5,000 tokens | 補充（高）：5,000 是上限不是保證，長 session 開頭啟用的 skill 可能整份不重掛；續作程序與里程碑記錄要帶重新載入的提示 | 屬實（官方 skills 文件：預算從最近呼叫的往回填） | **採納**；驗收標準改為「要緊內容的結尾在 5,000 之前」 |
| 9 | dev-mods 只登錄、不處理 | 部分反對（中高）：它模擬兩平台 `decide()`，旗標開、無憑證下寫入 `dev-mods/` 三種檔都放行；描述應升級為「gate 判定已模擬確認，端到端待驗」，並列為下一個獨立修正候選。#47464 應排在一般新風險之前 | Codex 模擬；主線讀碼結論相同 | **採納**：D6 與 §5 第 4 批；本輪不改 hook |
| 10 | （未列） | 補充（高）：首行理由 20 字內與整份 40 字門檻有落差，`ALLOW:` 加 20 個中文字會 exit 43 | 屬實：`orchestration.md:122`、`lib/consult-answer.js:43` | **採納**：§5 第 3 批第 4 項 |
| 11 | 一律背景跑是交使用者裁決的選項 | 補充：一開始就背景跑與逾時轉背景的生命週期不同，照抄 360000 會在有背景時限的環境提前終止；`--bare` 停用自動轉背景；要改有三處 | 條件式推論；三處位置我未逐一核對 | **採納為註記**（§5「量測後再議」） |
| 12 | `CODEX_OK` 代表基本可用 | 補充：smoke 不走 consult 的完整旗標組合、不走 workspace-write、不驗 logs 路徑的輸出綁定，驗不了權限類變更 | 屬實（`codex-check.ps1:37`） | **採納為註記** |
| — | 排序：先文件瘦身，再加兩個旗標 | 替代排序（高／中）：訂正行為漂移 → 重排 `SKILL.md` → 搬歷史與出處並留復原表 → 精簡 worker 簡報與審查輸入 → spend-limit 與 dev-mods → 實測前景／背景、effort、agents → 分別評估 approval 與 rules；暫緩：強制 `never`、無條件 `--ignore-rules`、plugin 化、frontmatter 取代旗標 | 事實訂正先於重排較合理：不改就是錯的，而且重排時會用到訂正後的句子 | **採納**（§5 的批次順序） |

**Codex 同意的部分**：保留諮詢、憑證、單一 writer 與驗收機制；不採 frontmatter hooks 與全面 plugin 化；effort 與委派能力分開裁決、不拿 `high` 當禁止代理的替代；`high`／關子代理／一律背景維持使用者上次選的繼承策略，等同條件比較後再議。

**分歧紀錄**：

- **目標大小**：Codex 建議「`SKILL.md` 縮短約一半」當設計目標；我原訂全檔 5,000 tokens。裁決取兩者合併：全檔以減半為目標，硬性驗收是要緊內容落在前 5,000 tokens 內——減半（約 7,000）仍超過重掛上限，光看總量不夠。
- **worker 簡報的其餘改寫**（授權內裁量、工具持續性的停止條件、自驗去重）：Codex 列了七格它「最可能出錯」的欄位並給了精簡版候選稿，但自己標明是模型自述、沒有量測。我只採納有官方依據且不放寬授權的兩項（局部 `BLOCKED`、schema 輸出格式），其餘等有 eval 再動。
- **6.3 嘗試派子代理的比例**：Codex 與主線都算出 0.177.3 只有 2／9 份有 spawn 失敗事件，並提醒「沒有失敗事件不代表沒有嘗試或成功委派」。本輪諮詢的簡報明令不派子代理，逐字稿裡沒有當日的 spawn 失敗事件（n=1，不足以下結論）。

---

## 9. 附錄：主要來源

- Claude Code：https://raw.githubusercontent.com/anthropics/claude-code/main/CHANGELOG.md ；https://code.claude.com/docs/en/hooks ；/skills ；/sub-agents ；/env-vars ；/model-config ；/permissions ；/permission-modes ；/tools-reference ；/memory ；/workflows ；/plugins ；/plugins/mods/admin ；/plugins/mods/events ；/plugins/mods/create ；/code-mode ；https://github.com/anthropics/claude-code/security/advisories
- Claude 模型指引：https://platform.claude.com/docs/en/release-notes/overview ；https://platform.claude.com/docs/en/models/fable-5-2/whats-new-fable-5-2 ；https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/prompting-claude-fable-5-2 ；https://platform.claude.com/docs/en/agents-and-tools/agent-skills/best-practices ；https://claude.dev/blog/unhobbling-agent-harnesses/ ；https://claude.dev/blog/how-the-claude-code-team-thinks-about-verification/ （claude.dev 的經營者沒有第一方證據）
- Codex：https://github.com/openai/codex/releases （rust-v0.164.0 … rust-v0.177.4）；PR #63515、#65236、#66480、#67276、#65357、#59479、#58974、#65650、#64013、#65606、#66223、#60041、#62366、#62831、#62354、#62329；issues #47464、#53943、#54072、#48183、#47483；原始碼 tag `rust-v0.177.4`（`utils/cli/src/legacy_fields.rs`、`core/src/session/multi_agents.rs`、`protocol/src/error.rs`、`core/src/config/mod.rs`）；https://learn.chatgpt.com/docs/models ；/docs/agent-configuration/subagents ；/docs/agent-approvals-security ；/docs/non-interactive-mode ；/docs/config-file/config-advanced
- GPT-6.3 Astra：https://developers.openai.com/api/docs/guides/latest-model/gpt-6.3-astra ；https://learn.chatgpt.com/docs/whats-new/gpt-63-astra ；https://developers.openai.com/api/docs/guides/reasoning ；https://developers.openai.com/blog/rethinking-skills-and-prompts-for-gpt-6-astra
- 官方橋接：https://github.com/openai/codex-plugin-cc/releases
- 本機：`claude --version`、`codex --version`、`codex-check.ps1 -Force`、`tests/run-windows-suite.ps1 -Mode repo`、`codex exec --help`、`codex features list`、`codex debug models`、`codex debug prompt-input`（預設／high／xhigh／persistent／`agents.enabled=false`／`--disable multi_agent`）、`~/.codex/config.toml`（唯讀）、`~/.claude/super-mode-logs/codex_consult_*.txt`、Anthropic `count_tokens` 端點
- 稽核工作檔（scratchpad，不進 repo）：`R1-claude-code.md`、`R2-codex-cli.md`、`R3-model-guidance.md`（研究線）；`V1L-claude-code-verdicts.md`、`V2web-codex-cli-verdicts.md`、`V3web-model-guidance-verdicts.md`（驗證判決）；`measure-history.ps1`、`count-tokens.ps1`、`consult-timeline.ps1`（量測腳本）與 `consult-timeline.tsv`（316 份逐字稿的逐筆資料）；`codex-brief.md`（反方簡報）
