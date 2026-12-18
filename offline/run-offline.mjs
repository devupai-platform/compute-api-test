import { spawn, spawnSync } from 'node:child_process';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { createHash, randomBytes } from 'node:crypto';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import * as mock from './mock-server.mjs';

const readText = (file) => readFileSync(file, 'utf8');
const sha256 = (file) => createHash('sha256').update(readFileSync(file)).digest('hex');

function isFile(file) {
  try {
    return statSync(file).isFile();
  } catch {
    return false;
  }
}

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const SCRIPT = path.join(ROOT, 'compute-api-test.ps1');
const toolHash = () => {
  const lib = path.join(ROOT, 'lib');
  const files = [SCRIPT, ...readdirSync(lib).filter((n) => n.endsWith('.ps1')).sort().map((n) => path.join(lib, n))];
  const text = files.map((f) => `${path.relative(ROOT, f).split(path.sep).join('/')} ${sha256(f)}`).join('\n') + '\n';
  return createHash('sha256').update(text, 'utf8').digest('hex');
};
const WRAPPER = path.join(HERE, 'run-script.ps1');
const BENCH = path.join(ROOT, 'bench', 'bench.py');
const FIXTURES = path.join(HERE, 'fixtures');
const TAG = 'a1b2c3d4';
const RUN_ID = `${new Date().toISOString().replace(/[-:TZ.]/g, '').slice(0, 14)}-${randomBytes(3).toString('hex')}`;
const OUT_ROOT = path.join(os.tmpdir(), 'compute-api-test-offline', RUN_ID);
const OFFLINE_HOST = 'https://api.example.invalid';
const SHORT_LIMIT_MS = 3 * 60_000;
const FULL_LIMIT_MS = 12 * 60_000;
const LONG_LIMIT_MS = 20 * 60_000;
const STATUSES = new Set(['PASS', 'FAIL', 'INCONCLUSIVE', 'SKIPPED']);
const PARTNER = new RegExp(['run', 'pod'].join('\\s*'), 'i');
const WORDS = new RegExp(`(${['ven' + 'dor', 'pro' + 'vider', 'up' + 'stream', 'pro' + 'xy', 'gate' + 'way', 'rou' + 'ting', 'hos' + 'ting'].join('|')})`, 'i');
const MONEY_NAME = /dzd|price|rate(?!_?limit)|hold|balance|amount|cost|budget|cap(?!_overshoot_percent)|spend|usd|eur/i;
const FIVE_DECIMALS = /-?\d+\.\d{5,}/;
const EMAIL = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/;
const PAUSE_LINE = new RegExp(`--instance (\\d+) --run-tag ${TAG}`);
const ANSWER_SUFFIX = ': (test answer)';
const PUBLIC_TOP = ['format', 'tool', 'run', 'preflight', 'summary', 'scenarios', 'dropped_fields'];
const REMOVED_META = ['test', 'run1_tag', 'run2_tag', 'run3_tag', 'expected_commit', 'preflight_only', 'region', 'runway_minutes_typed'];
const SCENARIO_FIELDS = ['name', 'status', 'expected', 'observed', 'notes', 'ms', 'request_ids', 'request_ids_not_stored'];
const NAMES = {
  A1: 'A1 latency',
  'A1-LIMIT': 'A1-LIMIT rate limit enforced',
  A2: 'A2 error contract',
  A3: 'A3 rate headers',
  A4: 'A4 key isolation',
  E3: 'E3 unknown instance id',
  E5: 'E5 switched-off key',
  E6: 'E6 read-only custom key',
  E7: 'E7 cross-account isolation',
  B1: 'B1 idempotency storm',
  E1: 'E1 lost answer then retry',
  B2: 'B2 time to running',
  B3: 'B3 time to first GPU compute',
  B4: 'B4 benchmark',
  B5: 'B5 stop and start the fleet',
  B6: 'B6 delete three times',
  E2: 'E2 stop and delete at the same moment',
  'C-RUNWAY': 'C-RUNWAY look-ahead refusal',
  'C-STOP': 'C-STOP spending cap stop',
  C2: 'C2 refused at the cap',
  C3: 'C3 delete at the cap',
  B7: 'B7 automatic delete',
  D1: 'D1 quote equals charge',
  D2: 'D2 three-way match',
  E4: 'E4 final sweep',
};
const PROMPT = {
  fleet: 'Fleet key: compute API key with write access and a spending cap',
  capTest: 'Limit-test key: compute API key with write access and the smallest spending cap',
  readOnly: 'Read-only key: compute API key, Read only',
  model: 'Model key: model API key',
  modelOptional: 'Model key: model API key (Enter to skip)',
  budget: 'Budget for this run, in your account currency (it must cover the maximum, not the estimate)',
  minutes: 'Automatic delete minutes for every instance',
  gpu: 'GPU type search text',
  fleetSize: 'Fleet size (3 or more; Enter for 3)',
  minimumRunning: 'Minimum running time of a capped key, in minutes (Enter to skip C-RUNWAY)',
  switchedOff: 'Switched-off key (Enter to skip E5)',
  instancesReadOnly: 'Instances-read-only key (Enter to skip E6)',
  secondAccount: 'Second-account read-only key (Enter to skip E7)',
  pause: 'Run the manual GPU step now, then press Enter',
};
const confirmPrompt = (n) => `Type YES to create ${n} instances with the fleet key and 1 with the limit-test key`;
const SKIP_REASON = 'minimum running time not given';
const HINT_READ_ONLY = 'the read-only key is not read-only on instances; create a Read only key';
const EP_NAMES = ['gpu_types', 'limits', 'quotes'];
const LAT_FIELDS = ['samples', 'p50_ms', 'p95_ms', 'p99_ms', 'max_ms', 'non_2xx'];
const isInt = Number.isInteger;
const isObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

let pwshPath = null;
let auth = {};
let passed = 0;
let failed = 0;
const failures = [];

function check(label, cond, detail = '') {
  if (cond) {
    passed += 1;
    console.log(`  ok   ${label}`);
    return;
  }
  failed += 1;
  failures.push(label);
  console.log(`  FAIL ${label}${detail ? ` (${String(detail).slice(0, 600)})` : ''}`);
}

class TimeLimit extends Error {}

function runProcess(cmd, args, timeoutMs) {
  return new Promise((resolve) => {
    const child = spawn(cmd, args, { shell: false, windowsHide: true });
    let out = '';
    let errText = '';
    let timedOut = false;
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (d) => { out += d; });
    child.stderr.on('data', (d) => { errText += d; });
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill();
    }, Math.max(1, timeoutMs));
    const done = (code, extra = '') => {
      clearTimeout(timer);
      resolve({ code, out, err: `${errText}${extra}`, timedOut });
    };
    child.on('error', (e) => done(-1, e.code || e.message));
    child.on('close', (code) => done(code));
  });
}

function resolvePwsh() {
  const name = process.platform === 'win32' ? 'pwsh.exe' : 'pwsh';
  const r = spawnSync(name, ['-NoProfile', '-NonInteractive', '-Command', '[Environment]::ProcessPath'], { shell: false, encoding: 'utf8', windowsHide: true });
  const real = r.status === 0 ? r.stdout.trim() : '';
  return isFile(real) ? real : (r.status === 0 ? name : null);
}

async function runScript(ctx, { answers = [], mode = '', apiBase = ctx.base, stopAfter = '', manual = '', runTag = TAG, outName = 'run' } = {}) {
  const outDir = path.join(OUT_ROOT, ctx.slug, outName);
  const b64 = Buffer.from(JSON.stringify(answers), 'utf8').toString('base64');
  const args = ['-NoProfile', '-NonInteractive', '-File', WRAPPER, '-Script', SCRIPT, '-ApiBase', apiBase, '-AnswersB64', b64, '-OutDir', outDir];
  if (runTag) args.push('-RunTag', runTag);
  if (mode) args.push('-Mode', mode);
  if (stopAfter) args.push('-StopAfterScenario', stopAfter);
  if (manual) args.push('-ManualFile', manual);
  const started = Date.now();
  const r = await runProcess(pwshPath, args, ctx.deadline - started);
  if (r.timedOut) throw new TimeLimit(`${ctx.label}: the PowerShell run passed the case time limit and was stopped`);
  const objects = [];
  const consoleLines = [];
  let exit = null;
  for (const line of r.out.split(/\r?\n/)) {
    if (line.startsWith('@@OUT@@')) objects.push(Buffer.from(line.slice(7), 'base64').toString('utf8'));
    else if (line.startsWith('@@EXIT@@')) exit = Number(line.slice(8));
    else if (line.trim() !== '') consoleLines.push(line);
  }
  const seconds = Math.round((Date.now() - started) / 1000);
  console.log(`  (${seconds} s, exit ${exit})`);
  return { exit, objects, consoleLines, stderr: r.err, outDir };
}

const fixture = (name) => path.join(FIXTURES, name);
const tail = (r, n = 12) => r.consoleLines.slice(-n).join(' | ');
const sameText = (a, b) => (process.platform === 'win32' ? String(a).toLowerCase() === String(b).toLowerCase() : a === b);
const escRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const scenarioOf = (doc, id) => (doc?.scenarios || []).find((s) => String(s?.name).split(' ')[0] === id);
const pubScenarioOf = (doc, id) => (doc?.scenarios || []).find((s) => s?.id === id);
const order = (doc) => (doc?.scenarios || []).map((s) => String(s?.name).split(' ')[0]).join(',');
const gatesOf = (doc) => (Array.isArray(doc?.meta?.preflight?.gates) ? doc.meta.preflight.gates : []);
const gateOf = (doc, name) => gatesOf(doc).find((g) => g?.gate === name);
const gateLine = (r, name) => r.consoleLines.find((l) => new RegExp(`^  ${escRe(name)} +(passed|failed|not proven)( |$)`).test(l));
const gateWord = (r, name) => (/(passed|failed|not proven)/.exec((gateLine(r, name) || '').slice(name.length + 2)) || [])[1];
const prompts = (r) => r.consoleLines.filter((l) => l.endsWith(ANSWER_SUFFIX)).map((l) => l.slice(0, -ANSWER_SUFFIX.length));
const notesOf = (s) => (Array.isArray(s?.notes) ? s.notes.join(' ') : String(s?.notes ?? ''));
const brief = (s) => (s ? `${s.status} ${JSON.stringify(s.observed ?? null).slice(0, 400)} ${notesOf(s)}` : 'missing');
const runInstances = (st) => st.instances.filter((i) => i.name.includes(TAG));
const liveRun = (st) => runInstances(st).filter((i) => ['pending', 'running', 'stopped'].includes(i.status));
const onlyDecoy = (st) => st.instances.length === 1 && st.instances[0].name === mock.DECOY_NAME;
const decoyRunning = (st) => st.instances.find((i) => i.name === mock.DECOY_NAME)?.status === 'running';
const createPosts = (st) => st.log.filter((e) => e.method === 'POST' && e.path === '/v1/compute/instances');
const PROBE_ROLES = ['read-only', 'instances-read-only', 'second-account'];
const fleetNames = (n) => Array.from({ length: n }, (_, k) => `cat-${TAG}-f${k + 1}`);
const num = (v) => (typeof v === 'string' && /^-?\d+(\.\d+)?$/.test(v) ? Number(v) : (typeof v === 'number' ? v : NaN));
const d1Rows = (doc) => Object.entries(scenarioOf(doc, 'D1')?.observed || {}).filter(([, v]) => isObject(v) && 'status' in v && 'settled' in v);

function fullAnswers({ budget, minutes = '1', gpu = 'L40S', fleet = '', minimumRunning = '', optional = true, confirm = 'YES' }) {
  return [
    auth.fleet, auth['limit-test'], auth['read-only'], auth.model, budget, minutes, gpu, fleet, minimumRunning,
    optional ? auth['switched-off'] : '', optional ? auth['instances-read-only'] : '', optional ? auth['second-account'] : '', confirm, '',
  ];
}

const freeAnswers = ({ model = true, readOnly = auth['read-only'] } = {}) => [readOnly, auth.fleet, model ? auth.model : ''];

function fullPrompts({ confirmFleet = null, pause = false } = {}) {
  const list = [PROMPT.fleet, PROMPT.capTest, PROMPT.readOnly, PROMPT.model, PROMPT.budget, PROMPT.minutes, PROMPT.gpu, PROMPT.fleetSize,
    PROMPT.minimumRunning, PROMPT.switchedOff, PROMPT.instancesReadOnly, PROMPT.secondAccount];
  if (confirmFleet) list.push(confirmPrompt(confirmFleet));
  if (pause) list.push(PROMPT.pause);
  return list;
}

function budgetFor(factor, { fleet = 3, minutes = 1, minimumRunning = false } = {}) {
  const p = mock.amounts();
  const units = fleet + 1 + (minimumRunning ? 1 : 0);
  const maximum = Math.ceil((units * (p.run + p.stop) * 2 * minutes) / 60);
  return mock.fmt6(Math.ceil(maximum * factor));
}

function expectedGates({ minimumRunning = false, optional = true } = {}) {
  return ['holds', 'live-instance cap', 'stock', 'fleet key cap', 'limit-test key spending limit',
    ...(minimumRunning ? ['limit-test key look-ahead', 'limit-test key live rows'] : []),
    'scope read-only key', ...(optional ? ['scope instances-read-only key', 'scope second-account key'] : []), 'budget'];
}

function fullOrder({ optional = true, stopAfter = null } = {}) {
  const ids = ['A1', 'A2', 'A3', 'A4', ...(optional ? ['E5'] : []), 'E3', 'B1', 'E1', 'B2', 'B3', 'B4', ...(optional ? ['E6', 'E7'] : []),
    'B5', 'B6', 'E2', 'C-RUNWAY', 'C-STOP', 'C2', 'C3', 'B7', 'D1', 'D2'];
  const cut = stopAfter ? ids.slice(0, ids.indexOf(stopAfter) + 1) : ids;
  return [...cut, 'E4'].join(',');
}

function walkKeys(node, visit, at = '') {
  if (Array.isArray(node)) {
    node.forEach((item, i) => walkKeys(item, visit, `${at}[${i}]`));
    return;
  }
  if (!isObject(node)) return;
  for (const [k, v] of Object.entries(node)) {
    visit(k, v, `${at}.${k}`);
    walkKeys(v, visit, `${at}.${k}`);
  }
}

function runFiles(outDir) {
  return { full: path.join(outDir, `private-${TAG}.json`), pub: path.join(outDir, `public-${TAG}.json`) };
}

function loadJson(file) {
  if (!isFile(file)) return { exists: false, text: '', doc: null };
  const text = readText(file);
  try {
    return { exists: true, text, doc: JSON.parse(text) };
  } catch {
    return { exists: true, text, doc: null };
  }
}

function privateShape(doc, L, mode) {
  const m = doc?.meta || {};
  check(`${L}: private meta: tool compute-api-test 1.0.0, mode ${mode}, run tag ${TAG}`, m.tool === 'compute-api-test' && m.version === '1.0.0' && m.mode === mode && m.run_tag === TAG, JSON.stringify({ tool: m.tool, version: m.version, mode: m.mode, tag: m.run_tag }));
  check(`${L}: private meta has none of the removed keys`, REMOVED_META.every((k) => !(k in m)) && !('api_spec_version' in (m.environment || {})), REMOVED_META.filter((k) => k in m).join(', '));
  check(`${L}: private script_sha256 is the hash of the script and its lib files`, m.script_sha256 === toolHash());
  const list = Array.isArray(doc?.scenarios) ? doc.scenarios : [];
  const badShape = list.filter((s) => !SCENARIO_FIELDS.every((f) => f in s));
  check(`${L}: every private scenario has name, status, expected, observed, notes, ms, request_ids, request_ids_not_stored`, badShape.length === 0, badShape.map((s) => s.name).join(', '));
  const badStatus = list.filter((s) => !STATUSES.has(s.status));
  check(`${L}: every status is PASS, FAIL, INCONCLUSIVE or SKIPPED`, badStatus.length === 0, badStatus.map((s) => `${s.name}=${s.status}`).join(', '));
  const badName = list.filter((s) => NAMES[String(s.name).split(' ')[0]] !== s.name);
  check(`${L}: every scenario name is the contract's name for its id`, badName.length === 0, badName.map((s) => s.name).join(', '));
  check(`${L}: every scenario has expected text`, list.every((s) => typeof s.expected === 'string' && s.expected.length > 10));
  const sum = doc?.summary || {};
  const count = (st) => list.filter((s) => s.status === st).length;
  check(`${L}: private summary counts the scenarios, SKIPPED included`, sum.scenarios === list.length && sum.pass === count('PASS') && sum.fail === count('FAIL') && sum.inconclusive === count('INCONCLUSIVE') && sum.skipped === count('SKIPPED'), JSON.stringify(sum));
}

function publicShape(pub, priv, L, mode, base) {
  check(`${L}: public top-level keys are ${PUBLIC_TOP.join(', ')}`, isObject(pub) && Object.keys(pub).join(',') === PUBLIC_TOP.join(','), Object.keys(pub || {}).join(','));
  check(`${L}: public format, tool name, version and script hash`, String(pub?.format).startsWith('compute-api-test.public/') && pub?.tool?.name === 'compute-api-test' && pub?.tool?.version === '1.0.0' && pub?.tool?.script_sha256 === toolHash(), JSON.stringify(pub?.tool));
  const bases = [base, String(base).replace('127.0.0.1', 'x.x.x.x')];
  check(`${L}: public run: tag, mode ${mode}, api_base`, pub?.run?.tag === TAG && pub?.run?.mode === mode && bases.includes(pub?.run?.api_base),JSON.stringify({ tag: pub?.run?.tag, mode: pub?.run?.mode, base: pub?.run?.api_base }));
  const pg = (pub?.preflight?.gates || []).map((g) => `${g.gate}=${g.passed}`).join('|');
  const vg = gatesOf(priv).map((g) => `${g.gate}=${g.ok}`).join('|');
  check(`${L}: public gates mirror the private gates (name and passed)`, pg === vg, `${pg} vs ${vg}`);
  const ps = (pub?.scenarios || []).map((s) => `${s.id}|${s.name}|${s.status}|${s.skip_reason ?? ''}`).join(';');
  const vs = (priv?.scenarios || []).map((s) => `${String(s.name).split(' ')[0]}|${s.name}|${s.status}|${s.skip_reason ?? ''}`).join(';');
  check(`${L}: public scenarios mirror the private ones (id, name, status, skip_reason)`, ps === vs, `${ps} vs ${vs}`);
  check(`${L}: every public scenario has a pass_rule and a whole-ms duration`, (pub?.scenarios || []).every((s) => typeof s.pass_rule === 'string' && s.pass_rule.length > 10 && isInt(s.duration_ms)));
  const a = pub?.summary || {};
  const b = priv?.summary || {};
  check(`${L}: public summary equals the private counts`, ['scenarios', 'pass', 'fail', 'inconclusive', 'skipped'].every((k) => a[k] === b[k]), `${JSON.stringify(a)} vs ${JSON.stringify(b)}`);
}

function provenance(r, files, L, mode, extraAmounts) {
  const served = [...new Set([...mock.servedAmounts(), ...extraAmounts])];
  const stdout = r.objects.join('\n');
  const leaks = served.filter((s) => files.pubText.includes(s) || stdout.includes(s));
  check(`${L}: no amount the mock served (${served.length}) appears in the public file or the success stream`, leaks.length === 0, leaks.slice(0, 5).join(', '));
  const drawn = Object.values(mock.amounts()).map((micro) => micro / 1e6);
  const numbers = [];
  walkKeys(files.pubDoc, (k, v) => { if (typeof v === 'number') numbers.push(v); });
  check(`${L}: no drawn amount appears as a number in the public file`, numbers.every((n) => !drawn.includes(n)));
  const moneyNames = [];
  walkKeys(files.pubDoc, (k, v, at) => { if (MONEY_NAME.test(k)) moneyNames.push(at); });
  check(`${L}: no public key name matches the money pattern`, moneyNames.length === 0, [...new Set(moneyNames.map((p) => p.replace(/\[\d+\]/g, '[]')))].join(', '));
  check(`${L}: no number with 5 or more decimals in the public file`, !FIVE_DECIMALS.test(files.pubText), (files.pubText.match(FIVE_DECIMALS) || [])[0]);
  const consoleText = r.consoleLines.join('\n');
  const balances = mock.servedBalances().filter((b) => consoleText.includes(b) || files.pubText.includes(b));
  check(`${L}: the balance is not on the console nor in the public file`, balances.length === 0, balances.join(', '));
  if (mode !== 'free' && files.gatesRan) check(`${L}: the private file holds amounts the mock served (the public writer removed them)`, served.some((s) => files.fullText.includes(s)));
}

function textScans(r, files, L) {
  const stdout = r.objects.join('\n');
  const consoleText = r.consoleLines.join('\n');
  const all = [stdout, consoleText, files.pubText, files.fullText].join('\n');
  check(`${L}: no partner name in any output`, !PARTNER.test(all));
  check(`${L}: no banned word in any output`, !WORDS.test(all), (all.match(WORDS) || [])[0]);
  const tails = Object.values(auth).flatMap((a) => [a, a.slice(-8), a.slice(-6)]);
  check(`${L}: no key or key tail in any output`, tails.every((t) => !all.includes(t)));
  check(`${L}: no credential value in any output`, !all.includes(mock.credential()));
  const outsidePause = [stdout, files.pubText, files.fullText, ...r.consoleLines.filter((l) => !PAUSE_LINE.test(l))].join('\n');
  check(`${L}: no e-mail address in any output outside the manual-step lines`, !EMAIL.test(outsidePause), (outsidePause.match(EMAIL) || [])[0]);
  check(`${L}: the instance address is in neither file nor the success stream`, ![stdout, files.pubText, files.fullText].some((t) => t.includes(mock.INSTANCE_HOST)));
  const hostLines = r.consoleLines.filter((l) => l.includes(mock.INSTANCE_HOST));
  check(`${L}: the instance address is on the console only in the manual-step lines`, hostLines.every((l) => PAUSE_LINE.test(l)), hostLines.find((l) => !PAUSE_LINE.test(l)));
}

function common(r, L, { mode, extraAmounts = [], expectPrompts = null, base }) {
  const paths = runFiles(r.outDir);
  const full = loadJson(paths.full);
  const pub = loadJson(paths.pub);
  const warning = `The private file ${paths.full} contains amounts from your account. Do not publish it.`;
  check(`${L}: the first console line is the private-file warning`, sameText(r.consoleLines[0], warning), r.consoleLines[0]);
  check(`${L}: the last console line repeats the warning`, sameText(r.consoleLines.at(-1), warning), r.consoleLines.at(-1));
  check(`${L}: a console line names the public file`, r.consoleLines.some((l) => sameText(l, `Public file: ${paths.pub}`)));
  check(`${L}: private-${TAG}.json and public-${TAG}.json exist in -OutDir`, full.exists && pub.exists, `${full.exists} ${pub.exists}`);
  check(`${L}: the success stream holds exactly one object`, r.objects.length === 1, `got ${r.objects.length}`);
  check(`${L}: the success stream is the public file's text`, r.objects.length === 1 && r.objects[0] === pub.text);
  check(`${L}: both files parse as JSON objects`, isObject(full.doc) && isObject(pub.doc));
  if (expectPrompts) {
    const got = prompts(r);
    check(`${L}: the prompts are the contract's, in order (${expectPrompts.length})`, got.join('\n') === expectPrompts.join('\n'), got.join(' / '));
  }
  privateShape(full.doc, L, mode);
  publicShape(pub.doc, full.doc, L, mode, base);
  const files = { pubText: pub.text, pubDoc: pub.doc, fullText: full.text, gatesRan: gatesOf(full.doc).length > 0 };
  provenance(r, files, L, mode, extraAmounts);
  textScans(r, files, L);
  return { priv: full.doc, pub: pub.doc };
}

function namesAndKeysSent(L) {
  const st = mock.getState();
  const made = st.instances.filter((i) => i.name !== mock.DECOY_NAME);
  const nameRe = new RegExp(`^cat-${TAG}-(f\\d+|f1x|c1|c2|cr)$`);
  check(`${L}: every instance created is named cat-${TAG}-<suffix>`, made.every((i) => nameRe.test(i.name)), made.map((i) => i.name).join(', '));
  const idems = createPosts(st).map((e) => e.idem).filter((k) => k != null && k !== 'bad key!');
  check(`${L}: every Idempotency-Key sent starts with "cat-"`, idems.length > 0 && idems.every((k) => k.startsWith('cat-')), idems.filter((k) => !k.startsWith('cat-')).join(', '));
}

function stoppedAtGates(r, d, L, failedGates) {
  const st = mock.getState();
  const m = d.priv?.meta || {};
  check(`${L}: exit 3`, r.exit === 3, `exit ${r.exit}; ${tail(r)}`);
  check(`${L}: stopped before YES, no scenario`, m.past_yes === false && Array.isArray(d.priv?.scenarios) && d.priv.scenarios.length === 0);
  const reason = String(m.stop_reason ?? '');
  check(`${L}: stop_reason starts "a pre-flight gate failed:"`, reason.startsWith('a pre-flight gate failed:'), reason);
  for (const g of failedGates) {
    check(`${L}: gate "${g}" failed in the private file`, gateOf(d.priv, g)?.ok === false, JSON.stringify(gateOf(d.priv, g) ?? null));
    check(`${L}: stop_reason names "${g}"`, reason.includes(`${g} (`), reason);
    check(`${L}: "${g}" printed as failed`, gateWord(r, g) === 'failed', gateLine(r, g) || 'no line');
  }
  check(`${L}: console has the "Pre-flight gates" line`, r.consoleLines.some((l) => l.startsWith('Pre-flight gates')));
  check(`${L}: console says "Stopped before any create:"`, r.consoleLines.some((l) => l.startsWith('Stopped before any create: ')));
  check(`${L}: every create request is a scope probe`, createPosts(st).every((e) => PROBE_ROLES.includes(e.role)), JSON.stringify(createPosts(st)));
  check(`${L}: no instance created`, onlyDecoy(st), st.instances.map((i) => i.name).join(', '));
  return st;
}

function gatesAllPass(r, d, L, want, notProven = ['stock']) {
  check(`${L}: gates are exactly ${want.join(', ')}`, gatesOf(d.priv).map((g) => g.gate).join('|') === want.join('|'), gatesOf(d.priv).map((g) => g.gate).join(', '));
  check(`${L}: every gate printed on the console`, want.every((g) => gateLine(r, g)), want.filter((g) => !gateLine(r, g)).join(', '));
  check(`${L}: every gate passed except ${notProven.join(' and ')} (not proven)`, gatesOf(d.priv).every((g) => (notProven.includes(g.gate) ? g.ok === null : g.ok === true)), JSON.stringify(gatesOf(d.priv).filter((g) => g.ok !== true).map((g) => [g.gate, g.ok])));
  check(`${L}: ${notProven.join(' and ')} printed "not proven"`, notProven.every((g) => gateWord(r, g) === 'not proven'));
}

function perEndpointOk(blk) {
  const pe = blk?.per_endpoint;
  if (!isObject(pe)) return false;
  if (!EP_NAMES.every((k) => isObject(pe[k]) && LAT_FIELDS.every((f) => f in pe[k]) && isInt(pe[k].samples))) return false;
  return EP_NAMES.reduce((a, k) => a + pe[k].samples, 0) === blk.samples;
}

function a1Shape(L, a1, pubA1, { role, levels = true }) {
  const o = a1?.observed || {};
  check(`${L}: A1 observed.key is the ${role} role, public key_role too`, o.key === role && pubA1?.observed?.key_role === role, `${o.key} / ${pubA1?.observed?.key_role}`);
  check(`${L}: A1 paced_waits_ms has paced_waits whole numbers`, Array.isArray(o.paced_waits_ms) && isInt(o.paced_waits) && o.paced_waits_ms.length === o.paced_waits && o.paced_waits_ms.every((x) => isInt(x) && x >= 0), JSON.stringify({ n: o.paced_waits, ms: o.paced_waits_ms }));
  check(`${L}: A1 counters are whole numbers and rate_headers_seen is a bool`, isInt(o.pace_probes) && isInt(o.rate_limited_429) && isInt(o.other_non_2xx) && isInt(o.pace_probe_429) && typeof o.rate_headers_seen === 'boolean');
  check(`${L}: A1 clock_offset_ms null or a whole number`, o.clock_offset_ms === null || isInt(o.clock_offset_ms), String(o.clock_offset_ms));
  const seq = o.sequential;
  check(`${L}: A1 sequential: 200 samples with per_endpoint`, seq?.samples === 200 && seq?.samples_ms?.length === 200 && perEndpointOk(seq), JSON.stringify({ samples: seq?.samples }));
  for (const lv of ['level_5', 'level_10']) {
    const b = o.concurrency?.[lv];
    if (levels) check(`${L}: A1 ${lv}: 60 samples with per_endpoint`, b?.sent === true && b?.samples === 60 && b?.samples_ms?.length === 60 && perEndpointOk(b), JSON.stringify({ samples: b?.samples, sent: b?.sent }));
    else check(`${L}: A1 ${lv} not sent, with a reason`, b?.sent === false && typeof b?.reason === 'string' && b.reason.length > 0, JSON.stringify(b ?? null).slice(0, 200));
  }
}

function fullRunChecks(r, d, L, { fleet = 3, optional = true, minimumRunning = false, stopAfter = null, pauseFleet = fleet }) {
  const st = mock.getState();
  const m = d.priv?.meta || {};
  check(`${L}: order ${fullOrder({ optional, stopAfter })}`, order(d.priv) === fullOrder({ optional, stopAfter }), order(d.priv));
  check(`${L}: meta past_yes true, fleet_size ${fleet}, minimum_running_minutes ${minimumRunning ? 1 : null}`, m.past_yes === true && m.fleet_size === fleet && m.minimum_running_minutes === (minimumRunning ? 1 : null), JSON.stringify({ past_yes: m.past_yes, fleet: m.fleet_size, min: m.minimum_running_minutes }));
  check(`${L}: public run.minimum_running_minutes and fleet_size`, d.pub?.run?.minimum_running_minutes === (minimumRunning ? 1 : null) && d.pub?.run?.fleet_size === fleet);
  const pauses = r.consoleLines.filter((l) => PAUSE_LINE.test(l)).map((l) => Number(PAUSE_LINE.exec(l)[1]));
  check(`${L}: one manual-step line per running fleet instance (#1 to #${pauseFleet}), with the instance address`, pauses.join(',') === Array.from({ length: pauseFleet }, (_, k) => k + 1).join(',') && r.consoleLines.filter((l) => PAUSE_LINE.test(l)).every((l) => l.includes(mock.INSTANCE_HOST)), pauses.join(','));
  namesAndKeysSent(L);
  check(`${L}: no instance of the run left live in the mock`, liveRun(st).length === 0, JSON.stringify(liveRun(st)));
  check(`${L}: the other instance of the account was left alone`, decoyRunning(st));
  const lists = scenarioOf(d.priv, 'E4')?.observed?.lists || {};
  check(`${L}: E4 lists are keyed by role (fleet, limit-test)`, Object.keys(lists).join(',') === 'fleet,limit-test' && Object.keys(pubScenarioOf(d.pub, 'E4')?.observed?.lists || {}).join(',') === 'fleet,limit-test', Object.keys(lists).join(','));
  if (!minimumRunning && fullOrder({ optional, stopAfter }).split(',').includes('C-RUNWAY')) {
    const cr = scenarioOf(d.priv, 'C-RUNWAY');
    check(`${L}: C-RUNWAY SKIPPED with skip_reason "${SKIP_REASON}"`, cr?.status === 'SKIPPED' && cr?.skip_reason === SKIP_REASON && pubScenarioOf(d.pub, 'C-RUNWAY')?.skip_reason === SKIP_REASON, brief(cr));
    check(`${L}: console prints "SKIPPED (${SKIP_REASON})" for C-RUNWAY`, r.consoleLines.includes(`-- ${NAMES['C-RUNWAY']}: SKIPPED (${SKIP_REASON})`));
  }
  if (!minimumRunning) {
    check(`${L}: no look-ahead gate without a minimum running time`, !gateOf(d.priv, 'limit-test key look-ahead') && !gateOf(d.priv, 'limit-test key live rows'));
  }
  return st;
}

function a1Mock429(st, lim) {
  const limit429 = (isInt(lim?.answers_429) ? lim.answers_429 : 0) + (Array.isArray(lim?.reads_after_reset) ? lim.reads_after_reset.filter((x) => x?.status === 429).length : 0);
  const lastQuote = st.log.map((e) => `${e.method} ${e.path}`).lastIndexOf('POST /v1/compute/quotes');
  return { outside: st.read429Sent - limit429, beforeLastQuote: st.log.slice(0, lastQuote + 1).filter((e) => e.status === 429).length };
}

function limitSent(L, lim) {
  check(`${L}: A1-LIMIT sent, limit_header 150, wave_size 15, send_cap 315`, lim?.sent === true && Number(lim?.limit_header) === 150 && lim?.wave_size === 15 && lim?.send_cap === 315, JSON.stringify({ sent: lim?.sent, l: lim?.limit_header, w: lim?.wave_size, c: lim?.send_cap }));
  check(`${L}: A1-LIMIT sends = 2xx + 429 + other, within the cap and a wave past the first non-2xx`,
    isInt(lim?.sends) && lim.sends === lim.answers_2xx + lim.answers_429 + lim.other_non_2xx && lim.sends <= lim.send_cap && (lim.first_429_at_send == null || lim.sends <= lim.first_429_at_send + lim.wave_size),
    JSON.stringify({ sends: lim?.sends, ok: lim?.answers_2xx, n429: lim?.answers_429, other: lim?.other_non_2xx, first: lim?.first_429_at_send }));
  check(`${L}: A1-LIMIT remaining_at_start a number, reads_after_reset {wait_ms, status}`, Number.isFinite(Number(lim?.remaining_at_start)) && Array.isArray(lim?.reads_after_reset) && lim.reads_after_reset.every((x) => isInt(x?.wait_ms) && isInt(x?.status)));
}

const FREE_ORDER = 'A1,A2,A3,A4,E3,A1-LIMIT';

function freeRunChecks(r, d, L, { model = true, completed = true } = {}) {
  const st = mock.getState();
  const m = d.priv?.meta || {};
  const allowed = new Set(['read-only', 'fleet', '-', ...(model ? ['model'] : [])]);
  const roles = [...new Set(st.log.map((e) => e.role))];
  check(`${L}: requests only with the read-only, fleet${model ? ', model' : ''} keys or none`, roles.every((x) => allowed.has(x)), roles.join(', '));
  const modelCalls = st.log.filter((e) => e.role === 'model');
  if (model && completed) check(`${L}: the model key is sent once, to GET /v1/compute/limits (403)`, modelCalls.length === 1 && modelCalls[0].path === '/v1/compute/limits' && modelCalls[0].status === 403, JSON.stringify(modelCalls));
  check(`${L}: no instance created`, onlyDecoy(st), st.instances.map((i) => i.name).join(', '));
  check(`${L}: every create request is refused (4xx)`, createPosts(st).every((e) => e.status >= 400 && e.status < 500), JSON.stringify(createPosts(st).filter((e) => e.status < 400 || e.status >= 500)));
  check(`${L}: every DELETE answers 404`, st.log.filter((e) => e.method === 'DELETE').every((e) => e.status === 404));
  const first = st.log.slice(0, 5).map((e) => `${e.role} ${e.method} ${e.path} ${e.status}`);
  const want = ['read-only GET /v1/compute/limits 200', 'read-only GET /v1/compute/gpu-types 200', 'read-only POST /v1/compute/quotes 200', 'fleet GET /v1/compute/limits 200', 'read-only POST /v1/compute/instances 403'];
  if (completed) check(`${L}: free pre-flight: limits, gpu-types, quote (read-only key), limits (fleet key), scope probe`, first.join('|') === want.join('|'), first.join(' | '));
  check(`${L}: the prompts are the free mode's three`, prompts(r).join('\n') === [PROMPT.readOnly, PROMPT.fleet, PROMPT.modelOptional].join('\n'), prompts(r).join(' / '));
  check(`${L}: console says nothing is created and there is no YES prompt`, r.consoleLines.includes('Free mode: reads and refused requests only. Nothing is created, and there is no YES prompt.'));
  check(`${L}: meta: mode free, fleet_size null, past_yes false, minimum_running_minutes null`, m.mode === 'free' && m.fleet_size === null && m.past_yes === false && m.minimum_running_minutes === null);
  check(`${L}: cleanup_verified null (nothing created)`, d.priv?.cleanup_verified === null && d.priv?.summary?.cleanup_verified === null && d.pub?.run?.cleanup_verified === null);
  if (!completed) return st;
  const pf = m.preflight || {};
  check(`${L}: meta.preflight: mode free, instances_to_create 0, gpu "NVIDIA L40S", quote 200`, pf.mode === 'free' && pf.instances_to_create === 0 && pf.gpu_type_id === 'NVIDIA L40S' && pf.quote_status === 200, JSON.stringify(pf).slice(0, 300));
  check(`${L}: the only gate is "scope read-only key", passed`, gatesOf(d.priv).map((g) => `${g.gate}=${g.ok}`).join('|') === 'scope read-only key=true');
  check(`${L}: meta.completed true, order ${FREE_ORDER}`, m.completed === true && order(d.priv) === FREE_ORDER, `${m.completed} ${order(d.priv)}`);
  check(`${L}: E3 and A2 sent with the fleet key`, st.log.filter((e) => e.method === 'DELETE').every((e) => e.role === 'fleet'));
  return st;
}

function a4Checks(L, d, { model = true }) {
  const cases = scenarioOf(d.priv, 'A4')?.observed?.cases || [];
  const pubCases = pubScenarioOf(d.pub, 'A4')?.observed?.cases || [];
  const modelCase = cases.find((c) => c?.case === 'model key on a compute route');
  const onModel = cases.find((c) => c?.case === 'compute key on a model route');
  const ro = cases.find((c) => c?.case === 'read-only key creating an instance');
  check(`${L}: A4 PASS`, scenarioOf(d.priv, 'A4')?.status === 'PASS', brief(scenarioOf(d.priv, 'A4')));
  check(`${L}: A4 compute key on a model route: 401 invalid_api_key, the origin header recorded only`, onModel?.status === 401 && onModel?.code === 'invalid_api_key' && onModel?.access_control_allow_origin_absent === false && onModel?.acao_judged === false, JSON.stringify(onModel ?? null));
  check(`${L}: A4 read-only case reuses the pre-flight probe (403)`, ro?.from_preflight_probe === true && ro?.status === 403 && ro?.code === 'compute_scope_insufficient', JSON.stringify(ro ?? null));
  if (model) {
    check(`${L}: A4 runs all 6 cases, none skipped`, cases.length === 6 && cases.every((c) => c.skipped === false) && scenarioOf(d.priv, 'A4')?.observed?.refused_as_documented === '6/6', JSON.stringify(scenarioOf(d.priv, 'A4')?.observed?.refused_as_documented));
    check(`${L}: A4 model key on a compute route: 403 compute_key_required`, modelCase?.status === 403 && modelCase?.code === 'compute_key_required' && modelCase?.as_expected === true, JSON.stringify(modelCase ?? null));
  } else {
    check(`${L}: A4 model-key case skipped: skipped true, as_expected null`, modelCase?.skipped === true && modelCase?.as_expected === null && modelCase?.status === null, JSON.stringify(modelCase ?? null));
    check(`${L}: A4 public case carries skipped true`, pubCases.find((c) => c?.case === 'model key on a compute route')?.skipped === true);
    check(`${L}: A4 counts 5 of 5 cases that ran`, scenarioOf(d.priv, 'A4')?.observed?.refused_as_documented === '5/5', scenarioOf(d.priv, 'A4')?.observed?.refused_as_documented);
    check(`${L}: A4 notes that the model-key case is skipped`, /model key was not given/.test(notesOf(scenarioOf(d.priv, 'A4'))));
  }
}

function d2MatchesLedger(L, d, st) {
  const d2 = scenarioOf(d.priv, 'D2')?.observed;
  check(`${L}: D2 usage and balance differences are 0.000000`, d2?.usage_minus_charges_dzd === '0.000000' && d2?.balance_minus_charges_dzd === '0.000000' && d2?.balance_label === 'matches', JSON.stringify(d2 ?? null).slice(0, 300));
  check(`${L}: D2 sum equals the mock's ledger to the millionth`, d2?.sum_of_all_charges_dzd === mock.fmt6(st.linesMicroSum), `${d2?.sum_of_all_charges_dzd} vs ${mock.fmt6(st.linesMicroSum)}`);
  const pd2 = pubScenarioOf(d.pub, 'D2')?.observed;
  check(`${L}: public D2: three_way_match true from booleans only`, pd2?.three_way_match === true && pd2?.usage_total_matches_charges === true && pd2?.account_change_matches_charges === true, JSON.stringify(pd2 ?? null).slice(0, 300));
}

function allPass(L, d, ids) {
  for (const id of ids) {
    const s = scenarioOf(d.priv, id);
    check(`${L}: ${id} PASS`, s?.status === 'PASS', brief(s));
  }
}

function staticScan() {
  const L = 'static scan';
  const textExt = new Set(['.ps1', '.psd1', '.mjs', '.md', '.py', '.json', '.jsonl', '.cff', '']);
  const files = readdirSync(ROOT, { recursive: true }).map((f) => path.join(ROOT, String(f))).filter((f) => isFile(f) && textExt.has(path.extname(f)));
  check(`${L}: repo files found`, files.length > 10, String(files.length));
  for (const f of files) {
    const text = readText(f);
    const rel = path.relative(ROOT, f).replaceAll('\\', '/');
    check(`${L}: ${rel}: no partner name`, !PARTNER.test(text));
    check(`${L}: ${rel}: no banned word`, !WORDS.test(text), (text.match(WORDS) || [])[0]);
    if (rel.endsWith('.mjs')) check(`${L}: ${rel}: no comment line`, !/^\s*(\/\/|\/\*)/m.test(text), (text.match(/^\s*(\/\/|\/\*).*$/m) || [])[0]);
    if (rel.endsWith('.ps1') || rel.endsWith('.psd1')) check(`${L}: ${rel}: no comment line other than #Requires`, !/^\s*(#(?!Requires -Version)|<#)/m.test(text), (text.match(/^\s*(#(?!Requires -Version)|<#).*$/m) || [])[0]);
  }
  const code = [SCRIPT, ...readdirSync(path.join(ROOT, 'lib')).map((f) => path.join(ROOT, 'lib', f))].map((f) => readText(f)).join('\n');
  check(`${L}: the success stream is written in exactly one place`, (code.match(/Write-Output /g) || []).length === 1);
  check(`${L}: no TryGetProperty call`, !/\.TryGetProperty\(/.test(code));
  check(`${L}: no [decimal] cast of a number literal`, !/\[decimal\]\s*["'][-+0-9.]/.test(code));
}

async function benchShape(ctx) {
  const L = 'bench.py';
  const args = ['-I', BENCH, '--instance', '2', '--run-tag', TAG];
  let r = await runProcess('python', args, ctx.deadline - Date.now());
  if (r.code === -1) r = await runProcess('python3', args, ctx.deadline - Date.now());
  const lines = r.out.split(/\r?\n/).filter((l) => l.trim() !== '');
  if (r.code === -1 || lines.length === 0) {
    console.log(`  skipped: python did not run bench.py (${(r.err || '').trim().slice(0, 120)})`);
    return;
  }
  check(`${L}: prints exactly one line`, lines.length === 1, `got ${lines.length}`);
  let j = null;
  try {
    j = JSON.parse(lines[0]);
  } catch {
    j = null;
  }
  check(`${L}: the line is one JSON object`, isObject(j));
  if (!j) return;
  check(`${L}: the line carries run_tag and instance`, j.run_tag === TAG && j.instance === 2);
  check(`${L}: the line has ok true or false and t3`, typeof j.ok === 'boolean' && isInt(j.t3_bench_started_ms));
  console.log(`  (on this computer: ok=${j.ok}, cuda_available=${j.cuda_available})`);
}

const CASES = [
  { name: 'static scan', limitMs: SHORT_LIMIT_MS, mock: false, run: async () => staticScan() },
  { name: 'bench.py shape', limitMs: SHORT_LIMIT_MS, mock: false, run: benchShape },
  {
    name: 'case 01: bad parameters are refused before anything is sent',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      const variants = [
        ['mode not known', { mode: 'bogus' }],
        ['run tag not lower-case hex', { runTag: 'ABCDEF12' }],
        ['http to a non-loopback address', { apiBase: 'http://api.example.invalid' }],
        ['the hidden stop setting with a non-loopback address', { apiBase: OFFLINE_HOST, stopAfter: 'A1' }],
      ];
      for (const [what, opts] of variants) {
        mock.reset();
        const r = await runScript(ctx, { ...opts, outName: what.replace(/[^a-z0-9]+/gi, '-') });
        const L = `${ctx.label} (${what})`;
        const paths = runFiles(r.outDir);
        check(`${L}: exit 2`, r.exit === 2, `exit ${r.exit}; ${tail(r, 4)}`);
        check(`${L}: no object on the success stream`, r.objects.length === 0, `got ${r.objects.length}`);
        check(`${L}: the console says nothing was sent`, r.consoleLines.some((l) => l.endsWith('Nothing was sent.')), tail(r, 4));
        check(`${L}: the mock received nothing`, mock.getState().log.length === 0);
        check(`${L}: no result file written`, !isFile(paths.full) && !isFile(paths.pub));
      }
    },
  },
  {
    name: 'case 02: full mode, budget below the maximum',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset();
      const budget = budgetFor(0.5);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget }) });
      const d = common(r, ctx.label, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      stoppedAtGates(r, d, ctx.label, ['budget']);
      check(`${ctx.label}: no create with the fleet or limit-test key`, !createPosts(mock.getState()).some((e) => ['fleet', 'limit-test'].includes(e.role)));
      check(`${ctx.label}: public gate "budget" passed false`, (d.pub?.preflight?.gates || []).find((g) => g.gate === 'budget')?.passed === false);
    },
  },
  {
    name: 'case 03: full mode, the GPU text matches two types',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset();
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget, gpu: 'L4' }) });
      const d = common(r, ctx.label, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      check(`${ctx.label}: exit 3`, r.exit === 3, `exit ${r.exit}`);
      check(`${ctx.label}: stop reason counts 2 matches`, /2 offered GPU types match/.test(d.priv?.meta?.stop_reason || ''), d.priv?.meta?.stop_reason);
      check(`${ctx.label}: no scenario, nothing created`, (d.priv?.scenarios || []).length === 0 && onlyDecoy(mock.getState()));
    },
  },
  {
    name: 'case 04: full mode, every optional key, no minimum running time, delete served before stop',
    limitMs: FULL_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ e2Delay: 'delete' });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget }), manual: fixture('manual-gpu-good.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      const st = fullRunChecks(r, d, L, {});
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      gatesAllPass(r, d, L, expectedGates());
      allPass(L, d, ['A1', 'A2', 'A3', 'A4', 'E5', 'E3', 'B1', 'E1', 'B2', 'B3', 'B4', 'E6', 'E7', 'B5', 'B6', 'E2', 'C-STOP', 'C2', 'C3', 'B7', 'D1', 'D2', 'E4']);
      check(`${L}: summary: completed, cleanup verified, 0 FAIL, 1 SKIPPED`, d.priv?.summary?.completed === true && d.priv?.summary?.cleanup_verified === true && d.priv?.summary?.fail === 0 && d.priv?.summary?.skipped === 1 && d.pub?.summary?.skipped === 1);
      const a1 = scenarioOf(d.priv, 'A1');
      a1Shape(L, a1, pubScenarioOf(d.pub, 'A1'), { role: 'fleet' });
      check(`${L}: A1 rate headers seen, no 429, a paced wait`, a1?.observed?.rate_headers_seen === true && a1?.observed?.rate_limited_429 === 0 && a1?.observed?.other_non_2xx === 0 && a1?.observed?.paced_waits >= 1);
      check(`${L}: no A1-LIMIT outside free mode`, !scenarioOf(d.priv, 'A1-LIMIT'));
      a4Checks(L, d, { model: true });
      const e1 = scenarioOf(d.priv, 'E1')?.observed;
      check(`${L}: E1 first answer lost, retry replayed, charges check PASS`, e1?.first_send?.answered === false && e1?.final?.idempotent_replayed === true && e1?.charges_check_status === 'PASS', JSON.stringify(e1 ?? null).slice(0, 300));
      const e2 = scenarioOf(d.priv, 'E2')?.observed;
      check(`${L}: E2 stop answered 200, stop_answered_503 false`, e2?.answers?.stop?.status === 200 && e2?.stop_answered_503 === false, JSON.stringify(e2?.answers ?? null));
      const capStop = st.cap['limit-test'];
      check(`${L}: the mock pushed the limit-test stop at the tick that saw the cap`, !!capStop && capStop.stopPushedTick === capStop.reachedTick, JSON.stringify(capStop ?? null));
      const b3 = scenarioOf(d.priv, 'B3')?.observed?.instances || {};
      check(`${L}: B3 rows #1-#3 carry T0-T5, the clock check and the GPU match`, ['#1', '#2', '#3'].every((k) => b3[k]?.epoch_ms?.t5_first_compute > 0 && typeof b3[k]?.clocks_consistent === 'boolean' && b3[k]?.matches_gpu_type === true && Array.isArray(b3[k]?.match_tokens?.device)));
      check(`${L}: B4 3 instances tested, spread recorded`, scenarioOf(d.priv, 'B4')?.observed?.instances_tested === 3 && typeof scenarioOf(d.priv, 'B4')?.observed?.spread_between_the_instances_tested?.tflops_median_percent === 'number');
      const x = scenarioOf(d.priv, 'E7')?.observed?.by_id || {};
      check(`${L}: E7 get, stop, delete, charges answer as for an unknown id`, ['get', 'stop', 'delete', 'charges'].every((k) => x[k]?.same_answer === true), JSON.stringify(x).slice(0, 300));
      check(`${L}: E7 stop and delete refused 403 (second-account key is read only)`, ['stop', 'delete'].every((k) => x[k]?.instance_1?.status === 403 && x[k]?.instance_1?.code === 'compute_scope_insufficient'));
      d2MatchesLedger(L, d, st);
      const rows = d1Rows(d.priv);
      const want = [...fleetNames(3), `cat-${TAG}-c1`];
      check(`${L}: D1 one private row per instance, keyed by name`, rows.map(([k]) => k).sort().join(',') === want.sort().join(','), rows.map(([k]) => k).join(', '));
      check(`${L}: D1 rows: 6-decimal sums, basis seconds, settled`, rows.length === 4 && rows.every(([, v]) => /^\d+\.\d{6}$/.test(v.sum_of_charges_dzd) && v.basis === 'seconds' && v.settled === true), JSON.stringify(rows.map(([k, v]) => [k, v.basis, v.settled])));
      check(`${L}: public D1 keyed by role`, Object.keys(pubScenarioOf(d.pub, 'D1')?.observed || {}).sort().join(',') === 'fleet-1,fleet-2,fleet-3,limit-test-1', Object.keys(pubScenarioOf(d.pub, 'D1')?.observed || {}).join(','));
      check(`${L}: one instance for #1 in the mock`, runInstances(st).filter((i) => i.name === `cat-${TAG}-f1`).length === 1);
      const mg = d.priv?.meta?.manual_gpu_step;
      check(`${L}: manual file found through -ManualFile, 3 valid lines, pause allowance recorded`, mg?.found === true && mg?.valid_lines === 3 && mg?.file === 'manual-gpu-good.jsonl' && mg?.pause?.allowance_ms > 0 && mg?.pause?.overran === false, JSON.stringify(mg ?? null).slice(0, 300));
      check(`${L}: environment device from the manual line, no api_spec_version`, d.priv?.meta?.environment?.device === 'NVIDIA L40S' && d.pub?.run?.device === 'NVIDIA L40S');
    },
  },
  {
    name: 'case 05: full mode, no optional key, bad manual lines, stop served before delete, stop after E2',
    limitMs: FULL_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ e2Delay: 'stop' });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget, optional: false }), stopAfter: 'E2', manual: fixture('manual-gpu-bad.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      fullRunChecks(r, d, L, { optional: false, stopAfter: 'E2' });
      check(`${L}: exit 1 (not completed)`, r.exit === 1, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: stop_reason "stopped after E2", completed false`, d.priv?.meta?.stop_reason === 'stopped after E2' && d.priv?.meta?.completed === false, d.priv?.meta?.stop_reason);
      check(`${L}: no scope gate for the keys not given`, !gateOf(d.priv, 'scope instances-read-only key') && !gateOf(d.priv, 'scope second-account key') && gateOf(d.priv, 'scope read-only key')?.ok === true);
      for (const [id, role] of [['E5', 'switched-off'], ['E6', 'instances-read-only'], ['E7', 'second-account']]) {
        check(`${L}: ${id} not in the files; console says it was not run`, !scenarioOf(d.priv, id) && !pubScenarioOf(d.pub, id) && r.consoleLines.includes(`-- ${NAMES[id]}: not run (the ${role} key was not given)`));
      }
      check(`${L}: B3 and B4 INCONCLUSIVE`, scenarioOf(d.priv, 'B3')?.status === 'INCONCLUSIVE' && scenarioOf(d.priv, 'B4')?.status === 'INCONCLUSIVE');
      check(`${L}: the 2 bad lines are listed, privately and publicly`, d.priv?.meta?.manual_gpu_step?.lines_not_valid?.length === 2 && pubScenarioOf(d.pub, 'B3')?.observed?.manual_file?.not_valid?.length === 2);
      const e2 = scenarioOf(d.priv, 'E2');
      check(`${L}: E2 stop answered 409 invalid_instance_state, not 503`, e2?.observed?.answers?.stop?.status === 409 && e2?.observed?.answers?.stop?.code === 'invalid_instance_state' && e2?.observed?.stop_answered_503 === false, JSON.stringify(e2?.observed?.answers ?? null));
      check(`${L}: E2 delete 200, ended, none left live`, e2?.observed?.answers?.delete?.status === 200 && ['terminating', 'terminated'].includes(e2?.observed?.final_status) && e2?.observed?.instances_of_2_left_live === 0);
      check(`${L}: E2 charges check not run, so not PASS`, !!e2 && e2.status !== 'PASS' && /not run/.test(e2.observed?.charges_check_status || ''), brief(e2));
      check(`${L}: cleanup verified`, d.priv?.cleanup_verified === true && d.pub?.run?.cleanup_verified === true);
    },
  },
  {
    name: 'case 06: full mode, an instance ignores deletes, the name list leaks another instance, no manual file, stop after B3',
    limitMs: FULL_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ stuckSuffix: '-f3', leakDecoy: true });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget }), stopAfter: 'B3', manual: fixture('manual-gpu-missing.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      const st = mock.getState();
      check(`${L}: order ${fullOrder({ stopAfter: 'B3' })}`, order(d.priv) === fullOrder({ stopAfter: 'B3' }), order(d.priv));
      check(`${L}: exit 4 (cleanup not verified)`, r.exit === 4, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: cleanup_verified false and E4 FAIL`, d.priv?.cleanup_verified === false && scenarioOf(d.priv, 'E4')?.status === 'FAIL' && d.pub?.run?.cleanup_verified === false);
      check(`${L}: a "Not ended:" line on the console`, r.consoleLines.some((l) => l.startsWith('Not ended: ')));
      const b3 = scenarioOf(d.priv, 'B3');
      check(`${L}: B3 INCONCLUSIVE (file not found)`, b3?.status === 'INCONCLUSIVE' && /not found/.test(notesOf(b3)), brief(b3));
      check(`${L}: the other instance was left alone`, (d.priv?.cleanup || []).some((c) => /left alone/.test(c?.action || '')) && decoyRunning(st));
      check(`${L}: only the stuck instance is left live`, liveRun(st).length === 1 && liveRun(st)[0].name.endsWith('-f3'), JSON.stringify(liveRun(st)));
      namesAndKeysSent(L);
    },
  },
  {
    name: 'case 07: preflight mode by default, every gate passes',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset();
      const budget = budgetFor(2);
      const r = await runScript(ctx, { answers: fullAnswers({ budget }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'preflight', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      const st = mock.getState();
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: past_yes false, no scenario, stop_reason "pre-flight only"`, d.priv?.meta?.past_yes === false && (d.priv?.scenarios || []).length === 0 && d.priv?.meta?.stop_reason === 'pre-flight only');
      check(`${L}: console says nothing was created`, r.consoleLines.includes('Pre-flight mode: every gate is printed above. Nothing was created.'));
      gatesAllPass(r, d, L, expectedGates());
      check(`${L}: instances_to_create 4`, d.priv?.meta?.preflight?.instances_to_create === 4);
      check(`${L}: 3 scope probes, each 403 compute_scope_insufficient`, createPosts(st).length === 3 && createPosts(st).every((e) => PROBE_ROLES.includes(e.role) && e.status === 403) && (d.priv?.meta?.preflight?.scope_probes || []).every((p) => p.status === 403 && p.read_only === true), JSON.stringify(createPosts(st)));
      check(`${L}: the only POSTs are quotes and the probes; no DELETE`, st.log.filter((e) => e.method !== 'GET').every((e) => e.method === 'POST' && (e.path === '/v1/compute/quotes' || e.path === '/v1/compute/instances')));
      check(`${L}: the limit-test key only reads its limits`, st.log.filter((e) => e.role === 'limit-test').every((e) => e.method === 'GET' && e.path === '/v1/compute/limits'));
      check(`${L}: the model key reads the balance once`, st.log.filter((e) => e.role === 'model').map((e) => `${e.method} ${e.path} ${e.status}`).join('|') === 'GET /v1/user/balance 200');
      check(`${L}: no instance created`, onlyDecoy(st));
      check(`${L}: public: no scenario, summary all 0`, (d.pub?.scenarios || []).length === 0 && d.pub?.summary?.scenarios === 0);
    },
  },
  {
    name: 'case 08: full mode, the balance covers the maximum but not every hold',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ balance: 'holdsShort' });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      const st = stoppedAtGates(r, d, L, ['holds']);
      const detail = gateOf(d.priv, 'holds')?.detail || '';
      check(`${L}: holds detail counts "(4 to create + 1 live)" and says no`, detail.includes('(4 to create + 1 live)') && /: no$/.test(detail), detail);
      const balances = mock.servedBalances();
      check(`${L}: no balance in the holds detail or the stop reason`, balances.every((b) => !detail.includes(b) && !String(d.priv?.meta?.stop_reason).includes(b)));
      check(`${L}: the other gates did not fail`, gatesOf(d.priv).filter((g) => g.gate !== 'holds').every((g) => g.ok !== false));
      check(`${L}: 3 probes answered 403`, createPosts(st).length === 3 && createPosts(st).every((e) => e.status === 403));
    },
  },
  {
    name: 'case 09: preflight mode, live-instance cap gate',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ maxLive: 4 });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'preflight', answers: fullAnswers({ budget }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'preflight', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      stoppedAtGates(r, d, L, ['live-instance cap']);
      check(`${L}: detail prints the numbers and the room`, /max_live_instances 4 - live_instances 1 = 3; 4 needed/.test(gateOf(d.priv, 'live-instance cap')?.detail || ''), gateOf(d.priv, 'live-instance cap')?.detail);
    },
  },
  {
    name: 'case 10: preflight mode, stock gate (availability unavailable)',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ availability: 'unavailable' });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'preflight', answers: fullAnswers({ budget }) });
      const d = common(r, ctx.label, { mode: 'preflight', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      stoppedAtGates(r, d, ctx.label, ['stock']);
    },
  },
  {
    name: 'case 11: preflight mode, the read-only and second-account keys can write',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ readOnlyWrite: true, secondAccountWrite: true });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'preflight', answers: fullAnswers({ budget }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'preflight', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      const st = stoppedAtGates(r, d, L, ['scope read-only key', 'scope second-account key']);
      const detail = gateOf(d.priv, 'scope read-only key')?.detail || '';
      check(`${L}: read-only detail names 400 validation_error and the hint`, detail.includes(HINT_READ_ONLY) && /400 validation_error/.test(detail), detail);
      check(`${L}: stop_reason holds the hint`, String(d.priv?.meta?.stop_reason).includes(HINT_READ_ONLY));
      check(`${L}: scope instances-read-only key still passed (403)`, gateOf(d.priv, 'scope instances-read-only key')?.ok === true);
      check(`${L}: the two writable probes answered 400 and created nothing`, createPosts(st).filter((e) => e.role === 'read-only' || e.role === 'second-account').every((e) => e.status === 400) && onlyDecoy(st));
    },
  },
  {
    name: 'case 12: full mode, charge lines in ms, terminated 15 s after the delete',
    limitMs: FULL_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ chargeMs: true, endDelayMs: 15_000 });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget }), manual: fixture('manual-gpu-good.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      const st = fullRunChecks(r, d, L, {});
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      allPass(L, d, ['A4', 'E5', 'E3', 'B1', 'E1', 'B2', 'B3', 'B4', 'E6', 'E7', 'B5', 'B6', 'E2', 'C-STOP', 'C2', 'C3', 'B7', 'D1', 'D2', 'E4']);
      for (const id of ['B1', 'E1', 'E2']) check(`${L}: ${id} charges_check PASS`, scenarioOf(d.priv, id)?.observed?.charges_check_status === 'PASS', JSON.stringify(scenarioOf(d.priv, id)?.observed?.charges_check ?? null));
      const rows = d1Rows(d.priv);
      check(`${L}: D1 4 rows, settled, basis ms, PASS`, rows.length === 4 && rows.every(([, v]) => v.settled === true && v.basis === 'ms' && v.status === 'PASS'), JSON.stringify(rows.map(([k, v]) => [k, v.status, v.settled, v.basis])));
      d2MatchesLedger(L, d, st);
      const b7 = scenarioOf(d.priv, 'B7')?.observed;
      check(`${L}: B7 ended_at after auto_terminate_at, within the lag`, typeof b7?.gap_seconds_ended_at === 'number' && b7.gap_seconds_ended_at >= 0 && b7.gap_seconds_ended_at <= 60, JSON.stringify(b7 ?? null).slice(0, 300));
      check(`${L}: every instance of the run terminated with ended_at`, runInstances(st).every((i) => i.status === 'terminated' && isInt(i.ended_at)), JSON.stringify(runInstances(st).map((i) => [i.name, i.status, i.ended_at])));
      check(`${L}: completed, cleanup verified, 0 FAIL`, d.priv?.summary?.completed === true && d.priv?.summary?.cleanup_verified === true && d.priv?.summary?.fail === 0);
    },
  },
  {
    name: 'case 13: full mode, one running line overcharged by 2 s, #2 never reaches terminated, no optional key',
    limitMs: FULL_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ overchargeOne: true, neverEnd: '-f2' });
      const budget = budgetFor(2);
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget, optional: false }), manual: fixture('manual-gpu-good.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      const st = fullRunChecks(r, d, L, { optional: false });
      const over = st.overcharged?.name;
      check(`${L}: the mock overcharged a line of an instance that ends (not #2)`, typeof over === 'string' && over.includes(TAG) && !over.endsWith('-f2'), String(over));
      check(`${L}: exit 1 (a FAIL; cleanup verified)`, r.exit === 1 && d.priv?.cleanup_verified === true, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: completed`, d.priv?.meta?.completed === true, String(d.priv?.meta?.stop_reason));
      const rows = Object.fromEntries(d1Rows(d.priv));
      check(`${L}: D1 FAIL`, scenarioOf(d.priv, 'D1')?.status === 'FAIL');
      check(`${L}: D1 row of the overcharged instance FAIL, a line outside the tolerance`, rows[over]?.status === 'FAIL' && rows[over]?.settled === true && rows[over]?.lines_outside_tolerance >= 1, JSON.stringify(rows[over] ?? null).slice(0, 300));
      const f2 = rows[`cat-${TAG}-f2`];
      check(`${L}: D1 row of #2 INCONCLUSIVE, not settled`, f2?.status === 'INCONCLUSIVE' && f2?.settled === false, JSON.stringify(f2 ?? null).slice(0, 300));
      check(`${L}: D2 INCONCLUSIVE, not every instance settled`, scenarioOf(d.priv, 'D2')?.status === 'INCONCLUSIVE' && scenarioOf(d.priv, 'D2')?.observed?.all_settled === false);
      check(`${L}: E2 charges check INCONCLUSIVE`, scenarioOf(d.priv, 'E2')?.observed?.charges_check_status === 'INCONCLUSIVE');
      check(`${L}: B7 PASS`, scenarioOf(d.priv, 'B7')?.status === 'PASS', brief(scenarioOf(d.priv, 'B7')));
      const i2 = st.instances.find((i) => i.name === `cat-${TAG}-f2`);
      check(`${L}: #2 left terminating with ended_at null in the mock`, i2?.status === 'terminating' && i2?.ended_at === null, JSON.stringify(i2 ?? null));
    },
  },
  {
    name: 'case 14: preflight mode, fleet 4, minimum running time 1, limit-test cap inside the look-ahead window',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ capTest: { deleteMinutes: 3, lookAheadMinutes: 1, placement: 'inside' }, enforceLookAheadMinutes: 1 });
      const shape = { fleet: 4, minutes: 3, minimumRunning: true };
      const budget = budgetFor(2, shape);
      const r = await runScript(ctx, { mode: 'preflight', answers: fullAnswers({ budget, minutes: '3', fleet: '4', minimumRunning: '1' }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'preflight', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      gatesAllPass(r, d, L, expectedGates({ minimumRunning: true }), ['stock', 'limit-test key live rows']);
      check(`${L}: instances_to_create 5, fleet_size 4, minimum_running_minutes 1`, d.priv?.meta?.preflight?.instances_to_create === 5 && d.priv?.meta?.fleet_size === 4 && d.priv?.meta?.minimum_running_minutes === 1);
      const holds = gateOf(d.priv, 'holds')?.detail || '';
      check(`${L}: holds detail "(5 to create + 1 live)" says yes`, holds.includes('(5 to create + 1 live)') && /: yes$/.test(holds), holds);
      check(`${L}: live-instance cap detail "max_live_instances 10 - live_instances 1 = 9; 5 needed"`, /max_live_instances 10 - live_instances 1 = 9; 5 needed$/.test(gateOf(d.priv, 'live-instance cap')?.detail || ''));
      check(`${L}: live rows gate counts stopped instances too`, /stopped/.test(gateOf(d.priv, 'limit-test key live rows')?.detail || ''));
      const p = mock.amounts();
      const la = mock.lookAheadMicro(1);
      const rw = d.priv?.meta?.preflight?.runway;
      check(`${L}: private look-ahead amounts are the mock's (hold, one, two, cap left)`, rw?.minutes_typed === 1 && rw?.hour_dzd === mock.fmt6(p.hold) && rw?.required_one_instance_dzd === mock.fmt6(la.one) && rw?.required_two_instances_dzd === mock.fmt6(la.two) && rw?.cap_left_limit_test_dzd === mock.fmt6(p.capTest), JSON.stringify(rw ?? null));
      check(`${L}: public run.minimum_running_minutes 1`, d.pub?.run?.minimum_running_minutes === 1);
      check(`${L}: no instance created`, onlyDecoy(mock.getState()));
    },
  },
  {
    name: 'case 15: preflight mode, fleet 5, the balance does not cover every hold',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ balance: 'holdsShort' });
      const budget = budgetFor(2, { fleet: 5 });
      const r = await runScript(ctx, { mode: 'preflight', answers: fullAnswers({ budget, fleet: '5' }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'preflight', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      stoppedAtGates(r, d, L, ['holds']);
      const holds = gateOf(d.priv, 'holds')?.detail || '';
      check(`${L}: holds detail "(6 to create + 1 live)" says no`, holds.includes('(6 to create + 1 live)') && /: no$/.test(holds), holds);
      check(`${L}: no balance in the holds detail`, mock.servedBalances().every((b) => !holds.includes(b)));
      check(`${L}: no other gate failed`, gatesOf(d.priv).filter((g) => g.gate !== 'holds').every((g) => g.ok !== false));
      check(`${L}: instances_to_create 6, fleet_size 5`, d.priv?.meta?.preflight?.instances_to_create === 6 && d.priv?.meta?.fleet_size === 5);
    },
  },
  {
    name: 'case 16: preflight mode, limit-test cap below the look-ahead of one instance',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ capTest: { deleteMinutes: 3, lookAheadMinutes: 1, placement: 'below' }, enforceLookAheadMinutes: 1 });
      const budget = budgetFor(2, { minutes: 3, minimumRunning: true });
      const r = await runScript(ctx, { mode: 'preflight', answers: fullAnswers({ budget, minutes: '3', minimumRunning: '1' }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'preflight', extraAmounts: [budget], expectPrompts: fullPrompts(), base: ctx.base });
      stoppedAtGates(r, d, L, ['limit-test key look-ahead']);
      check(`${L}: no other gate failed`, gatesOf(d.priv).filter((g) => g.gate !== 'limit-test key look-ahead').every((g) => g.ok !== false), JSON.stringify(gatesOf(d.priv).filter((g) => g.ok === false).map((g) => g.gate)));
      check(`${L}: private cap left is the mock's limit-test cap`, d.priv?.meta?.preflight?.runway?.cap_left_limit_test_dzd === mock.fmt6(mock.amounts().capTest));
    },
  },
  {
    name: 'case 17: full mode, fleet 4, minimum running time 1, stop served late, 4 manual lines',
    limitMs: LONG_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ capTest: { deleteMinutes: 3, lookAheadMinutes: 1, placement: 'inside' }, enforceLookAheadMinutes: 1, e2Delay: 'stop' });
      const budget = budgetFor(2, { fleet: 4, minutes: 3, minimumRunning: true });
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget, minutes: '3', fleet: '4', minimumRunning: '1' }), manual: fixture('manual-gpu-good-4.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 4, pause: true }), base: ctx.base });
      const st = fullRunChecks(r, d, L, { fleet: 4, minimumRunning: true });
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      gatesAllPass(r, d, L, expectedGates({ minimumRunning: true }), ['stock', 'limit-test key live rows']);
      allPass(L, d, ['A1', 'A2', 'A3', 'A4', 'E5', 'E3', 'B1', 'E1', 'B2', 'B3', 'B4', 'E6', 'E7', 'B5', 'B6', 'E2', 'C-RUNWAY', 'C-STOP', 'C2', 'C3', 'B7', 'D1', 'D2', 'E4']);
      check(`${L}: completed, cleanup verified, 0 FAIL, 0 SKIPPED`, d.priv?.summary?.completed === true && d.priv?.summary?.cleanup_verified === true && d.priv?.summary?.fail === 0 && d.priv?.summary?.skipped === 0);
      a1Shape(L, scenarioOf(d.priv, 'A1'), pubScenarioOf(d.pub, 'A1'), { role: 'fleet' });
      const p = mock.amounts();
      const la = mock.lookAheadMicro(1);
      const cr = scenarioOf(d.priv, 'C-RUNWAY')?.observed;
      check(`${L}: C-RUNWAY create 402 budget_exhausted, under the cap before and after, nothing listed`, cr?.create?.status === 402 && cr?.create?.code === 'budget_exhausted' && cr?.under_cap_before === true && cr?.under_cap_after === true && cr?.list_by_name?.count === 0 && cr?.created_and_deleted === null, JSON.stringify(cr ?? null).slice(0, 400));
      check(`${L}: C-RUNWAY private amounts are the mock's (cap, one, two)`, cr?.minimum_running_minutes === 1 && cr?.cap_dzd === mock.fmt6(p.capTest) && cr?.required_one_instance_dzd === mock.fmt6(la.one) && cr?.required_two_instances_dzd === mock.fmt6(la.two), JSON.stringify(cr ?? null).slice(0, 400));
      check(`${L}: the mock refused cat-${TAG}-cr by the look-ahead rule`, st.refusals.some((x) => x.role === 'limit-test' && x.op === 'create' && x.why === 'look-ahead' && x.name === `cat-${TAG}-cr`), JSON.stringify(st.refusals));
      const pcr = pubScenarioOf(d.pub, 'C-RUNWAY')?.observed;
      check(`${L}: public C-RUNWAY: below_limit_before/after true, look-ahead booleans`, pcr?.below_limit_before === true && pcr?.below_limit_after === true && pcr?.look_ahead_at_create?.left_covers_two_instances === false, JSON.stringify(pcr ?? null).slice(0, 300));
      const cs = scenarioOf(d.priv, 'C-STOP')?.observed;
      check(`${L}: C-STOP stopped seen, within bound, charges check PASS`, typeof cs?.stopped_seen_t_ms === 'number' && cs?.within_bound === true && cs?.charges_check_status === 'PASS', JSON.stringify(cs ?? null).slice(0, 400));
      check(`${L}: C-STOP used at stop >= cap and overshoot <= bound`, num(cs?.used_at_stop_dzd) >= num(cs?.spending_cap_dzd) && num(cs?.overshoot_dzd) <= num(cs?.bound_dzd), `used ${cs?.used_at_stop_dzd} cap ${cs?.spending_cap_dzd} over ${cs?.overshoot_dzd} bound ${cs?.bound_dzd}`);
      check(`${L}: C-STOP settle check on the server clock`, cs?.charges_check?.stop_seen_clock === 'server Date header' && isInt(cs?.charges_check?.stop_seen_at));
      check(`${L}: C-STOP look-ahead re-read at the create (quote 200, the mock's amounts)`, cs?.runway_at_create?.quote_status === 200 && cs?.runway_at_create?.required_one_instance_dzd === mock.fmt6(la.one));
      const pcs = pubScenarioOf(d.pub, 'C-STOP')?.observed;
      check(`${L}: public C-STOP: used at or above the limit, overshoot share at most 1, percent a number`, pcs?.used_at_or_above_limit_at_stop === true && typeof pcs?.overshoot_share_of_bound === 'number' && pcs.overshoot_share_of_bound <= 1 && typeof pcs?.cap_overshoot_percent === 'number' && !/dzd/i.test(pcs?.bound_rule || 'dzd'), JSON.stringify(pcs ?? null).slice(0, 300));
      const capStop = st.cap['limit-test'];
      check(`${L}: the mock pushed the limit-test stop at the tick that saw the cap`, !!capStop && capStop.stopPushedTick === capStop.reachedTick, JSON.stringify(capStop ?? null));
      check(`${L}: C2 create and start refused by the cap in the mock`, st.refusals.some((x) => x.role === 'limit-test' && x.op === 'create' && x.why === 'cap' && x.name === `cat-${TAG}-c2`) && st.refusals.some((x) => x.role === 'limit-test' && x.op === 'start' && x.why === 'cap'), JSON.stringify(st.refusals));
      const e2 = scenarioOf(d.priv, 'E2')?.observed;
      check(`${L}: E2 stop 409 invalid_instance_state, not 503`, e2?.answers?.stop?.status === 409 && e2?.answers?.stop?.code === 'invalid_instance_state' && e2?.stop_answered_503 === false);
      const b3 = scenarioOf(d.priv, 'B3')?.observed?.instances || {};
      check(`${L}: B3 rows #1-#4 match the GPU type`, ['#1', '#2', '#3', '#4'].every((k) => b3[k]?.matches_gpu_type === true), Object.keys(b3).join(','));
      check(`${L}: B4 4 instances tested`, scenarioOf(d.priv, 'B4')?.observed?.instances_tested === 4);
      check(`${L}: B6 deletes #4 once, 200`, scenarioOf(d.priv, 'B6')?.observed?.other_fleet_instances?.['#4']?.status === 200);
      check(`${L}: manual file read, 4 valid lines`, d.priv?.meta?.manual_gpu_step?.valid_lines === 4);
      const rows = Object.fromEntries(d1Rows(d.priv));
      const want = [...fleetNames(4), `cat-${TAG}-c1`];
      check(`${L}: D1 5 rows (f1-f4, c1), settled and PASS`, Object.keys(rows).length === 5 && want.every((n) => rows[n]?.settled === true && rows[n]?.status === 'PASS'), JSON.stringify(Object.entries(rows).map(([k, v]) => [k, v.status, v.settled])));
      d2MatchesLedger(L, d, st);
      const mine = runInstances(st);
      check(`${L}: exactly 5 instances of the run: f1-f4 with the fleet key, c1 with the limit-test key, no -cr`, mine.length === 5 && fleetNames(4).every((n) => mine.some((i) => i.name === n && i.role === 'fleet')) && mine.some((i) => i.name === `cat-${TAG}-c1` && i.role === 'limit-test'), JSON.stringify(mine.map((i) => [i.name, i.role])));
    },
  },
  {
    name: 'case 18: full mode, the mock accepts a create below the look-ahead, the stop answers 503, stop after C-STOP',
    limitMs: LONG_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ capTest: { deleteMinutes: 3, lookAheadMinutes: 1, placement: 'inside' }, enforceLookAheadMinutes: null, e2Stop503: true });
      const budget = budgetFor(2, { minutes: 3, minimumRunning: true });
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget, minutes: '3', minimumRunning: '1' }), stopAfter: 'C-STOP', manual: fixture('manual-gpu-good.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      const st = fullRunChecks(r, d, L, { minimumRunning: true, stopAfter: 'C-STOP' });
      check(`${L}: exit 1`, r.exit === 1, `exit ${r.exit}; ${tail(r)}`);
      const crs = scenarioOf(d.priv, 'C-RUNWAY');
      check(`${L}: C-RUNWAY FAIL, create 201, the instance deleted at once (200)`, crs?.status === 'FAIL' && crs?.observed?.create?.status === 201 && typeof crs?.observed?.created_and_deleted?.id === 'string' && crs.observed.created_and_deleted.delete_status === 200, brief(crs));
      check(`${L}: a console line says the second create was accepted`, r.consoleLines.some((l) => l.startsWith('C-RUNWAY: the second create with the limit-test key was accepted;')));
      const crInst = st.instances.find((i) => i.name === `cat-${TAG}-cr`);
      check(`${L}: the -cr instance was created with the limit-test key and is not live`, !!crInst && crInst.role === 'limit-test' && !['pending', 'running', 'stopped'].includes(crInst.status), JSON.stringify(crInst ?? null));
      check(`${L}: the mock refused nothing by the look-ahead rule`, !st.refusals.some((x) => x.why === 'look-ahead'));
      const e2 = scenarioOf(d.priv, 'E2');
      check(`${L}: E2 FAIL, stop 503 compute_temporarily_unavailable, stop_answered_503 true`, e2?.status === 'FAIL' && e2?.observed?.answers?.stop?.status === 503 && e2?.observed?.answers?.stop?.code === 'compute_temporarily_unavailable' && e2?.observed?.stop_answered_503 === true, brief(e2));
      check(`${L}: the mock answered the stop of #2 with 503`, st.e2Stop503Sent >= 1);
      check(`${L}: the console line names the 503 and the accepted answers`, r.consoleLines.includes('E2: the stop answered 503 compute_temporarily_unavailable. Expected 200 or 409 invalid_instance_state.'));
      check(`${L}: cleanup verified`, d.priv?.cleanup_verified === true);
    },
  },
  {
    name: 'case 19: full mode, the cap stop comes 4 ticks late, stop after C-STOP',
    limitMs: LONG_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ capTest: { deleteMinutes: 3, lookAheadMinutes: 1, placement: 'inside' }, enforceLookAheadMinutes: 1, capStopLateTicks: 4 });
      const budget = budgetFor(2, { minutes: 3, minimumRunning: true });
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget, minutes: '3', minimumRunning: '1' }), stopAfter: 'C-STOP', manual: fixture('manual-gpu-good.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      const st = fullRunChecks(r, d, L, { minimumRunning: true, stopAfter: 'C-STOP' });
      check(`${L}: exit 1`, r.exit === 1, `exit ${r.exit}; ${tail(r)}`);
      const cs = scenarioOf(d.priv, 'C-STOP');
      check(`${L}: C-STOP FAIL, stopped seen, within_bound false`, cs?.status === 'FAIL' && typeof cs?.observed?.stopped_seen_t_ms === 'number' && cs?.observed?.within_bound === false, brief(cs));
      check(`${L}: C-STOP overshoot > bound`, num(cs?.observed?.overshoot_dzd) > num(cs?.observed?.bound_dzd), `over ${cs?.observed?.overshoot_dzd} bound ${cs?.observed?.bound_dzd}`);
      check(`${L}: public C-STOP overshoot share above 1`, pubScenarioOf(d.pub, 'C-STOP')?.observed?.overshoot_share_of_bound > 1);
      const capStop = st.cap['limit-test'];
      check(`${L}: the mock pushed the stop 4 ticks after the tick that saw the cap`, !!capStop && capStop.stopPushedTick - capStop.reachedTick === 4, JSON.stringify(capStop ?? null));
      check(`${L}: C-RUNWAY PASS`, scenarioOf(d.priv, 'C-RUNWAY')?.status === 'PASS', brief(scenarioOf(d.priv, 'C-RUNWAY')));
      check(`${L}: cleanup verified`, d.priv?.cleanup_verified === true);
    },
  },
  {
    name: 'case 20: full mode, the cap never stops the instance, stop after C-STOP',
    limitMs: LONG_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ capTest: { deleteMinutes: 3, lookAheadMinutes: 1, placement: 'inside' }, enforceLookAheadMinutes: 1, capStopNever: true });
      const budget = budgetFor(2, { minutes: 3, minimumRunning: true });
      const r = await runScript(ctx, { mode: 'full', answers: fullAnswers({ budget, minutes: '3', minimumRunning: '1' }), stopAfter: 'C-STOP', manual: fixture('manual-gpu-good.jsonl') });
      const L = ctx.label;
      const d = common(r, L, { mode: 'full', extraAmounts: [budget], expectPrompts: fullPrompts({ confirmFleet: 3, pause: true }), base: ctx.base });
      const st = fullRunChecks(r, d, L, { minimumRunning: true, stopAfter: 'C-STOP' });
      check(`${L}: exit 1`, r.exit === 1, `exit ${r.exit}; ${tail(r)}`);
      const cs = scenarioOf(d.priv, 'C-STOP');
      check(`${L}: C-STOP FAIL, no stop seen, first poll at the cap recorded`, cs?.status === 'FAIL' && cs?.observed?.stopped_seen_t_ms === null && cs?.observed?.first_poll_at_cap != null, brief(cs));
      check(`${L}: C-STOP waited_after_cap_ms positive, with a note`, typeof cs?.observed?.waited_after_cap_ms === 'number' && cs.observed.waited_after_cap_ms > 0 && notesOf(cs).length > 0);
      const pcs = pubScenarioOf(d.pub, 'C-STOP')?.observed;
      check(`${L}: public C-STOP: waited_after_limit_ms and limit_seen_t_ms`, typeof pcs?.waited_after_limit_ms === 'number' && pcs.waited_after_limit_ms > 0 && typeof pcs?.limit_seen_t_ms === 'number', JSON.stringify(pcs ?? null).slice(0, 300));
      check(`${L}: the mock saw the cap and pushed no stop`, !!st.cap['limit-test'] && st.cap['limit-test'].stopPushedTick === null, JSON.stringify(st.cap['limit-test'] ?? null));
      check(`${L}: cleanup verified`, d.priv?.cleanup_verified === true);
    },
  },
  {
    name: 'case 21: free mode, default mock',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset();
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers() });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', expectPrompts: null, base: ctx.base });
      const st = freeRunChecks(r, d, L);
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      allPass(L, d, ['A1', 'A2', 'A3', 'A4', 'E3', 'A1-LIMIT']);
      const a1 = scenarioOf(d.priv, 'A1');
      a1Shape(L, a1, pubScenarioOf(d.pub, 'A1'), { role: 'read-only' });
      check(`${L}: A1 rate headers seen, 0 429, a paced wait`, a1?.observed?.rate_headers_seen === true && a1?.observed?.rate_limited_429 === 0 && a1?.observed?.other_non_2xx === 0 && a1?.observed?.paced_waits >= 1);
      check(`${L}: every paced wait is at most one window + 250 ms`, (a1?.observed?.paced_waits_ms || []).every((x) => x <= 10_250), JSON.stringify(a1?.observed?.paced_waits_ms));
      a4Checks(L, d, { model: true });
      const lim = scenarioOf(d.priv, 'A1-LIMIT')?.observed;
      limitSent(L, lim);
      check(`${L}: A1-LIMIT 429 with headers and Retry-After, no other non-2xx`, lim?.answers_429 >= 1 && isInt(lim?.first_429_at_send) && lim?.other_non_2xx === 0 && lim?.codes_not_rate_limit_exceeded === 0 && lim?.answers_429_without_rate_headers === 0 && lim?.answers_429_without_retry_after === 0, JSON.stringify(lim ?? null).slice(0, 300));
      check(`${L}: A1-LIMIT one read after the reset, 200, within one window + 250 ms`, lim?.reads_after_reset?.length === 1 && lim.reads_after_reset[0].status === 200 && lim?.first_read_after_reset_status === 200 && lim.wait_ms >= 250 && lim.wait_ms <= 10_250, JSON.stringify({ after: lim?.reads_after_reset, wait: lim?.wait_ms }));
      const m429 = a1Mock429(st, lim);
      check(`${L}: every read 429 of the mock came from A1-LIMIT`, m429.outside === 0 && m429.beforeLastQuote === 0 && st.read429Sent >= 1, JSON.stringify({ ...m429, total: st.read429Sent }));
      const pl = pubScenarioOf(d.pub, 'A1-LIMIT')?.observed;
      check(`${L}: public A1-LIMIT renames send_ceiling and answers_429_without_limit_headers`, pl?.send_ceiling === 315 && pl?.answers_429_without_limit_headers === 0 && !('send_cap' in (pl || {})));
    },
  },
  {
    name: 'case 22: free mode, sliding read window, no model key',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ readSliding: true });
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers({ model: false }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      const st = freeRunChecks(r, d, L, { model: false });
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      const a1 = scenarioOf(d.priv, 'A1');
      check(`${L}: A1 PASS`, a1?.status === 'PASS', brief(a1));
      a1Shape(L, a1, pubScenarioOf(d.pub, 'A1'), { role: 'read-only' });
      check(`${L}: A1 no non-2xx, paced waits and probes`, a1?.observed?.rate_limited_429 === 0 && a1?.observed?.other_non_2xx === 0 && a1?.observed?.paced_waits >= 1 && a1?.observed?.pace_probes >= 1);
      const ls = scenarioOf(d.priv, 'A1-LIMIT');
      check(`${L}: A1-LIMIT PASS or INCONCLUSIVE`, ['PASS', 'INCONCLUSIVE'].includes(ls?.status), brief(ls));
      const m429 = a1Mock429(st, ls?.observed);
      check(`${L}: the mock answered no read 429 before A1-LIMIT`, m429.outside === 0 && m429.beforeLastQuote === 0, JSON.stringify(m429));
      check(`${L}: no request with the model key`, !st.log.some((e) => e.role === 'model'));
      a4Checks(L, d, { model: false });
    },
  },
  {
    name: 'case 23: free mode, no X-RateLimit headers',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ noRateHeaders: true });
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers() });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      const st = freeRunChecks(r, d, L);
      check(`${L}: exit 1 (A3 FAIL)`, r.exit === 1, `exit ${r.exit}; ${tail(r)}`);
      const a1 = scenarioOf(d.priv, 'A1');
      const o = a1?.observed || {};
      check(`${L}: A1 INCONCLUSIVE with a note naming X-RateLimit`, a1?.status === 'INCONCLUSIVE' && /X-RateLimit/.test(notesOf(a1)), brief(a1));
      a1Shape(L, a1, pubScenarioOf(d.pub, 'A1'), { role: 'read-only', levels: false });
      check(`${L}: A1 no wait, rate_headers_seen false, 0 non-2xx`, o.paced_waits === 0 && o.rate_headers_seen === false && o.other_non_2xx === 0 && o.rate_limited_429 === 0);
      check(`${L}: A3 FAIL, headers missing`, scenarioOf(d.priv, 'A3')?.status === 'FAIL' && scenarioOf(d.priv, 'A3')?.observed?.missing > 0, brief(scenarioOf(d.priv, 'A3')));
      const ls = scenarioOf(d.priv, 'A1-LIMIT');
      check(`${L}: A1-LIMIT INCONCLUSIVE, burst not sent`, ls?.status === 'INCONCLUSIVE' && ls?.observed?.sent === false, brief(ls));
      const gpuReads = st.log.filter((e) => e.method === 'GET' && e.path === '/v1/compute/gpu-types').length;
      check(`${L}: no parallel level and no burst (at most 70 catalog reads)`, gpuReads <= 70, `${gpuReads} catalog reads`);
      check(`${L}: the mock answered no 429`, st.read429Sent === 0);
    },
  },
  {
    name: 'case 24: free mode, the mock refuses reads from a lower limit than its headers say',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ readHiddenLimit: 100 });
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers() });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      const st = freeRunChecks(r, d, L);
      const a1 = scenarioOf(d.priv, 'A1');
      check(`${L}: A1 INCONCLUSIVE, 429 > 0, no other non-2xx, a note with "although"`, a1?.status === 'INCONCLUSIVE' && a1?.observed?.rate_limited_429 > 0 && a1?.observed?.other_non_2xx === 0 && /although/.test(notesOf(a1)), brief(a1));
      check(`${L}: the mock refused reads its headers had room for`, st.hidden429Sent > 0);
      check(`${L}: exit 0 or 1 (A1 is not a FAIL)`, r.exit === 0 || r.exit === 1, `exit ${r.exit}`);
    },
  },
  {
    name: 'case 25: free mode, read 429 answers without rate headers or Retry-After',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ limit429NoHeaders: true });
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers() });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      freeRunChecks(r, d, L);
      check(`${L}: exit 1`, r.exit === 1, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: A1 PASS`, scenarioOf(d.priv, 'A1')?.status === 'PASS', brief(scenarioOf(d.priv, 'A1')));
      const ls = scenarioOf(d.priv, 'A1-LIMIT');
      check(`${L}: A1-LIMIT FAIL, 429 without headers and without Retry-After counted`, ls?.status === 'FAIL' && ls?.observed?.answers_429 >= 1 && ls?.observed?.answers_429_without_rate_headers > 0 && ls?.observed?.answers_429_without_retry_after > 0, brief(ls));
    },
  },
  {
    name: 'case 26: free mode, the first over-limit read answers 500',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ firstOverAs500: true });
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers() });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      const st = freeRunChecks(r, d, L);
      check(`${L}: exit 1`, r.exit === 1, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: A1 PASS`, scenarioOf(d.priv, 'A1')?.status === 'PASS', brief(scenarioOf(d.priv, 'A1')));
      const ls = scenarioOf(d.priv, 'A1-LIMIT');
      check(`${L}: A1-LIMIT FAIL, other_non_2xx >= 1`, ls?.status === 'FAIL' && ls?.observed?.other_non_2xx >= 1, brief(ls));
      check(`${L}: the mock answered exactly one read 500`, st.read500Sent === 1, String(st.read500Sent));
    },
  },
  {
    name: 'case 27: free mode, the first read after the reset answers 429 once more',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ afterReset429Once: true });
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers() });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      const st = freeRunChecks(r, d, L);
      check(`${L}: exit 0`, r.exit === 0, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: A1 PASS`, scenarioOf(d.priv, 'A1')?.status === 'PASS');
      const ls = scenarioOf(d.priv, 'A1-LIMIT');
      const after = ls?.observed?.reads_after_reset;
      check(`${L}: A1-LIMIT INCONCLUSIVE, reads after the reset [429, 200]`, ls?.status === 'INCONCLUSIVE' && Array.isArray(after) && after.length === 2 && after[0]?.status === 429 && after[1]?.status === 200, brief(ls));
      check(`${L}: first read after the reset 429; the second wait follows that answer (250 to 1250 ms)`, ls?.observed?.first_read_after_reset_status === 429 && isInt(after?.[1]?.wait_ms) && after[1].wait_ms >= 250 && after[1].wait_ms <= 1250, JSON.stringify(after ?? null));
      limitSent(L, ls?.observed);
      check(`${L}: the mock sent its one extra 429`, st.forced429Sent === 1);
    },
  },
  {
    name: 'case 28: free mode, the read-only key can write',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset({ readOnlyWrite: true });
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers() });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      freeRunChecks(r, d, L, { completed: false });
      check(`${L}: exit 3`, r.exit === 3, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: no scenario; stop_reason names the gate`, (d.priv?.scenarios || []).length === 0 && d.priv?.meta?.stop_reason === 'a pre-flight gate failed: scope read-only key', d.priv?.meta?.stop_reason);
      check(`${L}: gate "scope read-only key" failed, printed failed`, gateOf(d.priv, 'scope read-only key')?.ok === false && gateWord(r, 'scope read-only key') === 'failed');
      check(`${L}: console says "Stopped before any create:"`, r.consoleLines.some((l) => l.startsWith('Stopped before any create: ')));
    },
  },
  {
    name: 'case 29: free mode, a switched-off key typed as the read-only key',
    limitMs: SHORT_LIMIT_MS,
    run: async (ctx) => {
      mock.reset();
      const r = await runScript(ctx, { mode: 'free', answers: freeAnswers({ readOnly: auth['switched-off'] }) });
      const L = ctx.label;
      const d = common(r, L, { mode: 'free', base: ctx.base });
      const st = mock.getState();
      check(`${L}: exit 3`, r.exit === 3, `exit ${r.exit}; ${tail(r)}`);
      check(`${L}: console says "Stopped before any create:"`, r.consoleLines.some((l) => l.startsWith('Stopped before any create: GET /v1/compute/limits with the read-only key answered 401 invalid_api_key')), tail(r, 6));
      check(`${L}: no scenario`, (d.priv?.scenarios || []).length === 0);
      check(`${L}: the first non-200 stopped it: one request, nothing created`, st.log.length === 1 && st.log[0].status === 401 && onlyDecoy(st), JSON.stringify(st.log));
    },
  },
];

function parseOnly(argv) {
  const at = argv.findIndex((a) => a === '--only' || a.startsWith('--only='));
  if (at < 0) return null;
  const value = argv[at].startsWith('--only=') ? argv[at].slice('--only='.length) : argv[at + 1];
  if (!value) {
    console.log('--only needs a regular expression');
    process.exit(2);
  }
  return new RegExp(value, 'i');
}

async function main() {
  const started = Date.now();
  const only = parseOnly(process.argv.slice(2));
  const selected = CASES.filter((c) => !only || only.test(c.name));
  if (selected.length === 0) {
    console.log('no case matches --only');
    process.exit(2);
  }
  pwshPath = resolvePwsh();
  let base = null;
  if (selected.some((c) => c.mock !== false)) {
    if (!pwshPath) {
      console.log('pwsh was not found on the PATH');
      process.exit(2);
    }
    const { port } = await mock.startMock();
    base = `http://127.0.0.1:${port}`;
    auth = mock.roleAuthorization();
  }
  console.log(`offline suite: ${selected.length} case(s); PowerShell ${pwshPath}; output under ${OUT_ROOT}`);
  try {
    for (const c of selected) {
      const label = c.name.split(':')[0];
      const ctx = { label, slug: label.replace(/[^a-z0-9.]+/gi, '-'), base, deadline: Date.now() + c.limitMs };
      console.log(`\n${c.name}`);
      try {
        await c.run(ctx);
      } catch (e) {
        check(`${label}: the case finished without a runner error`, false, e instanceof TimeLimit ? e.message : (e.stack || String(e)));
      }
    }
  } finally {
    await mock.stopMock();
  }
  if (failures.length) console.log(`\nfailed: ${failures.join('; ')}`);
  console.log(`\nduration ${Math.round((Date.now() - started) / 1000)} s`);
  console.log(`OFFLINE ${passed} ${failed}`);
  process.exitCode = failed > 0 ? 1 : 0;
}

main();
