#!/usr/bin/env node
/*
 * 超級模式 consult-gate (PreToolUse) v2
 *
 * ⚠ 定位：這是「諮詢紀律提醒」，不是安全邊界。fail-open、可被 agent 自己 -Off 關掉、
 *   不攔子程序副作用（test runner／某些 shell·MCP 寫法會通過）。用途是讓合作的 Claude
 *   動手前先諮詢、少漏流程；圍堵蓄意繞過或被挾持的 agent 要靠 OS sandbox + Claude permission。
 *   細節見 repo docs/super-mode-hardening-plan-2026-07.md「✅ 定案 姿態 A」。
 *
 * 超級模式啟用時 (~/.claude/.super-mode-active 存在) 攔截「會改變狀態」的工具呼叫：
 *   - Edit / Write / MultiEdit / NotebookEdit（scratchpad 與 ~/.claude 路徑豁免）
 *   - Bash / PowerShell：唯讀白名單自動放行；其餘一律需要 20 分鐘內的 Codex 諮詢
 *     憑證（default-deny，未知指令視同要憑證）
 *   - mcp__* 寫入/外發類工具（create/update/delete/submit/send/click/type/...）
 *
 * 憑證 = ~/.claude/.super-mode-consult-ok（codex-consult.ps1 成功時寫入）。
 * 收尾動作（git commit/push/merge、publish、deploy）放行後把憑證「降為只剩 3 分鐘」，
 * 讓同一條指令內的 commit+push 能走完，但下一個里程碑必須重新諮詢。
 *
 * 旗標第一行若是路徑（super-mode.ps1 -On -Scope <dir>）→ 只在該路徑底下強制；
 * 空內容 → 全域強制。旗標超過 8 小時視為上個 session 殘留 → 自動解除（自癒）。
 * scope 外的 session（cwd 與 CLAUDE_PROJECT_DIR 都在 scope 外、也都不在 ~/.claude 內）：
 *   shell／Monitor／外發內建工具／沒有 path policy 的 MCP 一律不管，免得一個專案開超級模式
 *   就卡住同機其他專案（GATE-SCOPE-CROSS-SESSION）。檔案工具仍看 file_path；shell 指令字面
 *   提到 scope 路徑或 gate 自己的狀態檔時不吃這個捷徑（啟發式防呆，不是邊界）。
 *
 * FAIL-OPEN：沒旗標、或任何錯誤 → 一律放行 (exit 0)，確保一般模式絕不被卡。
 * 被擋時 exit 2，stderr 訊息會回饋給 Claude。
 * testOpts.mcpPolicy/MCP_PATHLESS_ALLOW 一旦有內容即等於開放對應 MCP 放行；生產呼叫端只傳一個參數，勿讓任何 runtime/使用者輸入流入第二參數。
 */
const fs = require("fs");
const os = require("os");
const path = require("path");

const WINDOW_MS = 20 * 60 * 1000; // 諮詢憑證有效視窗
const GRACE_MS = 3 * 60 * 1000; // 收尾動作後保留的餘裕
const FLAG_STALE_MS = 8 * 60 * 60 * 1000; // 旗標殘留自動解除門檻
// 鑄證判準強制首行裁決；拒絕訊息不講的話，照訊息寫的簡報可能回 exit 43、整趟諮詢白跑。
const VERDICT_HINT = "簡報結尾要明確要求 Codex 最終回覆第一行必須是 ALLOW: <理由> 或 BLOCK: <理由>，否則 exit 43、不鑄造憑證。";

const MUTATING_FILE_TOOLS = ["Edit", "Write", "MultiEdit", "NotebookEdit"];
const SHELL_TOOLS = ["Bash", "PowerShell", "Monitor"]; // 有指令可判、憑證比 cwd 的工具
// 會外發/排程/觸發遠端/改工作區的內建工具（非 shell、非 MCP）→ 也要憑證。
// ⚠ 這份清單只有在 settings.json 的 PreToolUse matcher 也列到該工具名時才會生效
//   （matcher 不匹配 = hook 根本不會被叫起）→ 增修時必須同步 settings.snippet.json，
//   並靠 tests 的 matcher-contract 案例把兩邊釘在一起。
// Monitor 不放這裡：它可跑唯讀監看，無條件攔會把合法用途也擋死 → 見下方獨立分支。
const MUTATING_BUILTIN = [
  "RemoteTrigger",
  "PushNotification",
  "CronCreate",
  "CronDelete",
  "Artifact", // 發佈網頁（外發）
  "ScheduleWakeup", // 排程，與 Cron* 同類
  "EnterWorktree", // 建 git worktree（寫檔）
  "ExitWorktree", // 可移除 worktree（刪檔）
];
// 具「發佈/收尾」語義的 builtin：放行後**消耗憑證**（降到 3 分鐘），與 CONSUMING 的 shell 指令
// （git push / npm publish / deploy）等價 —— SKILL §3.5 對 publish 的承諾必須在這裡兌現。
// 排程（ScheduleWakeup ≈ Cron*）與 worktree 進出（≈ rm：破壞性但不是收尾）**不**消耗憑證。
const CONSUMING_BUILTIN = new Set(["Artifact"]);

// 只有唯讀的諮詢/查版/開關腳本可無條件放行（否則死鎖）。codex-exec 是 workspace-write
// 執行者，故意排除 → 派工也要先有憑證（落到 decide 的 default-deny）。
// 只認直接呼叫：開頭可選的 & 之後就是腳本路徑；路徑加了引號才可以含空白與括號，雙引號裡不得有 $( 或反引號。前面有別的
// 動詞（git commit … codex-check.ps1、rm … super-mode.ps1、codex-exec.ps1 的簡報檔名）照一般指令判（GATE-SAFE-PREFIX）。
// 引號裡也排除彎引號：PowerShell 把它們當成同一種引號，會提早收尾。= 不收：A=/x/codex-check.ps1 cmd 在 Bash 工具跑的是 cmd。
// pwsh -File 這類包裝不收：PowerShell 工具能直接呼叫；歷史指令裡這樣寫的都夾在多段指令裡，本來就要憑證。
const CODEX_CALL_RE = /^\s*(?:&\s*)?(?:"(?:[^"\u201c-\u201e`$\r\n]|\$(?!\())*|'[^'\u2018-\u201b\r\n]*|[^\s"'`;&|<>()=]*)(?:codex-(?:consult|check)|super-mode)\.ps1["']?(?=[\s;|]|$)/i;
// 直接呼叫後面可以接的收尾：把輸出整段收下再印，或印退出碼。封閉清單，不套唯讀白名單：
// `| Select-Object -First N` 會在鑄證前截斷腳本，`| ForEach-Object {…}` 能跑任意指令。
const CODEX_SAFE_TAIL_RE = /(?:\|\s*(?:Out-String(?:\s+-Width\s+\d+)?|Out-Host|(?:Select-Object|select)\s+-Last\s+\d+|tail\s+(?:-n\s*)?-?\d+)|[;\r\n]\s*(?:(?:echo|Write-Output|Write-Host)\s+)?(?:"[\w .:=-]*\$(?:LASTEXITCODE|\?)"|\$(?:LASTEXITCODE|\?)))\s*$/i;

// git 全域選項的值是一個完整的 shell 字，引號可以接在中間（-c user.name="A B"、-C x/"my repo"）。
// 含跳脫引號或彎引號的值（O\'Connor）照第一種切會斷錯，所以另用第二種：引號開頭的取到收尾引號，其他一路吃到空白。
// 第二種也要認得引號開頭的值，同一條指令混用兩種值時（-C "repo" -c user.name=O\'Connor）才接得下去。
// 兩種分開比，不能併進同一個群組：每個字元只有一種切法才不會指數回溯。只用來認收尾與破壞性動詞。
const GIT_VALUES = [String.raw`(?:"[^"]*"|'[^']*'|[^\s"'])+`, String.raw`(?:"[^"]*"|'[^']*'|[^\s"']\S*)`];
// 唯讀判定用嚴格版：引號裡有空白、反斜線接空白或引號、彎引號，都不算唯讀。各家 shell 的切法不同，切錯會把值裡的字當成
// 子指令：git -c user.name="Release Version Bot" push 會變成 git version。
const GIT_VALUE_STRICT = String.raw`(?:"(?:[^"\s\\]|\\(?!"))*"|'[^'\s]*'|[^\s"'\\\u2018-\u201f]|\\(?![\s"']))+`;

// git 動詞規則：git 與動詞之間可以夾全域選項（git -C dir push、git --no-pager commit）。帶 /i，-C 也涵蓋 -c。
// 次數上限讓一長串 -C git 不會變平方成本，超過上限只是少認一次收尾，仍然要憑證。notAfter＝動詞後面不得接的字。
function gitVerbRes(verbs, notAfter) {
  return GIT_VALUES.map((value) => {
    const opts = String.raw`(?:(?:(?:-C|--git-dir|--work-tree)(?:\s+|=)${value}|--no-pager)\s+){0,64}`;
    return new RegExp(String.raw`\bgit\s+${opts}(?:${verbs})\b(?!${notAfter})`, "i");
  });
}

// 破壞性/不可逆指令（兩種 shell 混列）。default-deny 才是主網；這份清單的用途是
// (1) 判斷「收尾動作」要不要消耗憑證 (2) 檢查 codex 腳本呼叫的參數尾巴沒夾帶壞事。
const DESTRUCTIVE = [
  ...gitVerbRes("commit|push|merge|rebase|reset|clean|restore|revert|cherry-pick|checkout|switch|rm|mv|am|apply|filter-branch|prune", "-base\\b"), // merge-file、checkout-index 也會改檔，只排除純查詢的 merge-base
  /(^|[;&|(]\s*)(rm|del|erase|rmdir|rd|mv|move|ren|rename|mklink)\b/i,
  /\b(Remove-Item|Move-Item|Rename-Item|Copy-Item|Set-Content|Add-Content|Clear-Content|Out-File|New-Item|Set-ItemProperty|New-ItemProperty|Remove-ItemProperty|Stop-Process|Stop-Service|Restart-Service|Set-Service|Set-ExecutionPolicy|Install-Module|Uninstall-Module|Start-Process)\b/i,
  /\bsed\s+(-\w+\s+)*(-i|--in-place)\b/i,
  /\btee\b/i,
  /\b(npm|pnpm|yarn)\s+(publish|unpublish|deprecate|add|remove|uninstall|update|upgrade|link|ci|install|i)\b/i,
  /\bpip3?\s+(install|uninstall)\b/i,
  /\bconda\s+(install|remove|update|create)\b/i,
  /\bcargo\s+(publish|install)\b/i,
  /\b(uv|poetry)\s+publish\b|\btwine\s+upload\b/i,
  /\bgo\s+install\b/i,
  /\bgh\s+(pr\s+(create|merge|close|edit)|issue\s+(create|edit|close)|release\s+(create|delete|edit|upload|delete-asset)|repo\s+(create|delete|edit))\b/i,
  /\bgh\s+api\b[^;|&]*(-X|--method)\s+(POST|PUT|PATCH|DELETE)/i,
  /(^|[;&|]\s*)(deploy|netlify|vercel|gh-pages)\b|\bfirebase\s+deploy\b/i,
  /\bterraform\s+(apply|destroy)\b/i,
  /\bkubectl\s+(apply|delete|scale|rollout|drain)\b/i,
  /\bdocker\s+(rm|rmi|push|prune|build|run|compose)\b/i,
  /\b(schtasks|bcdedit|diskpart|netsh)\b|\breg\s+(add|delete)\b/i,
  /\bwsl(\.exe)?\s+--(unregister|import|shutdown|terminate)\b/i,
];

// 收尾/發佈型動作：放行後把憑證降為只剩 GRACE_MS
const CONSUMING = [
  ...gitVerbRes("commit|merge|rebase|push", "-"), // commit-graph、merge-file 是別的子指令，不算收尾
  /\b(npm|pnpm|yarn|cargo|uv|poetry)\s+publish\b|\btwine\s+upload\b/i,
  /(^|[;&|]\s*)(deploy|netlify|vercel|gh-pages)\b|\bfirebase\s+deploy\b/i,
  /\bterraform\s+apply\b/i,
  /\bgh\s+(pr\s+(create|merge)|release\s+create)\b/i,
  /\bdocker\s+push\b/i,
];

// 唯讀白名單（逐管線段比對，錨定段首）。git 規則帶 /i，-C 也涵蓋 -c；兩個都列會指數回溯
const READONLY_SEG = [
  // reflog 只收查詢；會寫檔的 --output 由 gitWritesOutput 擋
  new RegExp(String.raw`^git\s+((-C\s+${GIT_VALUE_STRICT}|--no-pager|--git-dir=${GIT_VALUE_STRICT})\s+)*(status|log|diff|show|rev-parse|blame|shortlog|describe|grep|ls-files|ls-remote|ls-tree|cat-file|config\s+(--get|--list|-l)\b|stash\s+(list|show(?=\s|$))|merge-base(?=\s|$)|(--)?version(?=\s|$)|worktree\s+list|reflog(?!\s+(expire|delete|drop|write)(?=\s|$))|branch(\s+(-a|--all|-l|--list|-v|-vv|--show-current|-r))*\s*$|tag(\s+(-l|--list))?\s*$|remote(\s+(-v|--verbose))?\s*$)`, "i"),
  /^(ls|ll|dir|cat|type|head|tail|wc|sort|uniq|cut|tr|nl|stat|du|df|tree|pwd|cd|pushd|popd|echo|printf|date|whoami|hostname|uname|env|printenv|which|where(\.exe)?|findstr|grep|egrep|fgrep|rg|jq|diff|comm|file|less|more|sleep|true)\b/i,
  /^find\b(?!.*(-delete|-exec|-execdir|-ok|-okdir|-fprintf?|-fls|-fprint0))/i,
  /^(node|python3?|ruby|php|perl)\s+(-v|--version)\s*$/i,
  /^npm\s+(view|ls|list|outdated|config\s+get|-v|--version|ping|root|prefix)\b/i,
  /^(pip3?\s+(list|show|freeze)|conda\s+(list|info)|cargo\s+(check|clippy(?!.*\s--fix(?=[=\s]|$))|tree|metadata)|go\s+(vet|list|env(?!.*\s--?[wu](?=[=\s]|$))|version)|dotnet\s+--(info|version))\b/i,
  // script 名是 lint:fix、format-write 這類，或帶 --fix、-u（更新快照）時會改檔，不算唯讀
  /^(npm|pnpm|yarn)\s+(run\s+)?(test|lint|typecheck|check)\b(?!\S*[:-](fix|write|update)(?=[\s:]|$))(?!.*\s(--fix|--write|-u|--update|--updateSnapshot)(?=[=\s]|$))/i,
  /^(python3?\s+-m\s+)?pytest\b/i,
  /^cargo\s+test\b/i,
  /^go\s+test\b/i,
  /^dotnet\s+test\b/i,
  /^(npx\s+)?tsc\b.*--noEmit/i,
  /^eslint\b(?!.*--fix)/i,
  /^prettier\b.*--check/i,
  /^ruff\s+check\b(?!.*--fix)/i,
  /^gh\s+(search|status)\b/i,
  /^gh\s+(pr|issue|run|release|repo|workflow)\s+(list|view|status|diff|checks)\b/i,
  // gh api：帶欄位或 --input 時預設改送 POST，除非明寫 GET；graphql 一律 POST，只擋 mutation。
  /^gh\s+api\b(?!.*(?:-X|--method)[\s=]*["']?(?:POST|PUT|PATCH|DELETE))(?:\s+graphql\b(?!.*\bmutation\b)|(?=.*(?:-X|--method)[\s=]*["']?GET\b)|(?!.*\s(?:-f|--field|--raw-field|--input)))/i,
  /^sed\s+-n\b/i,
  /^\S*python3?(\.exe)?\s+-m\s+(pytest|unittest)\b/i,
  /^\S*pytest(\.exe)?\b/i,
  /^(select|sls|gc|gci|gcm|gm)\b/i,
  /^\$\w+\s*=\s*(Get-\w+|Select-\w+|Measure-Object|Test-Path|Test-Connection|Resolve-Path|Compare-Object|ConvertFrom-\w+|Import-Csv|Split-Path|Join-Path)\b/i,
  /^(Get-\w+|Select-Object|Select-String|Select-Xml|Measure-Object|Test-Path|Test-Connection|Resolve-Path|Compare-Object|Format-(?:Table|List|Wide|Custom|Hex)|Out-String|Out-Host|Write-Output|Write-Host|Write-Verbose|ForEach-Object|Where-Object|Sort-Object|Group-Object|ConvertFrom-\w+|ConvertTo-Json|Split-Path|Join-Path|Start-Sleep|Set-Location)\b/i,
];

// shell 賦值的值，下面兩條共用。跳脫字元要整組認，"a\"b"、it\'s 才不會在跳脫的引號處斷掉。四種選項開頭字元互斥，不會回溯爆量。
const SHELL_VALUE = String.raw`(?:"(?:[^"\\]|\\[^])*"|'[^']*'|\\[^]|[^\s"'\\])*`;
// 賦值前綴：NAME=value 後面還接指令時，真正跑的是後面那個指令。白名單不分大小寫又用 \b 收尾，變數名撞到白名單字
// （ENV、DIR、TYPE、FIND…）會整段誤放行，所以先排除；後面沒接指令的純賦值照舊。
// 陣列寫法 ENV[0]=1 的下標可以有空白與巢狀括號，不解析：字後面緊接 [ 就不算唯讀，沒有唯讀指令長這樣。
const ASSIGN_THEN_COMMAND_RE = new RegExp(String.raw`^\w+(?:\[|\+?=${SHELL_VALUE}\s+\S)`);
// env 前綴：同理，拿掉 env 與它的選項、賦值，改判後面的指令。-S、-C 這類不認得的選項留在原處，會落到 default-deny。
// 結尾的反斜線是續行：真正的指令在下一行，那一行會另外判定。
const ENV_PREFIX_RE = new RegExp(
  String.raw`^env(?:\.exe)?(?=\s|$)(?:\s+(?:-i|-0|-|--ignore-environment|--null|-u\s*\w+|--unset=\w+|--help|--version|\w+=${SHELL_VALUE})(?=\s|$))*\s*(?:\\$)?`,
  "i"
);
// 拒絕訊息回顯前要遮掉的字串：常見的金鑰前綴，或 16 字以上、字母數字混雜而且中間沒有分隔的字串
const SECRET_LIKE_RE = /\b(?:sk|pk|rk|gh[a-z]|github_pat|glpat|xox[a-z])[-_][\w-]{8,}|(?=[a-z]*\d)(?=\d*[a-z])[a-z\d]{16,}/gi;
// 拒絕訊息要多印一個子指令才看得懂的工具
const SUBCOMMAND_TOOL_RE = /^(?:git|gh|npm|npx|pnpm|yarn|cargo|go|dotnet|docker|kubectl|terraform|pip3?|conda|uv|make|brew)$/i;

// MCP 工具名關鍵字：寫入/外發 → gate；唯讀 → 放行（唯讀優先）
const MCP_READ_RE = /(read|get|list|search|fetch|query|download|view|describe|inspect|snapshot|screenshot|context|logs|console|network|find|cursor_position|resolve)/i;
const MCP_WRITE_RE = /(create|update|delete|remove|move|write|submit|publish|send|upload|archive|duplicate|add|insert|patch|post|execute|fill|click|type|press|key|drag|join|copy|trigger|run_now|scale|deploy)/i;
// 純標註/無副作用的 MCP 工具白名單（未知 MCP 一律 default-deny，這些例外放行）
const MCP_BENIGN_RE = /(mark_chapter|read_widget)/i;
// 桌面 app 的純 UI 工具：只更新任務清單／收尾框，按鈕要使用者自己點。名字含 update 會被
// MCP_WRITE_RE 判成寫入，所以用完整工具名精確比對、排在所有 MCP 分類之前，任何 scope 都放行。
const MCP_UI_EXACT = new Set(["mcp__ccd_turn__update_plan", "mcp__ccd_turn__wrap_up"]);
// N5：名字含 read-y 字（get/read/resolve/view…）、實際有外發副作用的已知工具 → 精確封鎖(比對 action 尾段、
// 不看 server 名，避免 server 名含 read/get/context 污染)。這是「已證實清單」而非「封住整類」：姿態 A 下用最小改動
// 關掉誤放行(set_budget/resolve_comment/mark_as_read/reply_to_thread/request_copilot_review …)，未列舉的新
// 變體仍可能漏放行(gate 非邊界=已接受殘餘)。完整解法(action 分詞+寫入優先+exact 例外表+MCP 三態授權)見
// docs/super-mode-hardening-plan-2026-07.md 的 Z 案(backlog)。注意：被此表封鎖者走既有 MCP 寫入路徑=harddeny
// (無 repo path 綁定，即使有憑證仍拒)，要放行請加進 MCP_PATHLESS_ALLOW/policy。
const MCP_FORCE_GATE_ACTION = new Set([
  "set_budget",
  "resolve_comment",
  "mark_as_read",
  "mark_as_unread",
  "mark_all_as_read",
  "reply_to_thread",
  "slack_reply_to_thread",
  "request_copilot_review",
]);
const MCP_PATHLESS_ALLOW = [
  "mcp__sportspredict__join_lobby",
  "mcp__sportspredict__submit_prediction",
  "mcp__sportspredict__submit_predictions_batch",
  "mcp__sportspredict__update_prediction",
  /^mcp__[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}__notion-(create-pages|update-page|create-comment)$/,
];

if (require.main === module) {
  let raw = "";
  process.stdin.on("data", (c) => (raw += c));
  process.stdin.on("end", () => {
    let verdict;
    try {
      verdict = decide(JSON.parse(raw.replace(/^﻿/, "") || "{}"));
    } catch (e) {
      verdict = { allow: true }; // FAIL-OPEN：任何錯誤都放行
    }
    if (verdict.allow) process.exit(0);
    process.stderr.write(verdict.reason);
    process.exit(2);
  });
}

function decide(input, testOpts) {
  try {
  testOpts = testOpts || {};
  input = input || {};
  const baseDir = typeof testOpts === "string"
    ? testOpts
    : (typeof testOpts.baseDir === "string" ? testOpts.baseDir : path.join(os.homedir(), ".claude"));
  const mcpPolicy = Array.isArray(testOpts.mcpPolicy) ? testOpts.mcpPolicy : [];
  const claude = baseDir;
  const flag = path.join(claude, ".super-mode-active");
  const token = path.join(claude, ".super-mode-consult-ok");

  if (!fs.existsSync(flag)) return { allow: true }; // 非超級模式

  // 殘留自癒：旗標太舊 → 上個 session 忘了跑 -Off，自動解除
  if (Date.now() - fs.statSync(flag).mtimeMs > FLAG_STALE_MS) {
    tryUnlink(flag);
    tryUnlink(token);
    return { allow: true };
  }

  // Scope：旗標第一行是路徑 → 只在該專案底下強制
  const scope = readScope(flag);
  const tool = String(input.tool_name || "");
  const ti = input.tool_input || {};
  // 啟動專案根：測試臺一律經 testOpts 傳(避免繼承跑測試那個 session 的環境變數)；生產讀環境變數。
  const projectDir = typeof testOpts.projectDir === "string"
    ? testOpts.projectDir
    : String(process.env.CLAUDE_PROJECT_DIR || "");
  const sessionOutside = scope ? isSessionOutsideScope(input.cwd, projectDir, scope, claude) : false;

  let gated = false;
  let consuming = false;
  let category = "";
  let mcpAuth = null;
  let actionPath = ""; // 本動作綁定的路徑(檔案 file_path / shell cwd)，供憑證範圍比對
  let scriptTailBlocked = false; // 諮詢/查版/開關腳本本身可放行，被擋的是後面接的東西：拒絕訊息不能再叫人去諮詢
  let altActionPath = ""; // scope 外 session 的指令提到 scope 路徑時：scope 的憑證也算數(免得為 cwd 另鑄憑證、覆寫 scope 的)

  if (MUTATING_FILE_TOOLS.includes(tool)) {
    const fp = String(ti.file_path || ti.notebook_path || "");
    // v2 決策順序(全部以 canonical 路徑判定；安全關鍵檔保護必須 BEAT scope 捷徑)：
    //   canonicalize 先做(詞法擋 `..`/裝置/ADS/段尾點空白 → 摺 `.`/重複分隔 → 對最近存在祖先
    //   realpathSync.native 解 NTFS 8.3 短名/大小寫/symlink → 殘留 8.3 樣式仍視為可疑)。
    //   (i) canonical 可疑 → gated，跳過所有捷徑。
    //   (ii) 安全關鍵檔 → 永遠 gated(在 scope 之前) → 殺 CLASS A(scope 捷徑蓋黑名單)/B(8.3)/C(`/.`)。
    //   (iii) 豁免(scratchpad 或 ~/.claude 下非安全非自動執行檔) → 放行。
    //   (iv) 有 scope 且 canonical 不在 scope 下、且不在 ~/.claude 內 → 放行(gate 自己的地盤絕不因 scope 外快放行；只剩非關鍵、非 ~/.claude 檔會到這)。
    //   (v) 其餘 → gated。
    const canonRes = canonicalize(fp);
    const canon = canonRes.path;
    const claudeRes = canonicalize(claude);
    const claudeCanon = claudeRes.path || claude;
    actionPath = fp; // 憑證範圍比對維持用原始 fp(不動 credential 決策路徑，避免非對稱誤判)
    if (canonRes.dangerous || claudeRes.dangerous) {
      // fp 可疑，或連 ~/.claude base 都無法可靠正規化 → gated，不放行任何豁免/scope 捷徑(fail-closed)。
      gated = true;
      category = "檔案寫入(可疑路徑)";
    } else if (isSecurityCriticalPath(canon, claudeCanon)) {
      gated = true;
      category = "檔案寫入(安全關鍵檔)";
    } else if (isAmbiguousShortNameUnderClaude(canon, claudeCanon)) {
      gated = true; // 疑似 8.3 合成短名(直屬 ~/.claude 根)
      category = "檔案寫入(疑似 8.3 短名)";
    } else if (isExemptPath(canon, claudeCanon)) {
      return { allow: true };
    } else if (scope && canon && isScopeOutside(canon, scope) && !isUnderClaudeRoot(canon, claudeCanon)) {
      return { allow: true }; // scope 外(非關鍵檔、且不在 ~/.claude 內)不管
    } else {
      gated = true;
      category = "檔案寫入";
    }
  } else if (tool === "Monitor") {
    // Monitor 可跑任意 shell 命令(command)或開 WebSocket(ws)，完全不經 Bash 那條路。
    //  - 有 command → 沿用與 Bash 相同的分類器(同一份判準，避免兩套規則漂移)。
    //  - 無 command(ws 監看) → 對外連線、且沒有指令可分類 → 直接要憑證。
    //    這一條不能省：isReadOnlyCommand("") 回 true，讓空字串走分類器等於 fail-open。
    const cmd = String(ti.command || "");
    actionPath = String(input.cwd || "");
    if (sessionOutside) {
      const guard = mentionsGuardedPath(cmd, scope, claude);
      if (!guard.scope && !guard.gateState) return { allow: true }; // scope 外 session(含 ws 監看)不管
      if (guard.scope && !guard.gateBeyondExec) altActionPath = scope;
    }
    if (!cmd) {
      gated = true;
      category = ti && ti.ws ? "Monitor(WebSocket 外發)" : "Monitor(無 command 可分類)";
    } else if (DESTRUCTIVE.some((re) => re.test(cmd))) {
      gated = true;
      consuming = CONSUMING.some((re) => re.test(cmd));
      category = consuming ? "Monitor(收尾動作，會消耗憑證)" : "Monitor(破壞性指令)";
    } else if (!isReadOnlyCommand(cmd, tool)) {
      gated = true; // default-deny，與 Bash 分支同一條線
      category = "Monitor(非唯讀指令)";
    } else if (isRunnerTouchingSensitive(cmd, claude, tool)) {
      gated = true;
      category = "Monitor(runner 涉及暫存/設定路徑)";
    } else {
      return { allow: true }; // 純唯讀監看(tail -f log、poll 狀態)不該被擋
    }
  } else if (tool === "Bash" || tool === "PowerShell") {
    const cwd = String(input.cwd || "");
    const cmd = String(ti.command || "");
    // scope 外 session：不論唯讀與否都不管；但指令字面提到 scope 路徑或 gate 狀態檔 → 照下方原規則判。
    // 提到 scope 時 scope 的憑證也算數(altActionPath)，避免叫人為 cwd 另鑄憑證、覆寫 scope 那張。
    // 同時提到 gate 狀態檔就不算：否則順手寫出 scope 字樣，scope 憑證就能改 gate 自己的檔。
    if (sessionOutside) {
      const guard = mentionsGuardedPath(cmd, scope, claude);
      if (!guard.scope && !guard.gateState) return { allow: true };
      if (guard.scope && !guard.gateBeyondExec) altActionPath = scope;
    }
    // CLASS A shell facet 修補：cwd 在 scope 外的捷徑放行「僅限唯讀指令」；會改狀態的指令一律
    // 落回下方 default-deny/破壞性判定(需憑證)。可疑 cwd(含 ..)不吃此捷徑。
    // 唯讀 runner 碰到暫存/~/.claude 路徑也不吃：落回下方 runner 檢查，與 Monitor 同一判準。
    // (operand/git -C 綁定屬 P0.4，此處不解析 operand。)
    if (!isDangerousPath(cwd) && scope && !isUnder(cwd, scope) && isReadOnlyCommand(cmd, tool) && !isRunnerTouchingSensitive(cmd, claude, tool)) return { allow: true };
    actionPath = cwd;

    // 唯讀諮詢/查版/開關腳本：錨定開頭 + 參數尾巴無串接/替換/破壞性字樣才放行
    const call = cmd.match(CODEX_CALL_RE);
    if (call) {
      // 從比對結尾切：它吃掉腳本路徑自己的結尾引號，後面的引號才配得成對
      const rest = foldLineContinuations(cmd.slice(call[0].length), tool);
      if (isPlainArgs(stripSafeTail(rest, tool)) && !DESTRUCTIVE.some((re) => re.test(rest))) {
        return { allow: true };
      }
      scriptTailBlocked = true;
    }

    if (DESTRUCTIVE.some((re) => re.test(cmd))) {
      gated = true;
      consuming = CONSUMING.some((re) => re.test(cmd));
      category = consuming ? "收尾動作(會消耗憑證)" : "破壞性指令";
    } else if (isReadOnlyCommand(cmd, tool)) {
      if (isRunnerTouchingSensitive(cmd, claude, tool)) {
        gated = true; category = "runner 涉及暫存/設定路徑";
      } else {
        return { allow: true };
      }
    } else {
      gated = true; // default-deny：不在唯讀白名單的未知指令一律要憑證
      category = "非唯讀指令";
    }
  } else if (MUTATING_BUILTIN.includes(tool)) {
    // **pathless（刻意）**：這些工具沒有可靠的路徑可綁 repo —— Artifact 的 file_path 常在 scratchpad、
    // ScheduleWakeup 根本沒有路徑。故 actionPath 留空 = 憑證只做**時間綁定、不做 repo 綁定**，
    // 與 MCP 的 pathless-allow 同一套語義。別誤以為 repo A 的憑證擋得住 repo B 的 Artifact——擋不住，
    // 這是取捨不是漏洞；要 repo 綁定得先有可信路徑欄位。
    if (sessionOutside) return { allow: true }; // scope 外 session 不管
    gated = true;
    consuming = CONSUMING_BUILTIN.has(tool);
    category = consuming ? "外發內建工具(發佈，會消耗憑證)" : "外發/排程內建工具";
  } else if (tool.startsWith("mcp__")) {
    if (MCP_UI_EXACT.has(tool)) return { allow: true }; // 桌面 app 純 UI 工具
    // 唯讀/良性 MCP 維持放行；寫入、已知副作用(N5)、未知工具必須走 repo-bound policy。
    const mcpIsWrite = MCP_WRITE_RE.test(tool);
    const mcpForceGate = MCP_FORCE_GATE_ACTION.has(mcpAction(tool)); // N5：讀名誤導的已知副作用工具
    // 寫入/已知副作用一律優先於良性白名單：mark_chapter_delete/read_widget_update 這種「良性名 +
    // 寫入動作」不得因命中 MCP_BENIGN_RE 而繞過 write 檢查(N5 regression 修補，恢復 main 的 write 優先)。
    const mcpIsReadOnly = !mcpIsWrite && !mcpForceGate && (MCP_BENIGN_RE.test(tool) || MCP_READ_RE.test(tool));
    if (mcpIsReadOnly) {
      return { allow: true };
    }

    let mcpPolicyEntry = null;
    try {
      mcpPolicyEntry =
        mcpPolicy.find(
          (entry) =>
            entry &&
            entry.tool === tool &&
            Array.isArray(entry.pathFields) &&
            entry.pathFields.length > 0 &&
            entry.pathFields.every((field) => typeof field === "string" && field)
        ) || null;
    } catch (e) {
      mcpPolicyEntry = null;
    }
    if (mcpPolicyEntry) {
      const values = {};
      try {
        for (const field of mcpPolicyEntry.pathFields) values[field] = ti[field];
      } catch (e) {}
      mcpAuth = { kind: "pathbound", entry: mcpPolicyEntry, values };
    } else if (sessionOutside) {
      return { allow: true }; // 沒有 path policy 可判目標 → 依 session 所在專案；scope 外不管(有 policy 的照 policy)
    } else if (isMcpPathlessAllowed(tool)) {
      mcpAuth = { kind: "pathless-allow" };
    } else {
      mcpAuth = { kind: "harddeny" };
    }
    gated = true;
    category = mcpIsWrite ? "MCP 寫入/外發" : (mcpForceGate ? "MCP 已知副作用(讀名誤導)" : "MCP 未知工具(default-deny)");
  }

  if (!gated) return { allow: true };

  // 有憑證也拒的 MCP 排在憑證檢查之前：無憑證時才不會先叫人諮詢，諮詢完又被拒
  if (mcpAuth && mcpAuth.kind === "harddeny") {
    // 被擋 tool 名來自不可信 input：移除非可列印 ASCII(含控制/零寬/雙向字元)、壓縮空白、截斷 160，再回饋。
    const safeTool = String(tool).replace(/[^ -~]/g, "").replace(/\s+/g, " ").slice(0, 160);
    return {
      allow: false,
      reason:
        "[超級模式] MCP 寫入/未知工具無 repo path 綁定，超級模式下不放行：有憑證也一樣，不必為此諮詢。" +
        "停止重試並向使用者回報；要不要關閉超級模式，或把此工具加入 hook 的 MCP_PATHLESS_ALLOW/policy 白名單，由使用者決定。" +
        " 被擋工具: " + safeTool +
        "。白名單真值在 Codex-for-CC repo 的 windows／macos hooks/super-mode-consult-gate.js(改完須重裝同步 ~/.claude/hooks/)。",
    };
  }

  const scriptTailDenial = scriptTailBlocked && {
    allow: false,
    reason:
      "[超級模式] 此動作(" + category + ": " + tool + ")被擋的是腳本後面接的東西，不是諮詢／查版／開關腳本本身——不必為此先諮詢。" +
      "把這支腳本單獨成一條指令重跑：前後都不要接別的指令，也不要帶 ; & | < >、反引號或括號。" +
      "工具本來就會回報退出碼與 stderr；可以接 2>&1、| Out-String、| Select-Object -Last N、; \"EXIT=$LASTEXITCODE\"。" +
      "簡報一律寫進檔案用 -PromptFile 傳，不要用 -Prompt；參數或檔名含 git push、tee、Remove-Item 這類指令字樣也會被擋，換個檔名即可。" +
      "若是 -Dir／-PromptFile 的路徑本身含這些字元，做法見 orchestration.md §3.5 的復原表。" +
      VERDICT_HINT +
      "若你是子代理(subagent / Workflow agent)：禁止自行諮詢或派工，回報 orchestrator 後停手。",
  };

  if (fs.existsSync(token) && Date.now() - fs.statSync(token).mtimeMs < WINDOW_MS) {
    // 憑證決策範圍：諮詢時綁定的 repo。舊格式(純時間戳)→ credRepo 空 → 只驗時間(相容)。
    // 拿不到動作路徑(MCP/外發工具)→ 無從綁定 → 只驗時間。
    const credRepo = readCredRepo(token);
    if (mcpAuth) {
      const mcpDenyBase =
        "[超級模式] MCP 寫入/未知工具無 repo path 綁定，超級模式下不放行(即使有憑證)。" +
        "請關閉超級模式、或把此工具加入 hook 的 MCP_PATHLESS_ALLOW/policy 白名單後重試。";
      if (mcpAuth.kind === "pathbound") {
        const mcpRepo = credRepo;
        const fields = mcpAuth.entry && Array.isArray(mcpAuth.entry.pathFields) ? mcpAuth.entry.pathFields : [];
        if (!mcpRepo || !fields.length) {
          return { allow: false, reason: mcpDenyBase + " 憑證缺少 repo 綁定或 pathFields 不可信，請重新諮詢產生綁 repo 的新憑證。" };
        }
        for (const field of fields) {
          const value = mcpAuth.values ? mcpAuth.values[field] : undefined;
          if (!isTrustedRepoPath(value, mcpRepo)) {
            return {
              allow: false,
              reason: mcpDenyBase + " 欄位 " + field + " 不在憑證 repo 內: " + String(value || "(空)"),
            };
          }
        }
      }
    }
    if (credRepo && actionPath && !isUnder(actionPath, credRepo) && !(altActionPath && isUnder(altActionPath, credRepo))) {
      if (scriptTailDenial) return scriptTailDenial;
      return {
        allow: false,
        reason:
          "[超級模式] 現有諮詢憑證的範圍是另一個專案(" + credRepo + ")，本動作在 " +
          (actionPath || "(未知路徑)") + "。" + (altActionPath
            ? "這條指令涉及超級模式專案(" + altActionPath + ")：請用該專案的憑證(codex-consult.ps1 -Dir " +
              altActionPath + " -PromptFile <brief>)，不要為目前目錄另鑄憑證。" + VERDICT_HINT
            : cdBackHint(tool, projectDir, credRepo) + "請針對本專案重新諮詢：codex-consult.ps1 -Dir <本專案根> -PromptFile <brief>。" + VERDICT_HINT) +
          triggerHint(ti.command, tool),
      };
    }
    if (consuming) demoteToken(token); // 收尾動作 → 憑證只剩 3 分鐘餘裕
    return { allow: true };
  }

  if (scriptTailDenial) return scriptTailDenial;

  return {
    allow: false,
    reason:
      "[超級模式] 此動作(" + category + ": " + tool + ")需要 20 分鐘內的 Codex 諮詢憑證。" +
      triggerHint(ti.command, tool) +
      (altActionPath ? "這條指令提到超級模式專案(" + altActionPath + ")，-Dir 請用該專案根。" : "") +
      "若你是子代理(subagent / Workflow agent)：禁止自行諮詢或派工——把被擋的動作與本理由回報 orchestrator(主 Claude)後就停手，由主線統一處理。" +
      "主線 Claude 的步驟：" +
      "①用 Write 工具把諮詢簡報寫進 scratchpad(豁免路徑，別用 shell 寫)。" + VERDICT_HINT +
      "一次問多個動作時，要求逐項標 ALLOW／BLOCK 與解除條件。 " +
      "②用 PowerShell 工具(非 Bash 包 powershell -Command)跑 " +
      "~/.claude/skills/超級模式/scripts/codex-consult.ps1 -Dir <repo> -PromptFile <brief>(一律 -PromptFile) " +
      // 不能只寫「成功後重試」：BLOCK 也是合格回覆、也會鑄證（憑證是諮詢收據，hook 不讀裁決）。
      "③先讀諮詢回覆的逐項裁決：明確 ALLOW 的動作才重試，沒被回答的不算 ALLOW。" +
      "有 BLOCK 就先向使用者回報，被否決的動作與依賴它的後續動作都不要原樣重試(BLOCK 也會鑄造憑證——憑證是諮詢收據，不是動作授權)。" +
      "裁決已明列可自行核實的解除條件時，完成並記錄驗證後可繼續；其餘只針對修正後的爭議動作重問一次，仍有爭議就交由使用者裁決。" +
      // 不直接叫人跑 -Off：旗標與憑證是全機單一檔，沒開超級模式的 session 照舊訊息關過別人的（backlog GATE-SCOPE-SHARED-STATE）。
      "若你認為超級模式不該擋這個 session：先用 PowerShell 工具跑不帶參數的 scripts/super-mode.ps1 查狀態與 scope。" +
      "只有這個 session 自己開的超級模式已經收尾，才跑 scripts/super-mode.ps1 -Off；" +
      "不是這個 session 開的(scope 是別的專案，或你沒跑過 -On)就不要關——-Off 會清掉全機共用的旗標與憑證、中斷別的 session——改為向使用者回報。" +
      "（連續諮詢失敗 ≥2 次、或看到 CONSULT_UNAVAILABLE_QUOTA，請直接向使用者回報，勿再重試。）",
  };
  } catch (e) {
    return { allow: true };
  }
}

function readScope(flag) {
  try {
    const raw = fs
      .readFileSync(flag, "utf8")
      .replace(/^﻿/, "")
      .split(/\r?\n/)[0];
    const first = raw.trim();
    // 前後有空白 → trim 後可能變成別的目錄(GATE-SCOPE-TRIM)，scope 自己的 session 會被誤判成 scope 外 → 當全域
    if (first && raw !== first) return "";
    if (/^([a-z]:[\\/]|\\\\)/i.test(first) && !isDangerousPath(first)) return first; // 可疑 scope → 視為無 scope(全域強制,較嚴格)
  } catch (e) {}
  return ""; // 空 / 舊格式(時間戳) → 全域強制
}

// 讀憑證綁定的 repo。JSON {repo,ts} → 回 repo；純時間戳(舊格式)或任何錯誤 → ""(只驗時間)
function readCredRepo(token) {
  try {
    const c = fs.readFileSync(token, "utf8").replace(/^﻿/, "").trim();
    if (c[0] !== "{") return "";
    const o = JSON.parse(c);
    return typeof o.repo === "string" ? o.repo : "";
  } catch (e) {
    return "";
  }
}

function norm(p) {
  let s = String(p).replace(/\//g, "\\");
  const unc = s.startsWith("\\\\");
  s = s.replace(/\\+/g, "\\"); // 摺疊重複反斜線(防過度跳脫的輸入)
  if (unc) s = "\\" + s;
  return s.replace(/\\+$/, "").toLowerCase();
}

// 詞法可疑路徑偵測(在任何路徑比對前呼叫)：Claude Code 傳絕對 file_path，合法情況不含 `..`，
// 故「拒絕」而非「解析」即零誤判且確定性關閉提權。windows 另擋裝置路徑(\\?\ \\.\)、NTFS ADS
// (磁碟機冒號以外的多餘 `:`)、段尾空白或點(Windows 會靜默去除 → 可繞過精確比對黑名單)。
function isDangerousPath(p) {
  try {
    const s = String(p == null ? "" : p);
    if (!s) return false;
    const w = s.replace(/\//g, "\\"); // 統一分隔符再逐段分析
    if (w.split(/\\+/).includes("..")) return true; // .. 段
    if (/^\\\\[?.]\\/.test(w)) return true; // 裝置路徑 \\?\ \\.\
    if (w.replace(/^[a-z]:/i, "").includes(":")) return true; // ADS：磁碟機冒號外的 :
    for (const seg of w.split(/\\+/)) if (seg && /[ .]$/.test(seg)) return true; // 段尾空白/點
    return false;
  } catch (e) {
    return true; // 解析失敗 → 保守視為可疑
  }
}

// 路徑必須是「完全限定的絕對路徑」：磁碟機+分隔(C:\) 或 UNC(\\ // )。拒絕相對(foo\a)、磁碟機相對
// (C:foo)、根相對(\foo) —— 這些無法可靠判定 containment，會被當作 scope 外而繞過(Codex 反例)。
function isAbsoluteEnough(p) {
  return /^[a-zA-Z]:[\\/]/.test(p) || /^[\\/]{2}/.test(p);
}

// v2 正規化：詞法擋 → 摺 `.`/重複分隔 → 要求絕對路徑 → 對「最近的存在祖先」realpathSync.native(解 NTFS
// 8.3 短名、Windows 大小寫、symlink/junction、SUBST/mapped drive) → 接回不存在的尾段。回 { path,
// dangerous }。任何非預期錯誤/dangling link/權限 → fail-closed(dangerous)。realpath 是唯一能打 8.3
// 別名/SUBST/symlink 的手段，詞法辦不到。realpath 僅在本 hook 的目標平台(win32)上執行；跨平台測試臺
// (Windows 上跑本 hook 亦即目標平台) 照跑，POSIX hook 在 Windows 上則停用 realpath(避免磁碟根偽造)。
const PP = path.win32; // 詞法路徑運算固定用 win32 語義(不隨宿主 OS 變)
const CAN_REALPATH = process.platform === "win32"; // 僅目標平台做真實 realpath
function canonicalize(fp) {
  try {
    const raw = String(fp == null ? "" : fp);
    if (!raw) return { path: "", dangerous: false };
    if (isDangerousPath(raw)) return { path: raw, dangerous: true }; // (a) 詞法 reject(含 `..`/裝置/ADS/段尾點空白)
    let n = PP.normalize(raw); // (b) 摺 `.` 與重複分隔；已在 `..` reject 之後，normalize 不會解出上層
    if (isDangerousPath(n)) return { path: n, dangerous: true };
    if (!isAbsoluteEnough(n)) return { path: n, dangerous: true }; // (a') 非絕對路徑 → 可疑(無法判 containment)
    if (!CAN_REALPATH) return { path: n, dangerous: false }; // 非目標平台(測試臺跑 POSIX hook)：只做詞法正規化
    // (c) 逐層上溯找「存在的」祖先(用 lstat：dangling symlink 本體也算存在，交給 realpath fail-closed) → realpath → 接回尾段
    let cur = n;
    const tail = [];
    let guard = 0;
    while (guard++ < 8192) {
      let present = true;
      try { fs.lstatSync(cur); }
      catch (e) {
        if (e && e.code === "ENOENT") present = false; // 此層真的不存在 → 往上找
        else return { path: n, dangerous: true }; // (d) EACCES/ELOOP/其他 → fail-closed
      }
      if (present) {
        let real;
        try { real = fs.realpathSync.native(cur); } // 解 8.3/大小寫/symlink/SUBST；dangling link 會 throw → fail-closed
        catch (e) { return { path: n, dangerous: true }; } // (d)
        const joined = tail.length ? real + PP.sep + tail.slice().reverse().join(PP.sep) : real;
        return { path: joined, dangerous: false };
      }
      const parent = PP.dirname(cur);
      if (parent === cur) return { path: n, dangerous: true }; // 連根都 ENOENT(不應發生) → fail-closed
      tail.push(PP.basename(cur));
      cur = parent;
    }
    return { path: n, dangerous: true }; // guard 觸頂 → fail-closed
  } catch (e) {
    return { path: String(fp == null ? "" : fp), dangerous: true }; // (d)
  }
}

// scope 外判定：scope 也走 canonicalize(兩邊一致)；scope 無法正規化 → 回 false(視為全域強制，不放行捷徑)。
function isScopeOutside(canon, scope) {
  const s = canonicalize(scope);
  if (s.dangerous) return false;
  return !isUnder(canon, s.path || scope);
}

// session 是否明確在 scope 外：cwd 必須有，CLAUDE_PROJECT_DIR 有就一起看(session 中途 cd 出去，
// 啟動專案仍在 scope 內就照管)。每個都與 scope、~/.claude 走同一套 canonicalize(解 8.3/大小寫/junction)；
// 在 scope 內、是 scope 的上層目錄、或在 ~/.claude 內都不算在外。任何一項缺失/可疑/正規化失敗 → false
// (不吃捷徑、照原規則判，不是直接拒絕)。
function isSessionOutsideScope(cwd, projectDir, scope, claude) {
  try {
    if (typeof cwd !== "string" || !cwd) return false;
    const s = canonicalize(scope);
    const c = canonicalize(claude);
    if (s.dangerous || !s.path || c.dangerous || !c.path) return false;
    const dirs = projectDir ? [cwd, projectDir] : [cwd];
    for (const d of dirs) {
      const r = canonicalize(d);
      if (r.dangerous || !r.path) return false;
      if (isUnder(r.path, s.path) || isUnder(s.path, r.path) || isUnderClaudeRoot(r.path, c.path)) return false;
    }
    return true;
  } catch (e) {
    return false;
  }
}

// scope 外 session 的 shell/Monitor 字面防呆(啟發式，不是邊界；變數、相對路徑、Git Bash 的 /c/... 形式、路徑中段的大括號都會漏)：
//  scope：指令提到 scope 路徑(原樣或 canonical，家目錄底下另比連續字面的 ~\... 拼法，裸 ~、引號拼接、
//  HOME 的別名都比不到；斜線不拘、不分大小寫，兩側要接路徑邊界，A-other 不算；路徑帶 * ? [ 時比對
//  展開後會不會命中 scope)。
//  gateState：提到 gate 自己的狀態檔(.super-mode-*、.codex-check-*)，或「家目錄的」.claude 本身、
//  其 hooks、settings*、超級模式 skill。家目錄要寫成 ~、$HOME、$env:USERPROFILE、%USERPROFILE% 或絕對路徑；
//  相對的 .claude\...(專案自己的 settings.json、hooks)不算，免得又卡住無關專案。
function mentionsGuardedPath(cmd, scope, claude) {
  const res = { scope: false, gateState: false, gateBeyondExec: false };
  try {
    const low = String(cmd || "").replace(/\//g, "\\").replace(/\\+/g, "\\").toLowerCase();
    if (!low) return res;
    // 指令已把連續反斜線摺成一個(UNC 的 \\ 也是)，目標也照摺，兩邊才比得到
    const collapse = (p) => p.replace(/\\+/g, "\\");
    const sc = canonicalize(scope);
    const targets = [scope].concat(!sc.dangerous && sc.path ? [sc.path] : []).flatMap(pathSpellings);
    res.scope = targets.some((t) => t && (containsBoundedPath(low, collapse(t)) || containsGlobPath(low, collapse(t))));
    // .claude 之後：hooks／settings*／超級模式 skill，或目錄本身(可帶結尾分隔符，後接邊界或萬用字元)
    const sub = "(\\\\(hooks\\b|settings|skills\\\\超級模式)|\\\\?(?=$|[\\s\"'`*;|&)<>,}]))";
    const homeWords = "(~|\\$home|\\$\\{home\\}|\\$userprofile|\\$\\{userprofile\\}|\\$env:userprofile|\\$\\{env:userprofile\\}|\\$env:home|\\$\\{env:home\\}|%userprofile%)[\"']?\\\\\\.claude";
    const absolutes = [claude, canonicalize(claude).path].filter(Boolean)
      .map((c) => collapse(norm(c)).replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
    // `:` 是 --output:$HOME\...、/LOG:$env:USERPROFILE\...；scp host:~/.claude/settings.json、PATH 列因此也算(已知誤擋)
    const homes = ["(^|[\\s\"'`=(;|&,<>{:])(-[a-z]+:?)?" + homeWords].concat(absolutes);
    // 狀態檔名要出現在路徑裡(前面接分隔符)才算；commit 訊息或 sed 樣式裡提到檔名不算
    const mentionsGate = (t) => /\\\.(super-mode-|codex-check-)/.test(t) ||
      homes.some((h) => new RegExp("(" + h + ")" + sub).test(t));
    res.gateState = mentionsGate(low);
    // 開頭呼叫 codex-exec 只是派工：去掉這段後還提到 gate 的檔，scope 憑證才不算數
    const execCall = new RegExp("^\\s*(&\\s*)?[\"']?(" + [homeWords].concat(absolutes).join("|") +
      ")\\\\skills\\\\超級模式\\\\scripts\\\\codex-exec\\.ps1(?=[\\s\"'`;|&)<>]|$)");
    res.gateBeyondExec = mentionsGate(low.replace(execCall, " "));
  } catch (e) {
    res.scope = true; // 判不了 → 保守視為有提到(照原規則判)
    res.gateBeyondExec = res.gateState;
  }
  return res;
}

// scope 在家目錄底下時也比 ~ 拼法：PowerShell 的路徑 cmdlet 與 Git Bash 都會展開 ~。
function pathSpellings(p) {
  const n = norm(p);
  const home = norm(os.homedir());
  return isUnder(n, home) ? [n, "~" + n.slice(home.length)] : [n];
}

// 路徑的左邊界：開頭或分隔字元，中間可隔黏著的短旗標(-CC:\path)或 PowerShell 的 -Path:C:\path。
// 用列舉不用「非路徑名字元」：多認的多半是文字樣式或訊息，誤判會要憑證，commit 還會消耗共用的 scope 憑證。
// `{` 是 {<scope>,C:\x}。xc:\scopeA 這類前面還黏著字的不算。
const PATH_LEFT_SEPARATOR = /[\s"'`=(;|&,<>{]/;

// 單獨的 `:` 只在目標是磁碟機路徑時才算：/LOG:<scope>、--output:<scope>，以及摺疊後變成 file:\<scope>
// 的 file:///C:/x。scp host:<scope>、-v C:\x:<scope> 因此也算(已知誤擋，與 macOS 版相同)。
// UNC、~ 目標前的 `:` 要是旗標結尾(-Path:、--output:、/LOG:，hay 的 / 已換成 \)：D:\host\share\scope 不是
// UNC scope \\host\share\scope。
// 用索引往左看，不對 hay.slice(0, i) 跑 regex：近似命中多的長指令才不會變平方成本。
function isPathLeftBoundary(hay, i, target) {
  const isEdge = (k) => k === 0 || PATH_LEFT_SEPARATOR.test(hay[k - 1]);
  if (isEdge(i)) return true;
  if (/^[a-z]:/.test(target) && (hay[i - 1] === ":" || (hay[i - 1] === "\\" && hay[i - 2] === ":"))) return true;
  if (hay[i - 1] === ":") {
    let k = i - 1;
    while (k > 0 && (hay[k - 1] === "-" || (hay[k - 1] >= "a" && hay[k - 1] <= "z"))) k--;
    return hay[k] === "-" ? /[a-z]/.test(hay.slice(k, i - 1)) && isEdge(k) : k < i - 1 && hay[k - 1] === "\\" && isEdge(k - 1);
  }
  let j = i;
  while (j > 0 && hay[j - 1] >= "a" && hay[j - 1] <= "z") j--;
  return j < i && j > 0 && hay[j - 1] === "-" && isEdge(j - 1);
}

// 兩側都要是路徑邊界。右邊是結尾、子路徑或分隔字元(scopeA-other 不算；`:` 算，例如
// docker -v <scope>:/app；`{}` 算，例如 {C:\x,<scope>}\m、<scope>{,.old})。
// scope 就是家目錄時 needle 是裸 ~：它常是運算子或文字，右邊要接 \ 才算。
function containsBoundedPath(hay, needle) {
  let i = hay.indexOf(needle);
  while (i !== -1) {
    const after = hay.charAt(i + needle.length);
    const rightOk = needle === "~" ? after === "\\" : !after || /[\\\s"'`;|&)<>,:{}]/.test(after);
    if (rightOk && isPathLeftBoundary(hay, i, needle)) return true;
    i = hay.indexOf(needle, i + 1);
  }
  return false;
}

// 帶 * ? [ 的路徑逐段比對：要寫到 scope 那一層或更深才算，只寫到上層和字面比對一樣不算。
function containsGlobPath(hay, target) {
  const want = target.split("\\");
  const hit = (tok, at) => {
    if (!/[*?[]/.test(tok) || !isPathLeftBoundary(hay, at, target)) return false;
    const segs = tok.split("\\");
    return segs.length >= want.length && want.every((w, i) => globSegmentMatches(segs[i], w));
  };
  for (const m of hay.matchAll(/[a-z]:\\[^\s"'`;|&<>(){},:=]*|~?\\[^\s"'`;|&<>(){},:=]*/g)) {
    // -Path:\\host\x 的 h:\ 不是磁碟機：掃描式把旗標尾字讀成磁碟機字母，去掉這兩個字再比一次 UNC
    if (hit(m[0], m.index) || (/^[a-z]:/.test(m[0]) && hit(m[0].slice(2), m.index + 2))) return true;
  }
  return false;
}

// 單段 glob 比對(* ? [...])。失配時只退回最後一個 *，成本是 段長 × 名稱長，沒有 RegExp 的組合爆炸。
function globSegmentMatches(seg, name) {
  let s = 0;
  let n = 0;
  let starS = -1;
  let starN = 0;
  while (n < name.length) {
    const step = seg[s] === "*" || s >= seg.length ? 0 : globUnitLength(seg, s, name[n]);
    if (step) {
      s += step;
      n++;
    } else if (seg[s] === "*") {
      starS = ++s;
      starN = n;
    } else if (starS !== -1) {
      s = starS;
      n = ++starN;
    } else {
      return false;
    }
  }
  while (seg[s] === "*") s++;
  return s === seg.length;
}

// seg[s] 開頭的 glob 單位比對字元 ch：比到回傳單位長度，沒比到回傳 0。
// 方括號不成對時 [ 是字面字元(與 shell 相同，後面的 * 照常作用)；`]` 排第一時是集合成員。
function globUnitLength(seg, s, ch) {
  if (seg[s] === "?") return 1;
  if (seg[s] !== "[") return seg[s] === ch ? 1 : 0;
  const negated = seg[s + 1] === "!" || seg[s + 1] === "^";
  const first = s + (negated ? 2 : 1);
  const close = seg.indexOf("]", first + 1);
  if (close === -1) return ch === "[" ? 1 : 0;
  let hit = false;
  for (let i = first; i < close; i++) {
    if (seg[i + 1] === "-" && i + 2 < close) {
      hit = hit || (seg[i] <= ch && ch <= seg[i + 2]);
      i += 2;
    } else {
      hit = hit || seg[i] === ch;
    }
  }
  return hit !== negated ? close - s + 1 : 0;
}

// Windows 專屬 decide-layer 防線：canonical 路徑的「直屬 ~/.claude 根、且長得像 DOS 8.3 短名(~數字)的
// 未解析 leaf」→ 疑似合成短名(空目錄下無真別名可被 realpath 解掉的 SETTIN~1.JSO 這類)，在豁免前 gate。
// 刻意窄化：只擋「直屬 ~/.claude 根」的 leaf，不碰 scratchpad/skills 子目錄/其它 repo/含 `~1` 的合法長名，
// 也不併入 isDangerousPath 或污染 scope/token 判定(Codex 建議)。真別名的攻擊已由 realpath→critical 擋掉。
function isAmbiguousShortNameUnderClaude(canonFp, canonClaude) {
  if (!canonFp || !canonClaude) return false;
  const p = norm(canonFp);
  const c = norm(canonClaude);
  if (!p.startsWith(c + "\\")) return false;
  const rel = p.slice(c.length + 1);
  if (rel.indexOf("\\") !== -1) return false; // 必須是直屬 leaf(不在子目錄下)
  return /~[0-9]/.test(rel);
}

// canonical 路徑是否為安全關鍵檔(在 scope 判定之前永遠 gated)。兩個參數都須是已 canonicalize 的路徑，
// 兩邊同走 realpath → 大小寫/8.3/symlink 一致，比對才可靠。
function isSecurityCriticalPath(canonFp, canonClaude) {
  if (!canonFp) return false;
  const p = norm(canonFp);
  const c = norm(canonClaude);
  return (
    p === c + "\\.super-mode-active" ||
    p === c + "\\.super-mode-consult-ok" ||
    p === c + "\\settings.json" ||
    p === c + "\\settings.local.json" ||
    p === c + "\\.codex-check-last" ||
    p === c + "\\.codex-check-baseline" ||
    p.startsWith(c + "\\hooks\\")
  );
}

// step(iv) scope-outside 捷徑的 claude-root 守衛：~/.claude 是 gate 自己的地盤，永不因「不在 repo
// scope 下」而被 scope-outside 快放行。否則 scoped 旗標 + 無憑證下，可 zero-credential 覆寫非安全關鍵
// 清單、卻仍會被 gate 無條件執行的檔(codex-consult.ps1/super-mode.ps1/任意 .ps1) → 提權。canonFp
// 落在 canonClaude(=~/.claude) 內 → true。合法 ~/.claude 下非關鍵檔已在 step(iii) isExemptPath 放行。
function isUnderClaudeRoot(canonFp, canonClaude) {
  if (!canonFp || !canonClaude) return false;
  const p = norm(canonFp);
  const c = norm(canonClaude);
  return p === c || p.startsWith(c + "\\");
}

function isUnder(p, root) {
  if (!p) return true; // 拿不到路徑就當在 scope 內(保守：仍要憑證)
  if (isDangerousPath(p) || isDangerousPath(root)) return false; // .. 等可疑路徑不可判為「在範圍內」
  const a = norm(p);
  const b = norm(root);
  return a === b || a.startsWith(b + "\\");
}

// 取 MCP 工具名的 action 尾段(最後一個 __ 之後)、lowercase；用於 N5 exact 副作用封鎖(不看 server 名)。
function mcpAction(tool) {
  const s = String(tool == null ? "" : tool);
  const i = s.lastIndexOf("__");
  return (i >= 0 ? s.slice(i + 2) : s).toLowerCase();
}

function isMcpPathlessAllowed(tool) {
  return MCP_PATHLESS_ALLOW.some((p) => {
    if (typeof p === "string") return p === tool;
    if (p instanceof RegExp) return p.test(tool);
    return false; // 非 string 非 RegExp 的髒條目 → fail-closed，不 throw 不放行
  });
}

function isTrustedRepoPath(p, repo) {
  try {
    if (typeof p !== "string" || !p.trim()) return false;
    if (typeof repo !== "string" || !repo.trim()) return false;
    // 字串級檢查：不處理 symlink/junction；未來若保護實體檔案 I/O，需另做 realpath。
    if (/^(?:\\\\[?.]\\|\\\?\?\\)/.test(p)) return false;
    if (/[ .]$/.test(p)) return false;
    if (!/^[a-z]:[\\/]/i.test(p) && !/^\\\\[^\\/]+\\[^\\/]+\\/.test(p)) return false;
    if (hasDotDotSegment(p)) return false;
    const a = norm(p);
    const b = norm(repo);
    if (!a || !b || hasDotDotSegment(a)) return false;
    const sep = "\\";
    return a === b || a.startsWith(b + sep);
  } catch (e) {
    return false;
  }
}

function hasDotDotSegment(value) {
  try {
    return String(value).split(/[\\/]+/).includes("..");
  } catch (e) {
    return true;
  }
}

// 輸入(fp/claude)應已 canonicalize。安全關鍵檔委派給 isSecurityCriticalPath(單一真相源)。
function isExemptPath(fp, claude) {
  if (!fp) return false;
  const p = norm(fp);
  const c = norm(claude);
  // 安全關鍵檔絕不豁免（否則可 Write 偽造憑證 / 覆寫 settings / 抽換 hook 本體自我提權）。
  // 這些檔仍受一般 gating：真的要改就得先有諮詢憑證。(step (ii) 已先擋，這裡是防禦性重複。)
  if (isSecurityCriticalPath(fp, claude)) {
    return false;
  }
  const base = p.split("\\").pop();
  if (
    /^(conftest\.py|pytest\.ini|tox\.ini|noxfile\.py|setup\.cfg|package\.json|makefile|\.pytestrc)$/i.test(base) ||
    /\.ps1$/i.test(base)
  ) {
    return false;
  }
  // tmp root 也走 canonicalize，讓 canon(fp) 與比對基準兩邊都是 realpath 大小寫/短名(尤其 linux
  // case-sensitive norm 在 Windows 測試臺需兩邊一致才不誤判)。tmp 正規化失敗 → 停用 tmp 豁免(fail-closed)。
  const tmpRes = canonicalize(os.tmpdir());
  const underTmp = !tmpRes.dangerous && p.startsWith(norm(tmpRes.path || os.tmpdir()) + "\\");
  return p.startsWith(c + "\\") || underTmp;
}

function isReadOnlyCommand(cmd, tool) {
  return !readOnlyBlocker(cmd, tool);
  // ⚠ 注意：isReadOnlyCommand("") === true（空字串沒有任何 segment 可否決）。
  //   任何「可能沒有 command 欄位」的工具都不可以直接把空字串餵進來判定，否則等於 fail-open。
}

// 不算唯讀的原因，唯讀就回空字串。判定與拒絕訊息共用這一份，兩邊的說法才不會不同。
function readOnlyBlocker(cmd, tool) {
  // 命令/程序替換 = 可跑任意程式 → 一律不算唯讀（$(...)、反引號、<(...)、>(...)）
  if (/\$\(|`|<\(|>\(/.test(cmd)) return "命令替換(引號內的 $(…) 與反引號也算)";
  // 先剝掉無害的重導向，再檢查殘留的 > (寫檔) 就不算唯讀
  const c = stripHarmlessRedirects(cmd, tool);
  if (/>/.test(c)) return "寫檔重導向 >(引號內的也算)";
  if (tool === "PowerShell" && hasUnsafePowerShellCall(c)) return "PowerShell 腳本區塊或 & (…) 裡的指令";
  const seg = commandSegments(c).find((t) => t && !isReadOnlySegment(t));
  if (seg) return "「" + describeSegment(seg) + "」這一段，它不在唯讀白名單";
  return hasExplicitGitWrite(c, tool) ? "git 會寫入的參數(--output、reflog expire 這類)" : "";
}

function isReadOnlySegment(seg) {
  return !ASSIGN_THEN_COMMAND_RE.test(seg) && !gitWritesOutput(seg) && READONLY_SEG.some((re) => re.test(seg));
}

// git diff／log／show／stash show 的 --output 會寫檔。先拿掉引號與反斜線再找，"--output=x"、--out"put" 才認得出來；
// 原本有這些字元時切不準參數，一律當成會寫。獨立的 -- 後面是檔名，不算；但 -- 前一個字是選項時可能是它的值（log --grep --）。
function gitWritesOutput(seg) {
  const bare = seg.replace(/["'\\\u2018-\u201f]/g, "");
  if (!/^git\s/i.test(seg) || !/\s--output(?=[=\s]|$)/i.test(bare)) return false;
  if (bare !== seg) return true;
  const words = seg.split(/\s+/);
  const end = words.findIndex((w, i) => w === "--" && !words[i - 1].startsWith("-"));
  return words.slice(0, end === -1 ? words.length : end).some((w) => /^--output(=|$)/i.test(w));
}

// 拒絕訊息：指出是哪個字樣或哪一段觸發，以及唯讀被誤擋時怎麼改寫。runner 碰暫存路徑時回空字串，類別名稱已經講明原因。
function triggerHint(command, tool) {
  if (!SHELL_TOOLS.includes(tool)) return "";
  const cmd = String(command || "");
  const re = DESTRUCTIVE.find((r) => r.test(cmd));
  const trigger = re ? "「" + describePhrase(cmd.match(re)[0]) + "」這個字樣(引號內的文字也算)" : readOnlyBlocker(cmd, tool);
  if (!trigger) return "";
  return "觸發的是" + trigger + "。若這條其實只是唯讀查看，不必諮詢：改用 Read 工具，或改寫指令，" +
    "拿掉上述字樣與引號內的 | ; & < >(grep 可拆成多個 -e)。";
}

// 引數可能帶密碼或權杖，所以只印賦值的變數名、指令名，SUBCOMMAND_TOOL_RE 的工具再加子指令。
// 賦值後面的字可能還是值的一部分時只印賦值：引號不成對（這一段是從引號中間切開的）、陣列 A=(…)、${…} 裡有空白。
// PowerShell 的 $x=… 不是前綴，當成一個字處理。
function describeSegment(seg) {
  const head = seg.slice(0, 400);
  const words = head.match(/(?:"(?:[^"\\]|\\[^])*"|'[^']*'|\\[^]|[^\s"'\\]|["'\\][^]*)+/g) || [];
  const at = words.findIndex((w) => !/^["']?[a-z_][\w-]*\+?=/i.test(w));
  const assigns = at === -1 ? words : words.slice(0, at);
  const valueMayContinue = /["'\\]/.test(head.replace(/"(?:[^"\\]|\\[^])*"|'[^']*'|\\[^]/g, "")) ||
    assigns.some((w) => w.includes("=(") || w.split("${").length !== w.split("}").length);
  const shown = assigns.slice(0, 2);
  if (at !== -1 && !(assigns.length && valueMayContinue)) {
    shown.push(words[at]);
    if (SUBCOMMAND_TOOL_RE.test(words[at]) && /^[a-z][\w:-]*$/i.test(words[at + 1] || "")) shown.push(words[at + 1]);
  }
  return shown.map(safeWord).join(" ");
}

// DESTRUCTIVE 命中的文字：gh api 那條中間可能夾著標頭，只留頭尾
function describePhrase(matched) {
  const w = matched.replace(/^[;&|(\s]+/, "").split(/\s+/);
  return (w.length > 3 ? [w[0], w[1], "…", w[w.length - 1]] : w).map(safeWord).join(" ");
}

// 單字回顯前的處理：先截短（SECRET_LIKE_RE 對很長的純字母字串是平方成本），等號或左括號後面一律不印，去控制／方向字元，遮掉像金鑰的字串
function safeWord(word) {
  const w = word.slice(0, 400).split(/\s/)[0].replace(/\p{C}/gu, "");
  const end = w.search(/[=(]/);
  const kept = Array.from((end === -1 ? w : w.slice(0, end + 1)).replace(SECRET_LIKE_RE, "(已遮蔽)"));
  return kept.slice(0, 40).join("") + (end !== -1 || kept.length > 40 ? "…" : "");
}

// cwd 被先前的 cd 帶出憑證專案、啟動專案還在裡面時，cd 回去就好。憑證是全機單一檔，可能屬於別的 session 的專案，
// 所以啟動專案不在憑證專案內就不提示；路徑含 & 之類字元時單獨 cd 也會被擋，同樣不提示。
function cdBackHint(tool, projectDir, credRepo) {
  const back = 'cd "' + projectDir + '"';
  if (!SHELL_TOOLS.includes(tool) || !projectDir || !isUnder(projectDir, credRepo) || !isReadOnlyCommand(back, tool)) return "";
  return "這個 session 的啟動專案在憑證專案內，只是目前目錄不在裡面(多半是先前的 cd 帶出去的)：先單獨跑一次 " + back +
    " (不要和別的指令寫在同一條)再重試，不必重新諮詢。若本來就要在目前目錄動手，";
}

// 引號外比完整目標：後面要接斷字字元，>nul.txt、>nul'.txt'、>/dev/nullx 都是別的檔。2>&1、$null 另接
// PowerShell 腳本區塊的 }。引號裡的 > 不是重導向，維持舊的文字比對，grep "2>/dev/nullx" f 才不會變誤擋。
// 引號比對不看跳脫：bash 與 PowerShell 的規則不同，判錯時等同舊版。
// (?<!>) 讓比對只從一串 > 的開頭起算，連續 > 才不會變平方成本。
const QUOTED_OR_DISCARD = /'[^']*'|"[^"]*"|[\d*]?(?<!>)>+\s*(?:nul|\/dev\/null)(?=[\s;|&<>()]|$)|(?:2>&1|[\d*]?(?<!>)>+\s*\$null)(?=[\s;|&<>()}]|$)/gi;

// 分四輪才等同舊版：grep ">nul2>&1" f 要先拿掉 2>&1，>nul 才露出來
function stripQuotedDiscardText(quoted) {
  return quoted
    .replace(/2>&1/g, " ")
    .replace(/[\d*]?(?<!>)>+\s*\$null/gi, " ")
    .replace(/[\d*]?(?<!>)>+\s*nul\b/gi, " ")
    .replace(/[\d*]?(?<!>)>+\s*\/dev\/null/gi, " ");
}

// >$null}、2>&1} 的 } 只有 PowerShell 是腳本區塊結尾。Bash 與 Monitor(走 Git Bash)沒有這種語法，bash 會寫出 } 檔。
// 看工具不數大括號：{、} 可能在註解或引數裡，文字本身分不出來。
function stripHarmlessRedirects(cmd, tool) {
  return cmd.replace(QUOTED_OR_DISCARD, (m, at) => {
    if (/^['"]/.test(m)) return stripQuotedDiscardText(m);
    return cmd[at + m.length] === "}" && tool !== "PowerShell" ? m : " ";
  });
}

// 切成指令段：&& || ; | 換行，以及單一 & (背景作業)，再去掉段首的空白、( 與引號。c 要先剝過重導向，
// 2>&1 的 & 才不會被當分隔。唯讀判定與 runner 判定都走這幾步，「哪裡是指令開頭」才不會各有一套。env 前綴也在這裡拿掉。
function commandSegments(c) {
  return c.replace(/&&|\|\|/g, ";").split(/[;|&\r\n]+/).map((s) => s.trim().replace(/^[&('"\s]+/, "").replace(ENV_PREFIX_RE, ""));
}

// 上面的切段不辨識引號，git diff -G'puts|printf' --output=x、git reflog "expire" 會漏掉。這裡照 shell 的規則切成指令與引數
// （去掉引號與註解），只用來找 git 明示會寫入的寫法；找不到不代表唯讀。# 只在字的開頭是註解：fix\ #123 是一個字。
// PowerShell 的反斜線不跳脫、彎引號也算引號、大括號在字中間也會斷字（${x} 除外）；它的跳脫字元是反引號，出現就不算唯讀，走不到這裡。
const BASH_QUOTED = String.raw`\\[^]|'[^']*'|"(?:\\[^]|[^"\\])*"`;
const BASH_LEXER = shellLexer(BASH_QUOTED, "()", String.raw`'"\\`);
// ${…} 不跨左大括號（名稱裡的要用反引號跳脫），沒閉合時才不會每個都掃到結尾
const POWERSHELL_QUOTED = String.raw`\$\{[^{}]*\}|['\u2018-\u201b](?:[^'\u2018-\u201b]|['\u2018-\u201b]{2})*['\u2018-\u201b]|["\u201c-\u201e](?:[^"\u201c-\u201e]|["\u201c-\u201e]{2})*["\u201c-\u201e]`;
const POWERSHELL_LEXER = shellLexer(
  POWERSHELL_QUOTED,
  "(){}",
  String.raw`'"\u2018-\u201e`
);
function shellLexer(quoted, brackets, quotes) {
  const word = String.raw`(?:${quoted}|[^\s;|&${brackets}${quotes}])+`;
  return { quoted: new RegExp(quoted, "g"), token: new RegExp(String.raw`#[^\r\n]*|[;|&\r\n${brackets}]|${word}`, "g") };
}
function shellCommands(c, tool) {
  const lexer = tool === "PowerShell" ? POWERSHELL_LEXER : BASH_LEXER;
  let words = [];
  const commands = [words];
  const outer = [];
  for (const t of c.match(lexer.token) || []) {
    if (/^[({]$/.test(t)) {
      words.push(""); // 括號本身是外層的一個引數，外層在右括號之後繼續
      outer.push(words);
      commands.push((words = []));
    } else if (/^[)}]$/.test(t) && outer.length) words = outer.pop();
    else if (/^[;|&\r\n)}]$/.test(t)) commands.push((words = []));
    else if (t[0] !== "#") words.push(t.replace(lexer.quoted, (q) => (q[0] === "\\" ? q.slice(1) : q.slice(1, -1))));
  }
  return commands;
}

// 後面那個引數是它的值的 git 選項（2026-12-28 以 git 2.56.1 實測，log／diff／show 都吃才列；只有 log 類吃的另列）：
// --grep '--output' 是搜尋，不是寫檔。
const GIT_VALUE_OPTIONS = new Set((
  "-G -S -I -O -l -n --grep --grep-reflog --author --committer --since --until --after --before --since-as-filter --max-age --min-age " +
  "--max-count --skip --glob --exclude --exclude-hidden --date --encoding --diff-filter --word-diff-regex --line-prefix --src-prefix " +
  "--dst-prefix --inter-hunk-context --stat-width --stat-name-width --stat-count --stat-graph-width --anchored --ws-error-highlight " +
  "--find-object --skip-to --rotate-to --output-indicator-new --output-indicator-old --output-indicator-context --diff-algorithm " +
  "--color-moved-ws --diff-merges --max-depth --ignore-matching-lines"
).split(" "));
const GIT_BUNDLED_SEARCH = /^-[abpsuwzDRW]+[GSIO]$/; // -pS 等於 -p -S；其他字母（-ES）不會把下一個引數當成值
const GIT_LOG_VALUE_OPTION = /^(-L|--decorate-refs(-exclude)?|-q[abpsuwzDRW]*[GSIO])$/; // git diff 遇到這些不吃值，後面的 --output 會寫檔
// env 前綴後面從哪裡開始是 git。選項認不全，所以從第一個 git 看起；它可能是 -u 的值，再從下一個看一次。
// 只有選項全部認得、後面確定是 grep 的才放過：env LC_ALL=C grep -e git -e '--output' 是搜尋。
const ENV_KNOWN_ARG = /^(?:-[i0]?|--ignore-environment|--null|-u\w+|--unset=\w+|\w+=[^$]*)$/;
function gitCandidates(words) {
  if (!/^env(\.exe)?$/i.test(words[0] || "")) return [words];
  let at = 1;
  while (ENV_KNOWN_ARG.test(words[at] || "") || (words[at] === "-u" && /^\w+$/.test(words[at + 1] || ""))) at += words[at] === "-u" ? 2 : 1;
  if (/^(?:[ef]?grep|rg)$/i.test(words[at] || "")) return [];
  const isGit = (w) => /^git$/i.test(w);
  const starts = [words.findIndex(isGit), words.findIndex((w, i) => isGit(w) && !/^(?:-\w*u|--unset)$/.test(words[i - 1]))];
  return starts.filter((i) => i > 0).map((i) => words.slice(i));
}
function isExplicitGitWrite(git) {
  if (!/^git$/i.test(git[0] || "")) return false;
  let at = 1;
  while (/^-/.test(git[at] || "")) at += /^-c$/i.test(git[at]) ? 2 : 1; // -C 目錄、-c 設定
  const sub = git.slice(at, at + 2).join(" ");
  if (/^grep( |$)/i.test(sub)) return false; // git grep 沒有 --output
  if (/^reflog (expire|delete|drop|write)$/i.test(sub)) return true;
  const isLog = /^(log|show|reflog|stash list)( |$)/i.test(sub);
  const takesValue = (w) => GIT_VALUE_OPTIONS.has(w) || GIT_BUNDLED_SEARCH.test(w) || (isLog && GIT_LOG_VALUE_OPTION.test(w));
  for (let i = at + 1; i < git.length && git[i] !== "--"; i++) {
    if (/^--output(=|$)/.test(git[i])) return true;
    if (takesValue(git[i]) && git[i + 1] !== "--") i++; // git 先找 --，不會把它當成值
  }
  return false;
}

// 切詞器不懂輸入重導向、續行與 PowerShell 的屬性存取，遇到就會把後面的引數看錯位。原樣看一次，去掉這些再看一次，
// 任一種讀法會寫就算：多看只會多擋，不會比只看原樣寬鬆。引號與註解裡的不動。
const BASH_REDIRECT_RE = new RegExp(
  String.raw`(\\\n)|${BASH_QUOTED}|(?<=^|[\s;|&()])#[^\r\n]*|((?<=^|[\s;|&()])(?:\{\w+\}|\d+))?(<<<|<<-?|<&|<)(?:[^\S\r\n]|\\\n)*(?:${BASH_QUOTED}|[^\s;|&<()'"\\])*`,
  "g"
);
const PS_MEMBER = String.raw`(?:(?:\.|::)\w+|\[[\w'"$-]*\])+`; // (…).Path、(…)[0].Name、$p.Trim(
const PS_MEMBER_RE = new RegExp(String.raw`${POWERSHELL_QUOTED}|(?<=^|[\s;|&(){}])#[^\r\n]*|(\)${PS_MEMBER})(\()?|(\$\w+(?::\w+)?${PS_MEMBER}\()`, "g");
function commandReadings(c, tool) {
  if (tool === "PowerShell") return [c, c.replace(PS_MEMBER_RE, (m, close, call, open) => (close ? (call ? ";" : ")") : open ? "(" : m))];
  // 10<、{fd}< 的前半是引數還是 fd，bash 3.2、bash 5 與 zsh 各不相同，留著與拿掉都看
  const strip = (keepFd) => c.replace(BASH_REDIRECT_RE, (m, joined, fd, redirect) => (joined ? "" : redirect ? ((keepFd && fd) || "") + " " : m));
  return [c, strip(true), strip(false)];
}
function hasExplicitGitWrite(c, tool) {
  return [...new Set(commandReadings(c, tool))].some((r) => shellCommands(r, tool).some((words) => gitCandidates(words).some(isExplicitGitWrite)));
}

// 接回續行。看工具：PowerShell 是反引號加換行，bash 是反斜線加 LF（接 CRLF 不算）。前面要有空白，才不會把兩個反斜線或
// 結尾是反斜線的路徑當成續行；有 # 就不接，註解行尾的續行字元沒有作用。
function foldLineContinuations(s, tool) {
  return s.includes("#") ? s : s.replace(tool === "PowerShell" ? /[ \t]`\r?\n/g : /[ \t]\\\n/g, " ");
}

// 直接呼叫諮詢/查版/開關腳本時，拿掉無害的重導向與收尾
function stripSafeTail(rest, tool) {
  if (rest.length > 4000) return rest; // 收尾的比對遇到大量連續換行是平方成本；太長就不接受收尾
  let s = stripHarmlessRedirects(rest, tool).trimEnd();
  for (let next = s.replace(CODEX_SAFE_TAIL_RE, ""); next !== s; next = s.replace(CODEX_SAFE_TAIL_RE, "")) s = next.trimEnd();
  return s;
}

// 只有參數、沒夾帶別的指令：換行也是分隔字元；引號外的括號在 PowerShell 會先執行裡面的指令
function isPlainArgs(rest) {
  const s = rest.trimEnd();
  return !/[;&|<>`\r\n]|\$\(/.test(s) && !s.replace(/'[^']*'|"[^"]*"/g, "").includes("(");
}

// PowerShell 腳本區塊：`{` 後面也是指令開頭，但 commandSegments 只切 ; | & 換行，ForEach-Object { rm $_ } 會整段算唯讀。
// 區塊開頭是裸指令名或路徑時要比同一份白名單；$_、引號、( 、[ 開頭是運算式，不比。引號內容先拿掉，避免誤認字串裡的 {。
// 啟發式：if (…) 條件、-MemberName、賦值與巢狀運算式裡藏的指令不查。
const PS_BLOCK_KEYWORD = /^(if|elseif|else|foreach|for|while|do|switch|try|catch|finally|begin|process|end|param|return|break|continue|throw|exit|trap)\b/i;
const PS_SIDE_EFFECT_CALL = /(?:\.|::)(?:Delete|Kill|MoveTo|CopyTo|WriteAll\w+|AppendAll\w+|CreateDirectory|Start|Stop)\s*\(/i;
function hasUnsafePowerShellCall(c) {
  const bare = c.replace(/'[^']*'|"[^"]*"/g, '""');
  // & (Join-Path $d 'x.ps1')：執行括號算出來的程式。commandSegments 會剝掉 & 和 (，只看到裡面的唯讀 cmdlet。
  if (/(?<!&)&\s*\(/.test(bare)) return true;
  if (!bare.includes("{")) return false;
  if (PS_SIDE_EFFECT_CALL.test(bare)) return true;
  for (const m of bare.matchAll(/(?<![@$])\{\s*([^;|&\r\n{}]*)/g)) {
    const head = m[1].trim();
    if (!/^(?:[A-Za-z_~\\/]|\.[\s\\/])/.test(head) || PS_BLOCK_KEYWORD.test(head)) continue;
    const run = head.replace(ENV_PREFIX_RE, ""); // 與 commandSegments 同一套：env 前綴看後面的指令，單獨 env 放行
    if (run && !isReadOnlySegment(run)) return true;
  }
  return false;
}

// 唯讀 runner(pytest/npm/node…)若指向暫存或 ~/.claude 路徑，仍要憑證：堵「先把 conftest.py /
// package.json 寫進豁免區，再用唯讀 runner 執行它」的繞過。Bash/PowerShell 與 Monitor 共用同一
// 份判準，避免兩套規則漂移。
function isRunnerTouchingSensitive(cmd, claudeDir, tool) {
  const RUNNER_RE = /^\S*(pytest|npm|pnpm|yarn|cargo|go|dotnet|eslint|ruff|prettier|tsc|node|python3?)(\.exe)?\b/i;
  if (!commandSegments(stripHarmlessRedirects(cmd, tool)).some((t) => RUNNER_RE.test(t))) return false;
  const low = String(cmd).replace(/\//g, "\\").toLowerCase();
  return low.includes(norm(os.tmpdir())) || low.includes(norm(claudeDir));
}

function demoteToken(token) {
  try {
    const st = fs.statSync(token);
    const target = Date.now() - (WINDOW_MS - GRACE_MS);
    if (st.mtimeMs > target) fs.utimesSync(token, new Date(), new Date(target));
  } catch (e) {}
}

function tryUnlink(p) {
  try {
    fs.unlinkSync(p);
  } catch (e) {}
}

module.exports = { decide, canonicalize };
