# Codex-for-CC — repo 指引（Claude Code 自動載入）

**如果使用者要求你安裝本 repo**（超級模式 skill／Codex 討論夥伴規則）：完整安裝流程的唯一真相是 [`docs/AI-INSTALL.md`](docs/AI-INSTALL.md)——請讀它並照做。硬性防護摘要：

- 修改使用者的 `~/.claude/CLAUDE.md`（全域行為設定）前，**必須**：徵得使用者同意＋展示將寫入的內容＋先備份＋冪等檢查（已有 `CODEX-DISCUSSION-PARTNER` marker 就不重複 append）。
- Codex CLI 不可用（`codex-check` 失敗）→ 跳過「討論夥伴」步驟並明講；skill 本體照常安裝（fail-open）。

**在本 repo 做一般開發/修改時**：先讀 [`AGENTS.md`](AGENTS.md)「個人工具模式」段（2026-10-19 起；LTS 已停止）。`windows/` 與 `macos/` 是同一個 skill 的兩平台版本，**行為等價、機制依平台翻譯**（PowerShell vs bash、BOM、stdin 佈線、BSD userland）。共用行為的變更要評估兩個平台，需要時同步；平台專屬的修正不強迫另一邊陪改。平台專屬的坑見 README「已知的坑」。

**`linux/` 已於 2026-10-14 凍結——不要修改 `linux/`**，也不要為了 parity 同步它；Linux 不構成阻擋 Windows／macOS 改動的理由。最終快照是 commit `80c60a8`（原本預計打的 tag `pre-lts` 沒有建立）。鏡像檔（各平台 `skills/超級模式/` 底下的 `lib/gate-registration.js`、`lib/consult-answer.js`、`tests/matcher-contract.test.js`，清單以 `tests/gate-registration.test.js` 的 `MIRRORED` 為準）的測試要求逐位元相同：`lib/consult-answer.js` 自 2026-10-31 起只比 Windows＋macOS，其餘兩個仍比三平台；真的要改其餘鏡像檔時，先用一小批變更把集合改成 Windows＋macOS（保留兩份之間的一致性檢查），不要為了過測試去改 `linux/`。

## 開發授權與停止條件

這是給 Claude 主線 session 的約定，被派工的 worker 不得引用。它不是強制閘門：`main` 沒有分支保護（2026-12-26 查證），違反時沒有機制會擋；Claude app 的 Auto-fix 是否照做也未驗證。

- **一次授權**：要求某一步，就包含走到那一步的必要前置步驟，不包含後續步驟；使用者指明停在哪一步，就停在那裡。「開 PR」含 commit 與推功能分支；「走完整流程」或「做到合併」含 commit、push、開 PR、等 CI 與合併，中途不逐步重問。授權只涵蓋當次任務的變更和它的 PR：commit 前核對納入的檔案，不連帶提交其他未提交的變更；要求推既有 commit，就只推那些 commit。超級模式的里程碑 commit 也要在授權內。
- **合併或直推前的測試**：跑這次變更的相關測試；動到 `macos/` 或共用行為時，要在 Mac 上跑（`macos.yml` 只驗 repo 層與 `/bin/bash` 3.2，而且開 PR 或推上 `main` 後才跑）。結果與沒跑的項目寫進 PR，直推則寫進回報。
- **不強制走 PR**：使用者說推 `main`，通過上一條的測試就直接推，推完看 CI 並回報；刻意先紅的 commit 不單獨推上 `main`。只說 push、沒指明目標時，推功能分支。
- **合併條件**：沒有衝突，而且 PR 最新 commit 由 `pull_request` 觸發的 Linux、Windows 與 macOS 檢查（三個 workflow 的全部 job）都已出現、跑完且成功。缺少、等待中、取消或結果不明都不算；推分支觸發的 Linux 檢查不能代替。用 `gh pr merge --merge --match-head-commit <已驗證的 SHA>` 合併，head 變了就重新核對。不開 auto-merge，不刪遠端分支。
- **SKIP**：沒跑不算通過。測試或 workflow 明訂的 SKIP 照實記錄，不另外問（例如 `windows.yml` 只准 `backup-settings` 的 `copy-phase-failure-rolls-back`）；其他 SKIP 先釐清，釐清前不合併、不直推。
- **停下來問一次**：commit 前相關測試修不好（刻意先紅的測試除外，訊息要標明）；要直推 `main`，但相關測試在本機跑不了；CI 失敗而不符合下面的 auto-fix；原因不明；要改任務範圍外的檔；要放寬斷言、刪測試或改小預期數字才會過；要動 `~/.claude`；要 force push。回報失敗項目、關鍵輸出與建議修法；使用者同意修法後，原授權繼續有效。不靠重跑 CI 換綠燈。合併或直推後 `main` 變紅只回報，不自行補推或 revert。
- **Linux**：`linux/` 照上面的凍結規則，不因測試失敗而提議修改。動到三平台鏡像檔時照上面的鏡像規則處理，把比對集合改成 Windows＋macOS 不算放寬斷言。
- **有限 auto-fix**：使用者要求開的 PR，若 CI 失敗由該 PR 引入、原因已確認、只需改該 PR 已改過的檔，而且只是錯字、註解、說明文字、失效連結或 BOM／CRLF 格式，可以不問就 commit 並推到該 PR 分支，每個 PR 累計最多 2 次。使用者要求開完 PR 就停或要自己審查時不適用。規則檔（`CLAUDE.md`、`AGENTS.md`、`CLAUDE-global-rule.md`、`SKILL.md` 與它的 `references/`）、程式邏輯、測試、hooks、`.github/`、settings snippet、鏡像檔、`docs/AI-INSTALL.md` 的指令區塊、合併衝突與 review 留言都不適用。auto-fix 不會增加合併授權；原本已授權做到合併的，重新符合合併條件後照常合併。
