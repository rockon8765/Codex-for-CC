#!/usr/bin/env node
// 超級模式 consult-gate 回歸測試臺：讀 gate-cases.json，逐案呼叫 decide(input, fakeBaseDir)。
// 佔位符：__TMP__ → os.tmpdir()（真實系統暫存，不可自造——scratchpad 豁免判定依賴它）、
//         __BASE__ → 每案獨立的假 ~/.claude（mkdtemp，案後即刪）。
//         __HOME__ → os.homedir()（比 ~ 拼法要用真實家目錄，hook 讀的就是它）。
const fs = require("fs");
const os = require("os");
const path = require("path");

const casesPath = path.join(__dirname, "gate-cases.json");
const cases = JSON.parse(fs.readFileSync(casesPath, "utf8").replace(/^﻿/, ""));

// hook 載入：同目錄樹 repo 內 hooks/ 優先（tests → 超級模式 → skills → base → hooks，
// repo 與部署 ~/.claude 布局皆成立），確保 repo 測試驗證 repo 內 hook、不被安裝版污染；
// 相對路徑找不到(非標準部署/只同步 tests)才 fallback 到 ~/.claude/hooks/ 現役 hook。
const hookCandidates = [
  path.join(__dirname, "..", "..", "..", "hooks", "super-mode-consult-gate.js"),
  path.join(os.homedir(), ".claude", "hooks", "super-mode-consult-gate.js"),
];
const hookPath = hookCandidates.find((p) => fs.existsSync(p));
if (!hookPath) {
  console.error("hook not found in: " + hookCandidates.join(" | "));
  process.exit(1);
}
// 在 Windows 上驗 macOS hook 是模擬：它只認 / 開頭的 scope 與家目錄，用 C:\Users\… 當 __HOME__ 會整批假紅。
// 真 Mac 走不到這裡。家目錄不能用 /Users/u：那是案例自己的專案路徑。
if (process.platform === "win32" && fs.readFileSync(hookPath, "utf8").includes("path.posix")) {
  process.env.USERPROFILE = "/Users/tester";
  console.log("在 Windows 上模擬 POSIX 家目錄 /Users/tester（不是真 Mac 驗證）");
}
const { decide } = require(hookPath);

function replacePlaceholders(value, replacements) {
  if (typeof value === "string") {
    return value.replace(/__TMP__/g, replacements.tmp).replace(/__BASE__/g, replacements.base).replace(/__HOME__/g, replacements.home);
  }
  if (Array.isArray(value)) return value.map((v) => replacePlaceholders(v, replacements));
  if (value && typeof value === "object") {
    return Object.fromEntries(
      Object.entries(value).map(([k, v]) => [k, replacePlaceholders(v, replacements)])
    );
  }
  return value;
}

const failures = [];

for (const tc of cases) {
  const fakeBaseDir = fs.mkdtempSync(path.join(os.tmpdir(), "gate-"));
  const replacements = { tmp: os.tmpdir(), base: fakeBaseDir, home: os.homedir() };

  try {
    if (tc.flagContent !== null && tc.flagContent !== undefined) {
      const flag = path.join(fakeBaseDir, ".super-mode-active");
      fs.writeFileSync(flag, replacePlaceholders(String(tc.flagContent), replacements), "utf8");
      if (tc.flagAgeMs !== null && tc.flagAgeMs !== undefined) {
        const t = new Date(Date.now() - Number(tc.flagAgeMs));
        fs.utimesSync(flag, t, t);
      }
    }

    if (tc.tokenAgeMs !== null && tc.tokenAgeMs !== undefined) {
      const token = path.join(fakeBaseDir, ".super-mode-consult-ok");
      const content = (tc.tokenContent !== undefined && tc.tokenContent !== null)
        ? replacePlaceholders(tc.tokenContent, replacements)
        : new Date().toISOString();
      fs.writeFileSync(token, content, "utf8");
      const t = new Date(Date.now() - Number(tc.tokenAgeMs));
      fs.utimesSync(token, t, t);
    }

    const input = replacePlaceholders(tc.input, replacements);
    // 長指令案例：command 後接 unit 重複 times 次、再接 tail，JSON 不必放幾百 KB 字面值
    if (tc.commandRepeat) input.tool_input.command += tc.commandRepeat.unit.repeat(tc.commandRepeat.times) + (tc.commandRepeat.tail || "");
    // 一律傳物件：projectDir 每案明確給(預設空字串)，不讓 hook 讀到跑測試那個 session 的
    // CLAUDE_PROJECT_DIR；MCP policy 同樣走第二參數注入。
    const testOpts = {
      baseDir: fakeBaseDir,
      projectDir: typeof tc.projectDir === "string" ? replacePlaceholders(tc.projectDir, replacements) : "",
    };
    if (tc.mcpPolicy !== undefined && tc.mcpPolicy !== null) {
      testOpts.mcpPolicy = replacePlaceholders(tc.mcpPolicy, replacements);
    }
    const startedAt = Date.now();
    const res = decide(input, testOpts);
    const elapsedMs = Date.now() - startedAt;
    const got = res && res.allow ? "allow" : "deny";
    if (tc.expectMaxMs !== undefined && elapsedMs > tc.expectMaxMs) {
      failures.push({ name: tc.name, expect: "<=" + tc.expectMaxMs + "ms", got: elapsedMs + "ms", reason: "decide() 太慢" });
    }
    if (got !== tc.expect) {
      failures.push({
        name: tc.name,
        expect: tc.expect,
        got,
        reason: res && res.reason ? res.reason : ""
      });
    } else if (tc.expectReasonIncludes) {
      const reason = res && res.reason ? res.reason : "";
      if (!reason.includes(tc.expectReasonIncludes)) {
        failures.push({
          name: tc.name,
          expect: 'reason~="' + tc.expectReasonIncludes + '"',
          got: reason || "(no reason)",
          reason: "reason substring missing"
        });
      }
    }
    // 不該出現的字樣（秘密值、會把人帶錯的步驟）；失敗時不印整段訊息，免得把它要擋的值又印出來
    if (tc.expectReasonExcludes && String((res && res.reason) || "").includes(tc.expectReasonExcludes)) {
      failures.push({ name: tc.name, expect: "reason 不含指定字樣", got: "含有", reason: "reason 出現不該有的字樣" });
    }

    // 憑證消耗檢查：收尾/發佈動作放行後 demoteToken() 會把 token mtime 推到「只剩 GRACE_MS(3 分鐘)」，
    // 即 age ≈ 17 分鐘。用 15 分鐘當門檻分辨「有無被消耗」；上限 20 分鐘抓「降過頭、餘裕沒了」。
    // expectTokenMinAgeMs：降級不得反過來延長快過期的憑證。
    if (tc.expectTokenDemoted !== undefined && got === tc.expect) {
      const tokenPath = path.join(fakeBaseDir, ".super-mode-consult-ok");
      let ageMs = null;
      try { ageMs = Date.now() - fs.statSync(tokenPath).mtimeMs; } catch (e) {}
      const demoted = ageMs !== null && ageMs > 15 * 60 * 1000 && ageMs < 19.9 * 60 * 1000;
      if (demoted !== Boolean(tc.expectTokenDemoted) || (tc.expectTokenMinAgeMs !== undefined && !(ageMs >= tc.expectTokenMinAgeMs))) {
        failures.push({
          name: tc.name,
          expect: "tokenDemoted=" + Boolean(tc.expectTokenDemoted),
          got: "tokenDemoted=" + demoted + (ageMs === null ? " (無憑證檔)" : " (age=" + Math.round(ageMs / 1000) + "s)"),
          reason: "憑證消耗狀態不符"
        });
      }
    }

    // 自癒檢查：過期旗標要連憑證一起刪，未過期的都要留著。expectTokenDemoted 分不出「憑證被刪」與「新鮮憑證」。
    for (const [key, file] of [["expectFlagGone", ".super-mode-active"], ["expectTokenGone", ".super-mode-consult-ok"]]) {
      if (tc[key] === undefined || got !== tc.expect) continue;
      const gone = !fs.existsSync(path.join(fakeBaseDir, file));
      if (gone !== Boolean(tc[key])) {
        failures.push({ name: tc.name, expect: key + "=" + Boolean(tc[key]), got: key + "=" + gone, reason: file + " 的存在狀態不符" });
      }
    }
  } catch (e) {
    failures.push({ name: tc.name, expect: tc.expect, got: "error", reason: e.stack || String(e) });
  } finally {
    fs.rmSync(fakeBaseDir, { recursive: true, force: true });
  }
}

const passed = cases.length - new Set(failures.map((f) => f.name)).size;
console.log(`PASS ${passed}/${cases.length}`);

if (failures.length) {
  for (const f of failures) {
    console.error(`FAIL ${f.name}: expected ${f.expect}, got ${f.got}`);
    if (f.reason) console.error(f.reason);
  }
  process.exit(1);
}
