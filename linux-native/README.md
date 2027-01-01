# 超級模式 · GNU/Linux 版

這份 Claude Code skill 讓 Claude 規劃與驗收，由 Codex CLI 提供第二意見、執行派工。以 [上游 `ba80088`](https://github.com/rockon8765/Codex-for-CC/commit/ba800889163120599d0add4c26a8ab8afb697c5a) 的 macOS Bash 版為基礎，對照 Windows 版的諮詢判準與工作流程。這份目錄能獨立測試，執行時不依賴其他平台。原本的 `linux/` 仍是凍結快照。

## 先離線試跑

這份移植版由 [Jao1225](https://github.com/Jao1225) 獨立維護。變更本目錄或 [Linux 版工作流程](../.github/workflows/linux-native.yml) 時，GitHub Actions 會在 Ubuntu、Node.js 22 上執行完整測試。與 macOS 共用檔案的差異只會顯示提醒。

在 repo 根目錄執行完整測試。也可在本目錄執行 `bash test.sh`。

```bash
bash linux-native/test.sh
```

只想看一次從開啟、攔截、諮詢到關閉的流程，可單跑這個測試。

```bash
bash linux-native/skills/超級模式/tests/linux-workflow.tests.sh
```

兩者都用暫存家目錄和模擬的 Codex，不必登入或消耗額度。流程測試會在暫存目錄中照實際佈局放置 skill、hook 與設定，執行範本內的 hook 命令，並確認僅大小寫不同的專案不會共用收據。`git add .` 只作為 hook 的輸入文字。

### 環境

- 以一般使用者執行。測試需能建立 symlink、變更檔案權限。暫存目錄需使用不含冒號的絕對路徑，能執行腳本，位於區分大小寫的檔案系統，且上層沒有 `.git` 或 `.codex-project-root`。若沙箱在 `/tmp` 建立了這些標記，可用 `TMPDIR=/var/tmp bash linux-native/test.sh`。
- 使用 Bash、Node.js、Git、Perl（含 File::Temp 和 File::Copy）、GNU coreutils、findutils、grep、sed、awk、diffutils 與 procps（`ps`、`pgrep`）。逐字稿寫入需要可用的 `/proc/self/fd`。本機測試環境為 Ubuntu 22.04、ext4、Bash 5.1、Node.js 22、Git 2.34。未驗證 BusyBox、WSL 掛載的 Windows 磁碟或其他不區分大小寫的檔案系統。
- 實際使用需 Claude Code 與已登入的 Linux 版 Codex CLI。讓 Claude Code 啟動的非互動 shell 也找得到 `node` 與 `codex`。版本比對會嘗試使用 `npm` 查詢，查不到時顯示 `UNKNOWN`。不需要為這份 skill 跑 `npm install`。

## 使用時會用到的檔案

| 位置 | 用途 |
|---|---|
| [SKILL.md](skills/超級模式/SKILL.md) | 啟動條件、任務分工、審查規則和指令表 |
| [super-mode.sh](skills/超級模式/scripts/super-mode.sh) | 開關、專案範圍、狀態與逐字稿清理 |
| [codex-check.sh](skills/超級模式/scripts/codex-check.sh) | 版本與可用性檢查、外掛、MCP、功能旗標與 hooks 的基準比對 |
| [codex-consult.sh](skills/超級模式/scripts/codex-consult.sh) | 唯讀諮詢與收據驗證。加 `-n` 只討論，不產生新收據 |
| [codex-exec.sh](skills/超級模式/scripts/codex-exec.sh) | 附加 worker 規則、記錄派工前狀態、比對檔案與驗證最終回覆。用 `-o` 指定交付檔會另寫 `.report.txt` |
| [PreToolUse hook](hooks/super-mode-consult-gate.js) | 依專案路徑、啟用狀態和收據時效判斷是否要求先諮詢 |
| [操作細節](skills/超級模式/references/orchestration.md) | 簡報範本、派工失敗處理與手動核對方法 |

## 設定與驗收

**這份移植版只能手動部署。** 原 repo 的 [AI 安裝流程](../docs/AI-INSTALL.md) 在 Linux 會停止。下文連結的註冊判定表只供查閱，請依這份清單操作。

1. 先跑離線測試。**複製檔案前**，在完整 repo 根目錄執行 `node tools/probe-gate-registration.js`。只有退出碼為 0 且結果為 `OK_NONE` 或 `OK_NORMAL` 才繼續。若設了 `CLAUDE_CONFIG_DIR`、有重複註冊或檢查失敗，先停止，查閱 [註冊判定表](../docs/AI-INSTALL.md#2-註冊-hook)。確認沒有其他 session 在用舊版，並備份現有 skill、hook、`~/.claude/settings.json` 和任何要改的設定。記錄哪些路徑原本不存在。遇到連結、掛載點或尚未保存的工作，先釐清再動手。
2. 將本目錄的 `skills/超級模式/` 整份放到 `~/.claude/skills/超級模式/`，保留腳本與測試 stub 的執行權限。把 `hooks/super-mode-consult-gate.js` 放到 `~/.claude/hooks/`。既有安裝請先比對，避免覆蓋自訂檔案。
3. 第 1 步為 `OK_NONE` 時，將 [設定範本](settings.snippet.json) 的項目加入 `~/.claude/settings.json` 的 `hooks.PreToolUse` 陣列，保留其他設定。若為 `OK_NORMAL`，就地核對已註冊項目的 matcher 與指令，避免重複加入。若 shell 的 PATH 找不到 Node，將指令開頭的 `node` 換成執行檔的絕對路徑。
4. 再跑 probe，確認退出碼為 0 且顯示 `RESULT_CODE=OK_NORMAL`。以下兩項應檢查安裝副本。驗證失敗先停下，還原這次更動的檔案與設定，原本不存在的項目只移走本次新增的內容。若有並行修改，先比對再還原。

   ```bash
   node "$HOME/.claude/skills/超級模式/tests/matcher-contract.test.js" --live
   bash "$HOME/.claude/skills/超級模式/tests/run-e2e.sh"
   ```

5. 在新 Claude Code session 驗證實際攔截。選擇暫存根以外的測試專案，在沒有收據且沒有其他任務依賴旗標時，執行 `bash "$HOME/.claude/skills/超級模式/scripts/super-mode.sh" on --scope "$PWD"`。嘗試用 Write 建立一個無關緊要的測試檔，應在寫入前看到超級模式提示。結束前先看下方清理範圍，再用 `bash "$HOME/.claude/skills/超級模式/scripts/super-mode.sh" off` 關閉。
6. `bash "$HOME/.claude/skills/超級模式/scripts/codex-check.sh" -f` 會連線並呼叫真實 Codex，可能使用額度。若要另外啟用常駐的 [Codex 討論夥伴規則](CLAUDE-global-rule.md)，先確認 Codex 可用，展示全文並取得同意，備份 `~/.claude/CLAUDE.md` 後才附加。若已有 `CODEX-DISCUSSION-PARTNER` 標記，只更新該區塊。

## Linux 行為與限制

- 路徑保留大小寫並解析真實 symlink。`/tmp` 和 Node 的 `os.tmpdir()` 可豁免一般暫存檔寫入。放在這些目錄下的專案也可能套用豁免。shell 路徑比對是啟發式，含空白或引號拼接的萬用字元可能漏判。
- 使用 GNU `stat` 讀取時間與大小。派工摘要用裝置號、inode 和建立時間協助判斷更名。檔案系統不提供建立時間時，inode 重用仍可能造成誤判。請核對實際變更。
- 旗標與收據由同一使用者的 session 共用。旗標有效 8 小時，諮詢收據通常有效 20 分鐘。符合格式的 `BLOCK` 也會留下收據，仍須遵守裁決及使用者授權。hook 只提醒諮詢流程，無法提供安全隔離。
- 諮詢和派工會限制 `~/.claude/super-mode-logs/` 僅限本人存取。若這個目錄是符號連結，腳本會在呼叫 Codex 前停止。派工的 `-o` 只接受一般檔案路徑，需能在同一目錄建立暫存檔並原子替換目標。指定 `-s` 時，CLI 負責套用 schema，派工腳本另驗證回覆是否可解析為 JSON。Git 不支援 `GIT_CONFIG_COUNT` 時，派工摘要會改用檔案清單。
- `off` 會一併清除旗標與收據，並清理 `~/.claude/super-mode-logs/` 頂層符合指定檔名且滿 15 天的紀錄（GNU `find -mtime +14`）。可先用 `bash "$HOME/.claude/skills/超級模式/scripts/super-mode.sh" cleanup --dry-run` 預覽數量與大小，需保存的檔案請先備份。

原作者與第三方歸屬見 [LICENSE](../LICENSE)、[NOTICE](../NOTICE) 和 [第三方聲明](../THIRD_PARTY_NOTICES.md)。
