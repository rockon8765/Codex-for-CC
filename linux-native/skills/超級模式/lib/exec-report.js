'use strict';
/*
 * exec-report.js -- Linux codex-exec.sh 的派工基準、收工比對與 worker 自述。
 * Windows 版的對應段落寫在 codex-exec.ps1 裡；這裡獨立成檔，因為大目錄要用 node 走訪，bash 也存不了 NUL 分隔的資料。
 *
 *   node exec-report.js before <cwd> <yes|no：往上找得到 .git> <狀態檔> <逐字稿>
 *        記下工作目錄的狀態，並把 BASELINE 段附到逐字稿。
 *   node exec-report.js after <狀態檔> <逐字稿>
 *        再看一次、比對，完整差異附到逐字稿的 CHANGES 段；stdout 印摘要用的幾行。
 *   node exec-report.js quote <最終回覆檔>
 *        stdout 印 worker 原話，每行加「  | 」。
 *   node exec-report.js report <start|end> <報告檔> <本次 stamp>      （內容由 stdin 給）
 *        寫 `-o` 旁邊的 <-o>.report.txt。只覆寫自己產生的一般檔案；end 還要是同一次派工的。
 *
 * 狀態檔有兩個：<狀態檔>（檔案清單，只有非 git 有）與 <狀態檔>.head（最後才寫，有它才代表基準完整）。
 * ⚠️ 狀態檔要放在 worker 沙箱寫不到的地方：after 會照它寫的路徑去跑 git，被改掉就等於讓 worker 指定對哪個 repo 跑。
 * 只供人核對：失敗時 stderr 印一行原因、exit 1，由呼叫端改印「無基準」，不擋派工、不影響退出碼。
 * 不讀檔案內容、不算雜湊：只看大小、mtime、ctime，認更名時加看 inode。分不出變更是誰做的。
 * ⚠️ 一律用同步呼叫：非同步版遇到卡住的檔案系統呼叫時，process.exit() 也會跟著卡住（2026-12-25 實測）。
 *    同步版卡住時由呼叫端的 alarm 收掉。
 */
const fs = require('fs');
const path = require('path');
const os = require('os');
const { spawnSync } = require('child_process');
const { randomBytes } = require('crypto');

// 上限是保底，不是日常會碰到的值：30 萬檔實測走訪，本機目錄 2 到 8 秒、雲端同步目錄 12 到 13 秒，狀態檔約 22 MB。超出的部分明說沒比對到，不當成沒變。
// 收工後的走訪放寬：項目數是派工前的數量再加 maxItems，時限加倍。
const LIMITS = {
  maxItems: 1000000, // 檔案與資料夾合計
  scanSec: 60,
  gitSec: 30,
  show: 30, // 摘要最多列幾個路徑；完整清單在逐字稿
  baseline: 2000, // git 基準最多寫幾筆進逐字稿；完整的在 state 檔
};
const REPORT_MARK = 'CODEX_EXEC_REPORT_V1';
const QUOTE_MAX = 4000;
const QUOTE_HEAD = 2500;
const QUOTE_TAIL = 1000;

const reasonOf = (e) => String((e && e.message) || e).split('\n')[0].slice(0, 200);
// 檔名可以含換行與控制字元：照印會把一個檔拆成好幾行，或冒充腳本自己的行。
const printable = (s) => s.replace(/[\x00-\x1f\x7f-\x9f]/g, (c) => '\\x' + c.charCodeAt(0).toString(16).padStart(2, '0'));
const statOf = (st) => [st.size, st.mtimeMs, st.ctimeMs];
const gone = (e) => Boolean(e) && (e.code === 'ENOENT' || e.code === 'ENOTDIR');
const realOr = (p) => { try { return fs.realpathSync(p); } catch { return p; } };
// ext4 可能在刪檔後立即重用 inode。另比裝置和建立時間，避免把同大小、保留 mtime 的新複本當成更名。
// 以字串保存完整的 64 位元識別碼。檔案系統若不提供建立時間，仍可能無法辨別重用的 inode。
const fileId = (s) => `${s.dev}:${s.ino}:${s.birthtimeNs}`;
// 看一眼路徑。不存在、是資料夾、讀不到要分開：讀不到不能當成刪除。
function look(p) {
  try {
    const s = fs.lstatSync(p, { bigint: true });
    if (s.isDirectory()) return { state: 'dir', st: null };
    // bigint 版的 mtimeMs／ctimeMs 會截掉小數，從 ns 換回毫秒以保留子毫秒的變動。
    const st = [Number(s.size), Number(s.mtimeNs) / 1e6, Number(s.ctimeNs) / 1e6];
    return { state: 'file', st, ino: fileId(s) };
  }
  catch (e) { return { state: gone(e) ? 'gone' : 'unreadable', st: null }; }
}
// 磁碟根、家目錄或它的上層範圍太大。比 dev＋ino 可辨識同目錄的別名，又不會混淆只差大小寫的兩個目錄。
function tooWide(dir) {
  const id = (p) => { try { const s = fs.statSync(p, { bigint: true }); return `${s.dev}:${s.ino}`; } catch { return p; } };
  const me = id(dir);
  for (let p = realOr(os.homedir()); ; p = path.dirname(p)) {
    if (id(p) === me) return true;
    if (p === path.dirname(p)) return false;
  }
}

// ── 比對結果 ─────────────────────────────────────────────────────────────────
const newDiff = () => ({ add: [], mod: [], modDirty: [], replaced: [], del: [], delRepo: [], meta: [], other: [], lost: [], hints: [], notes: [], how: '' });
const firstFew = (a) => a.slice(0, 5).join('、') + (a.length > 5 ? '…' : '');
// 大小或 mtime 不同＝修改；只有 ctime 不同另外算：權限、擴充屬性、雲端同步都會改 ctime，也可能是改完內容又還原時間。
const changed = (a, b) => {
  if (a[0] !== b[0] || a[1] !== b[1]) return 'mod';
  return a[2] !== b[2] ? 'meta' : '';
};

function render(d) {
  const by = (label, list, tail = '') => [...list].sort().map((k) => `  ${label}  ${printable(k)}${tail}`);
  const lines = [
    ...by('刪除', d.delRepo, '（裡面的 .git 不見了，已經不是 repo；資料夾還在）'), // 排最前面：裡面的檔會改列新增，可能多到把它擠出摘要
    ...d.other.map(([label, k]) => `  ${label}  ${printable(k)}`),
    ...by('新增', d.add),
    ...by('修改', d.mod),
    ...by('修改', d.modDirty, '（派工前就有未提交的變更）'),
    ...by('修改', d.replaced, '（派工前就有未提交的變更；原內容可能被更名來的檔蓋掉）'),
    ...by('刪除', d.del),
  ];
  const n = `新增 ${d.add.length}、修改 ${d.mod.length + d.modDirty.length + d.replaced.length}、刪除 ${d.del.length + d.delRepo.length}${d.other.length ? `、其他 ${d.other.length}` : ''}`;
  const tail = [...d.hints];
  if (d.meta.length) tail.push(`另有 ${d.meta.length} 個檔只有 ctime 變（多半是權限、屬性或同步軟體，也可能是改完又還原時間）：${firstFew([...d.meta].sort().map(printable))}`);
  if (d.notes.length) tail.push(`沒比對到：${d.notes.join('；')}`);
  return { title: `檔案變動（${d.how}）：${lines.length ? n : '比對範圍內沒有看到變動'}`, lines, more: [...by('只有 ctime 變', d.meta), ...d.lost.map((l) => `  沒走到  ${l}`)], tail };
}

// ── 非 git：檔案清單 ─────────────────────────────────────────────────────────
/**
 * 由淺到深走訪 root。每個有檔案的資料夾呼叫一次 onDir(rel, [[檔名, 大小, mtime, ctime], …])。
 * 放不下、逾時或讀不到的資料夾整個跳過（連同底下），記在回傳的 skipped；skip 裡的不進去。
 * known 裡的資料夾先走，其他的排後面：收工後先比派工前就有的，worker 新增的大量輸出才不會把額度用完。
 * 不跟進符號連結（只記連結本身），不看 .git。
 */
function walk(root, { skip, known, maxItems, scanSec }, onDir) {
  const deadline = Date.now() + scanSec * 1000;
  const late = `走訪超過 ${scanSec} 秒`;
  const skipped = new Map();
  const queue = [''];
  const fresh = [];
  let items = 0;
  let files = 0;
  let links = 0;
  const visit = (rel) => {
    if (skip.has(rel)) return;
    if (Date.now() > deadline) { skipped.set(rel, late); return; }
    const dir = path.join(root, rel);
    const here = [];
    const dirs = [];
    let hereLinks = 0;
    let why = '';
    let handle = null;
    try {
      // 排進佇列之後才被換成符號連結的，不跟進去。
      if (rel && !fs.lstatSync(dir).isDirectory()) return;
      handle = fs.opendirSync(dir, { bufferSize: 512 });
      for (let ent = handle.readSync(), n = 1; ent; ent = handle.readSync(), n++) {
        if (ent.name === '.git') continue;
        if (items + here.length + dirs.length >= maxItems) { why = `項目數超過上限 ${maxItems}`; break; }
        if (n % 512 === 0 && Date.now() > deadline) { why = late; break; }
        if (ent.isDirectory()) { dirs.push(rel ? `${rel}/${ent.name}` : ent.name); continue; }
        let st;
        try { st = fs.lstatSync(path.join(dir, ent.name)); }
        catch (e) { if (gone(e)) continue; throw e; } // 列舉之後才消失的檔：當成不存在
        if (st.isSymbolicLink()) hereLinks++;
        here.push([ent.name, ...statOf(st)]);
      }
    } catch (e) {
      if (rel && gone(e)) return; // 資料夾自己消失了：同樣當成不存在
      why = '讀不到';
    } finally { if (handle) handle.closeSync(); }
    if (why) { skipped.set(rel, why); return; }
    items += here.length + dirs.length;
    files += here.length;
    links += hereLinks;
    if (here.length) onDir(rel, here);
    for (const d of dirs) (!known || known.has(d) ? queue : fresh).push(d);
  };
  for (let i = 0; i < queue.length; i++) visit(queue[i]);
  for (let i = 0; i < fresh.length; i++) { queue.length = 0; visit(fresh[i]); for (const d of queue) fresh.push(d); }
  return { files, items, links, skipped };
}

function filesBefore(cwd, why, stateFile, limits) {
  if (tooWide(cwd)) throw new Error('工作目錄是磁碟根、家目錄或它的上層，範圍太大');
  const fd = fs.openSync(stateFile, 'w', 0o600);
  let r;
  try {
    let buf = [];
    let size = 0;
    const flush = () => { if (buf.length) fs.writeSync(fd, buf.join('')); buf = []; size = 0; };
    // 一個資料夾一行「"相對路徑"<TAB>[[檔名,大小,mtime,ctime],…]」：收工時只解析走到的那一行，不必整份展開在記憶體裡。
    r = walk(cwd, { ...limits, skip: new Set() }, (rel, here) => {
      const l = `${JSON.stringify(rel)}\t${JSON.stringify(here)}\n`;
      buf.push(l);
      size += l.length;
      if (size > 4e6) flush();
    });
    flush();
  } finally { fs.closeSync(fd); }
  if (r.skipped.has('')) throw new Error(`工作目錄頂層${r.skipped.get('')}`);
  fs.writeFileSync(`${stateFile}.head`, JSON.stringify({ mode: 'files', root: cwd, why, items: r.items, skipped: [...r.skipped] }), { mode: 0o600 });
  return [
    `mode: files ; root: ${printable(cwd)}（${why}） ; entries: ${r.files} ; state: ${stateFile}`,
    ...[...r.skipped].map(([k, v]) => `skipped: ${printable(k)}（${v}）`),
    '檔案清單太長，不寫進逐字稿，只留在 state 檔；正常收尾就刪掉。腳本中途被殺時，用它補做比對的方法見 orchestration「失敗 runbook」。',
  ];
}

function filesAfter(head, stateFile, limits) {
  const before = new Map();
  for (const l of fs.readFileSync(stateFile, 'utf8').split('\n')) {
    const tab = l.indexOf('\t');
    if (tab > 0) before.set(JSON.parse(l.slice(0, tab)), l.slice(tab + 1));
  }
  const d = newDiff();
  const old = new Map(head.skipped);
  const join = (rel, name) => (rel ? `${rel}/${name}` : name);
  const known = new Set(); // 派工前有檔的資料夾，連同它們的上層
  for (const rel of before.keys()) for (let p = rel; p && !known.has(p); p = p.slice(0, Math.max(0, p.lastIndexOf('/')))) known.add(p);
  const wider = { maxItems: head.items + limits.maxItems, scanSec: limits.scanSec * 2 };
  const r = walk(head.root, { ...wider, skip: old, known }, (rel, here) => {
    const prev = new Map((before.has(rel) ? JSON.parse(before.get(rel)) : []).map((f) => [f[0], f]));
    before.delete(rel);
    for (const f of here) {
      const p = prev.get(f[0]);
      prev.delete(f[0]);
      const c = p ? changed(p.slice(1), f.slice(1)) : 'add';
      if (c) d[c].push(join(rel, f[0]));
    }
    for (const name of prev.keys()) d.del.push(join(rel, name));
  });
  if (r.skipped.has('')) throw new Error(`工作目錄頂層${r.skipped.get('')}`); // 什麼都沒比到，不能說成沒有變動
  // 派工前有檔、這次沒走到的資料夾：它或上層在這次被跳過 ⇒ 結果不明；否則是檔案都不見了。
  const lost = (rel) => {
    for (let p = rel; p; p = p.slice(0, Math.max(0, p.lastIndexOf('/')))) if (r.skipped.has(p)) return true;
    return false;
  };
  let unknown = 0;
  for (const [rel, line] of before) {
    const list = JSON.parse(line);
    if (lost(rel)) unknown += list.length;
    else for (const f of list) d.del.push(join(rel, f[0]));
  }
  const where = (m, tag) => [...m].map(([k, v]) => `${printable(k)}（${tag}${v}）`);
  const late = where(r.skipped, '收工後');
  const dirs = [...where(old, ''), ...late];
  if (dirs.length > 5) d.lost = late; // 摘要只列前 5 個；派工前跳過的已經在 BASELINE 段
  if (dirs.length) d.notes.push(`${dirs.length} 個資料夾：${firstFew(dirs)}`);
  if (unknown) d.notes.push(`派工前記過的 ${unknown} 個檔收工後沒走到，結果不明`);
  if (r.links) d.notes.push(`${r.links} 個符號連結只看連結本身，不看指到的內容`);
  d.how = `${head.why}，檔案清單派工前後比對`;
  return d;
}

// ── git：HEAD 與 status ──────────────────────────────────────────────────────
// 這些指令在沙箱外、以使用者的權限執行，而 repo 的設定可能是 worker 寫的（這次或上次派工留下的）：不得執行設定裡指定的指令。
//   - --no-optional-locks 不改 index；關掉 fsmonitor 免得執行外部程式。不做 git add／write-tree 之類的快照。
//   - 跑 status 前停用所有 filter（noFilters）。代價：Git LFS 這類檔的大小或時間變過，就會列成修改，即使內容相同。
//   - 部分複製的 repo 缺物件時會自動去抓，用的 ssh 指令也來自設定。舊版 Git 不認得 GIT_NO_LAZY_FETCH，
//     摘要用的 git 子程序另設空的 GIT_ALLOW_PROTOCOL，拒絕所有傳輸協定。
//   - status 帶 --ignore-submodules=dirty：只比 submodule 指到哪個 commit，不進去跑 status；它的 .git 是 worker 換得掉的。
//   - 收工後先確認 git 目錄還是派工前那一個（gitAfter），-d 是子目錄時 worker 可以在裡面 git init。
function git(cwd, args, limits, extraEnv = {}) {
  const env = { ...process.env, GIT_NO_LAZY_FETCH: '1', GIT_ALLOW_PROTOCOL: '', ...extraEnv };
  for (const k of ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE']) delete env[k]; // 只看 cwd 所在的 repo
  const r = spawnSync('git', ['--no-optional-locks', '-c', 'core.fsmonitor=false', ...args], {
    cwd, env, encoding: 'utf8', timeout: limits.gitSec * 1000, maxBuffer: 1 << 29, stdio: ['ignore', 'pipe', 'pipe'],
  });
  if (r.error) throw r.error; // 沒裝、逾時、輸出超過上限
  // 退出碼 1 是「答案為否」（還沒有 commit、沒被忽略），由呼叫端判斷；其他失敗照丟。
  if (r.status !== 0 && r.status !== 1) throw new Error(`git ${args[0]} 失敗（${r.signal || r.status}）`);
  return r;
}
// 停用 filter 的環境變數：用 GIT_CONFIG_* 蓋過 repo 的設定。使用者自己設的 GIT_CONFIG_* 接在前面，不蓋掉。
// 列出全部再自己篩：git 的 --get-regexp 比對不到名稱含非法 UTF-8 位元組的設定，會漏列。名稱可以是空字串（filter..clean）。
// 非法位元組讀進來會變成替代字元，用這個名稱蓋不到原本的設定，所以丟例外，不退回沒有防護的 status。
function noFilters(cwd, limits) {
  // Git 2.31 之前會忽略 GIT_CONFIG_COUNT。列名稱時附帶一個隨機鍵，確認這次的 Git 真會套用，
  // 也避免 repo 內剛好有同名設定。驗不過就不跑 status，派工前會改用檔案清單。
  let n = Number(process.env.GIT_CONFIG_COUNT) || 0;
  const probe = `codex.filterprobe${randomBytes(16).toString('hex')}`;
  const r = git(cwd, ['config', '-z', '--name-only', '--list'], limits, {
    GIT_CONFIG_COUNT: String(n + 1), [`GIT_CONFIG_KEY_${n}`]: probe, [`GIT_CONFIG_VALUE_${n}`]: '1',
  });
  if (r.status !== 0) throw new Error('git config 失敗');
  const names = r.stdout.split('\0');
  if (!names.includes(probe)) throw new Error('git 不支援 GIT_CONFIG_COUNT，無法停用 filter');
  const keys = names.filter((k) => /^filter\.[^]*\.(clean|process|required)$/.test(k));
  if (keys.some((k) => k.includes('\ufffd'))) throw new Error('git 設定裡有讀不出名稱的 filter');
  const env = {};
  for (const k of new Set(keys)) {
    env[`GIT_CONFIG_KEY_${n}`] = k;
    env[`GIT_CONFIG_VALUE_${n}`] = k.endsWith('.required') ? 'false' : '';
    n++;
  }
  return n ? { ...env, GIT_CONFIG_COUNT: String(n) } : {};
}
const gitDirOf = (cwd, limits) => git(cwd, ['rev-parse', '--absolute-git-dir'], limits).stdout;

function gitScan(cwd, top, limits) {
  const h = git(cwd, ['rev-parse', '--verify', '-q', 'HEAD'], limits);
  const r = git(cwd, ['status', '--porcelain', '-z', '--untracked-files=all', '--ignore-submodules=dirty'], limits, noFilters(cwd, limits));
  if (r.status !== 0) throw new Error('git status 失敗');
  const parts = r.stdout.split('\0');
  const files = new Map();
  for (let i = 0; i < parts.length; i++) {
    if (parts[i].length < 4) continue;
    const code = parts[i].slice(0, 2);
    const name = parts[i].slice(3);
    const from = /[RC]/.test(code) ? parts[++i] || '' : ''; // 更名／複製：下一格是來源路徑
    const twice = files.get(name); // 已 staged 刪除又重建的檔會列兩次（D 與 ??）
    files.set(name, { code: twice ? `${twice.code}+${code}` : code, from, ...look(path.join(top, name)) });
  }
  return { head: h.status === 0 ? h.stdout.trim() : '', files, warn: r.stderr.split('\n').filter(Boolean) };
}
const NO_HEAD = '（還沒有 commit）';
// 索引裡的 submodule。沒有變動時不在 status 裡，從索引找；衝突中的也在索引裡。
const submodules = (top, limits) => git(top, ['ls-files', '-s', '-z'], limits).stdout.split('\0').filter((l) => l.startsWith('160000 ')).map((l) => l.slice(l.indexOf('\t') + 1));

// 認得出是不是同一個資料夾；不在就回空字串。
const dirId = (top, k) => { try { const s = fs.lstatSync(path.join(top, k), { bigint: true }); return s.isDirectory() ? fileId(s) : ''; } catch { return ''; } };

function gitBefore(cwd, stateFile, limits) {
  const top = git(cwd, ['rev-parse', '--show-toplevel'], limits).stdout.replace(/\n$/, '');
  if (!top) throw new Error('找不到工作樹');
  if (tooWide(top)) return { why: 'git 頂層是家目錄或它的上層' }; // 只看 -d 底下，不列整個家目錄
  // 整個工作目錄都被 .gitignore 忽略時，git status 什麼都看不到，改用檔案清單。
  if (git(cwd, ['check-ignore', '.'], limits).status === 0) return { why: '工作目錄被 .gitignore 忽略' };
  const s = gitScan(cwd, top, limits);
  const subs = submodules(top, limits);
  const head = { mode: 'git', root: top, cwd, gitDir: gitDirOf(cwd, limits), head: s.head, files: [...s.files], subs, subIds: subs.map((k) => [k, dirId(top, k)]), warn: s.warn };
  fs.writeFileSync(`${stateFile}.head`, JSON.stringify(head), { mode: 0o600 });
  const more = s.files.size - limits.baseline;
  return {
    lines: [
      `mode: git ; root: ${printable(top)} ; HEAD: ${s.head || NO_HEAD} ; entries: ${s.files.size} ; state: ${stateFile}`,
      'git\tsize\tmtime(UTC)\tpath',
      ...[...s.files].slice(0, limits.baseline).map(([k, f]) => [f.code, f.st ? f.st[0] : '-', f.st ? new Date(f.st[1]).toISOString() : '-', printable(k)].join('\t')),
      ...(more > 0 ? [`…另外 ${more} 筆只在 state 檔（<state>.head）`] : []),
    ],
  };
}

// 派工前後的更名：git 的 R／C 是和 HEAD 比，不代表 worker 這次搬了哪一個檔，所以靠檔案本身認——來源、大小、mtime 與 inode 都相同。
// arrived＝這次列成「更名或複製」的目的檔 [來源, 這次的紀錄]；vanished＝派工前在、現在不見或換成別的檔 [路徑, 派工前的紀錄]。
// 回傳認得出是被搬走的路徑。同樣條件的檔不見得比出現的多，就分不出哪一個被搬走：都不算，寧可多列刪除。
function movedPaths(arrived, vanished) {
  const key = (from, st) => `${from}\0${st[0]}\0${st[1]}`;
  // p.from：派工前就更名過，這次又改名。未追蹤的檔只是和來源同名，不拿檔名當來源。
  const keysOf = ([k, p]) => [p.code === '??' ? '' : k, p.from].filter(Boolean).map((from) => key(from, p.st));
  // inode 也要對得上。硬連結的幾個路徑共用一個 inode：一個目的檔只能抵一個路徑，不夠抵就分不出是哪一個。
  const withIno = (x, p) => `${x}\0${p.ino}`;
  const tally = (list) => list.reduce((m, x) => m.set(x, (m.get(x) || 0) + 1), new Map());
  const here = tally(arrived.flatMap(([from, f]) => { const x = key(from, f.st); return [x, withIno(x, f)]; }));
  const lost = tally(vanished.flatMap((v) => keysOf(v).flatMap((x) => [x, withIno(x, v[1])])));
  const enough = (x) => (here.get(x) || 0) >= lost.get(x);
  const isMoved = (v) => keysOf(v).some((x) => enough(x) && enough(withIno(x, v[1])));
  return new Set(vanished.filter(isMoved).map(([k]) => k));
}

function gitAfter(head, limits) {
  if (gitDirOf(head.cwd, limits) !== head.gitDir) throw new Error('工作目錄的 git 目錄換了，可能是 worker 在裡面 git init；為了安全沒有對它跑 git status');
  const s = gitScan(head.cwd, head.root, limits);
  const had = new Map(head.files);
  const before = new Map(had);
  const d = newDiff();
  if (s.head !== head.head) {
    d.other.push(['HEAD 改變', `${head.head || NO_HEAD} → ${s.head || NO_HEAD}`]);
    if (s.head) d.hints.push(`HEAD 變了，commit 裡的變動不算在上面的數字：${head.head ? `用 git diff --stat ${head.head} ${s.head} 看` : '派工前還沒有 commit，用 git log --stat 看'}。`);
  }
  const movedFrom = new Set(head.files.map(([, p]) => p.from)); // 派工前就已更名：舊檔名本來就不在了
  const noFile = (state) => state === 'gone' || state === 'dir'; // 變成同名資料夾，原本的檔也是不在了
  const isGone = (k) => noFile(look(path.join(head.root, k)).state);
  const arrived = [];
  const replaced = []; // 派工前就有別的檔、這次被更名來的檔接手的路徑
  const subs = new Set([...(head.subs || []), ...submodules(head.root, limits)]); // 這次才移出索引的，只有派工前的清單看得到；舊版留下的基準沒有這份清單
  // submodule 移出索引後，status 除了 sub 還會多一筆未追蹤的 sub/（裡面有 .git）。還是派工前那個資料夾就不是新增；
  // 搬走或刪掉後在原路徑新建的，資料夾不同，照樣算新增。
  const subIds = new Map(head.subIds || []);
  const subName = (k) => { const sub = k.slice(0, -1); return k.endsWith('/') && subIds.get(sub) && subIds.get(sub) === dirId(head.root, sub) ? sub : k; };
  const cleanLost = new Set(); // 派工前沒有修改（不在 status 裡）、這次不見了的更名來源
  const noteSource = (from) => { if (from && !had.has(from) && !movedFrom.has(from) && isGone(from)) cleanLost.add(from); };
  for (const [k, f] of s.files) {
    const p = before.get(k);
    before.delete(k);
    // 派工前列過的看檔案在不在就好，狀態碼不一定有 D（合併衝突中的 UU 被刪掉仍是 UU）。
    // 現在是資料夾時，要確定原本是檔案：submodule 與巢狀 repo 本來就是資料夾。
    const lost = f.state === 'gone' ? (p ? p.state !== 'gone' : /D|U|AA/.test(f.code))
      : f.state === 'dir' && (p ? p.state === 'file' : /D|U|AA/.test(f.code) && !subs.has(k));
    if (!p && movedFrom.has(k) && (lost || f.state === 'gone')) continue;
    if (lost) {
      d.del.push(k);
      noteSource(f.from); // 更名後又刪掉：派工前就在的是原檔名
      continue;
    }
    // 來源變了、inode 也不同：路徑上換了一個檔，大小與 mtime 剛好相同也算。
    const swapped = p && p.st && f.st && f.from && p.from !== f.from && p.ino !== f.ino;
    const c = swapped ? 'mod' : p && (p.st && f.st ? changed(p.st, f.st) : p.state !== f.state && 'mod');
    if (p && (c !== 'mod' || p.from === f.from || !f.from)) { // 派工前就列在 status 的檔：看檔案本身有沒有動，不看狀態碼
      if (c !== 'mod') noteSource(f.from); // 檔案沒動，git 卻改說它是某個檔更名來的：是那個來源這次不見了
      if (c === 'mod') d.modDirty.push(k);
      else { // 例如被 git add：不說成修改
        const what = [p.code !== f.code && `${p.code} → ${f.code}`, p.from && f.from && p.from !== f.from && `更名來源 ${printable(p.from)} → ${printable(f.from)}`].filter(Boolean);
        if (what.length) d.other.push([`只有 git 狀態改變（${what.join('，')}）`, k]);
        if (c) d.meta.push(k);
      }
    } else if (f.code.includes('+')) d.other.push([`git 狀態 ${f.code}（索引裡已刪除，檔案還在）`, k]);
    else if (f.from) {
      d.other.push(['更名或複製', `${f.from} → ${k}`]);
      if (f.st) arrived.push([f.from, f]);
      if (p && p.st) replaced.push([k, p]);
    } else if (subName(k) !== k) {
      if (!s.files.has(subName(k))) d.mod.push(subName(k)); // 連移除都 commit 了，status 只剩這一筆
    } else if (/[?A]/.test(f.code)) d.add.push(k);
    else d.mod.push(k);
  }
  const arrivedFrom = new Set(arrived.map(([from]) => from));
  for (const from of cleanLost) if (!arrivedFrom.has(from)) d.del.push(from); // 有新的目的檔時，上面已列成更名
  // 被接手的路徑，原本的檔沒出現在別處就不是被搬走：不拿去配對，免得佔掉別的檔的名額，害真的搬走的多列刪除。
  const inodes = new Set(arrived.map(([, f]) => f.ino));
  const moved = movedPaths(arrived, arrived.length ? [...[...before].filter(([k, p]) => p.st && isGone(k)), ...replaced.filter(([, p]) => inodes.has(p.ino))] : []);
  for (const [k] of replaced) if (!moved.has(k)) d.replaced.push(k); // 搬到別處的，上面已列成更名
  const sources = new Set([...s.files.values()].map((f) => f.from));
  for (const [k, p] of before) { // 派工前列在 status、現在沒有了
    const now = look(path.join(head.root, k));
    if (moved.has(k)) continue; // 上面已列成更名
    if (now.state === 'gone' && p.state === 'gone' && (sources.has(k) || (p.from && sources.has(p.from)))) continue; // 派工前就不在了，這次只是 git 把它認成更名的來源
    const wrote = now.st && (!p.st || changed(p.st, now.st) === 'mod') ? '；派工期間被寫過' : '';
    if (now.state === 'gone' ? p.state !== 'gone' : now.state === 'dir' && p.state === 'file') d.del.push(k);
    // 結尾有 / 的是未追蹤的巢狀 repo。資料夾還在、裡面的 .git 不見了，就不是「改回 HEAD 或已 commit」。
    else if (k.endsWith('/') && now.state === 'dir' && look(path.join(head.root, k, '.git')).state === 'gone') d.delRepo.push(k);
    else if (now.state === 'unreadable') d.other.push(['結果不明（收工後讀不到）', k]);
    else d.other.push([`不再是未提交變更（改回 HEAD、已 commit 或改成被忽略${wrote}）`, k]);
  }
  d.notes.push('.gitignore 忽略的檔');
  // 搬走後原地改寫、又還原時間的，大小、時間與 inode 都一樣，看不出來。
  if (moved.size) d.notes.push(`認定被搬走的 ${moved.size} 個檔沒比內容：${firstFew([...moved].map(printable))}`);
  // 巢狀 repo 與 submodule 的內容一律沒看（見上面的安全說明）。
  const nested = new Set([...[...s.files].filter(([, f]) => f.state === 'dir' && !/D|U|AA/.test(f.code)).map(([k]) => subName(k)), ...subs]);
  if (nested.size) d.notes.push(`巢狀 repo／submodule 的內容：${firstFew([...nested].map(printable))}`);
  const warn = [...new Set([...head.warn, ...s.warn])];
  if (warn.length) d.notes.push(`git status 有警告，那些地方可能沒看到：${firstFew(warn.map((w) => printable(w).slice(0, 200)))}`);
  d.how = `git status 派工前後比對${head.root === head.cwd ? '' : `，路徑從 ${printable(head.root)} 起算`}`;
  return d;
}

// ── 子命令 ────────────────────────────────────────────────────────────────
function before(cwd, hasGit, stateFile, log, limits = LIMITS) {
  let why = '不是 git 目錄';
  let lines = null;
  if (hasGit === 'yes') {
    try { const g = gitBefore(cwd, stateFile, limits); lines = g.lines; why = g.why; }
    catch { why = 'git 用不了'; } // 沒裝、safe.directory、.git 壞掉、逾時…
  }
  if (!lines) lines = filesBefore(cwd, why, stateFile, limits);
  fs.appendFileSync(log, `===== BASELINE =====\n${lines.join('\n')}\n`);
}

function after(stateFile, log, limits = LIMITS) {
  const head = JSON.parse(fs.readFileSync(`${stateFile}.head`, 'utf8'));
  const r = render(head.mode === 'git' ? gitAfter(head, limits) : filesAfter(head, stateFile, limits));
  let rest = '個見逐字稿的 CHANGES 段';
  try { fs.appendFileSync(log, `${['===== CHANGES =====', r.title, ...r.lines, ...r.more, ...r.tail].join('\n')}\n`); }
  catch { rest = '個沒列出，而且清單寫不進逐字稿，請自行核對'; }
  const more = r.lines.length - limits.show;
  return [r.title, ...r.lines.slice(0, limits.show), ...(more > 0 ? [`  …另外 ${more} ${rest}`] : []), ...r.tail].join('\n');
}

// 原樣引用、每行加前綴，不判讀，也冒充不了腳本自己的行。太長時留頭尾並說明省略多少。
function quote(file) {
  let say = fs.readFileSync(file, 'utf8').replace(/\r\n?/g, '\n').replace(/[\x00-\x08\x0b-\x1f\x7f-\x9f]/g, ' ').trim();
  if (say.length > QUOTE_MAX) {
    const cut = say.length - QUOTE_HEAD - QUOTE_TAIL;
    say = `${say.slice(0, QUOTE_HEAD)}\n…（中間省略 ${cut} 字，全文在 last message 檔）…\n${say.slice(-QUOTE_TAIL)}`;
  }
  return say.split('\n').map((l) => `  | ${l}`).join('\n');
}

// `-o` 旁邊的報告。路徑是推導出來的、不是使用者點名的，所以只覆寫認得出來的檔；先寫暫存檔再 rename，讀的人不會看到半份。
function writeReport(phase, file, stamp, body) {
  let head = null;
  try {
    if (!fs.lstatSync(file).isFile()) throw new Error('同名的項目不是一般檔案，不覆寫');
    const fd = fs.openSync(file, 'r');
    try { const b = Buffer.alloc(200); head = b.toString('utf8', 0, fs.readSync(fd, b, 0, b.length, 0)).split('\n'); } finally { fs.closeSync(fd); }
  } catch (e) { if (!gone(e)) throw e; }
  if (head && head[0] !== REPORT_MARK) throw new Error('已有同名檔，而且不是派工報告，不覆寫');
  if (phase === 'end' && head && head[1] !== `run: ${stamp}`) throw new Error('報告已換成另一次派工的（兩次派工共用同一個 -o？），不覆寫');
  const tmp = `${file}.tmp-${process.pid}`;
  // 專屬建立成功後才接手清理。若撞到別次派工留下的檔，原樣保留。
  const fd = fs.openSync(tmp, 'wx', 0o600);
  try {
    try { fs.writeFileSync(fd, `${REPORT_MARK}\nrun: ${stamp}\n${body}`); }
    finally { fs.closeSync(fd); }
    fs.renameSync(tmp, file);
  } catch (e) { try { fs.unlinkSync(tmp); } catch { /* 暫存檔本來就不在 */ } throw e; }
}

if (require.main === module) {
  const [cmd, ...a] = process.argv.slice(2);
  try {
    if (cmd === 'before') before(a[0], a[1], a[2], a[3]);
    else if (cmd === 'after') process.stdout.write(`${after(a[0], a[1])}\n`);
    else if (cmd === 'quote') process.stdout.write(`${quote(a[0])}\n`);
    else if (cmd === 'report') writeReport(a[0], a[1], a[2], fs.readFileSync(0, 'utf8'));
    else throw new Error(`未知的子命令：${cmd}`);
  } catch (e) {
    process.stderr.write(`${reasonOf(e)}\n`);
    process.exitCode = 1;
  }
}

module.exports = { before, after, quote, walk, writeReport, LIMITS };
