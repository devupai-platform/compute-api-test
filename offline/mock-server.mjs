import http from 'node:http';
import crypto from 'node:crypto';

export const ROLES = ['fleet', 'limit-test', 'read-only', 'model', 'switched-off', 'instances-read-only', 'second-account'];
export const DECOY_NAME = 'decoy-not-this-run';
export const INSTANCE_HOST = 'gpu-node.invalid';

const CAPPED_ROLES = ['fleet', 'limit-test', 'read-only', 'instances-read-only', 'second-account'];
const LIMITS = { read: 150, poll: 40, start: 30, action: 30, usage: 60, credential: 10 };
const WINDOW_MS = 10_000;
const ENGINE_MS = 300;
const PENDING_MS = 3000;
const STOP_MS = 1500;
const START_MS = 2500;
const END_MS = 1500;
const BILL_EVERY_MS = 2000;
const HOUR_MS = 3_600_000;
const LETTERS = 'ghjkmnpqrstvwxyz';
const LIVE = ['pending', 'running', 'stopped'];
const ID_RE = /^gpu_[A-Za-z0-9]{8,64}$/;
const VOL_RE = /^vol_[A-Za-z0-9]{8,64}$/;
const IDEM_RE = /^[A-Za-z0-9_-]{1,128}$/;
const TIME_RE = /^\d{1,12}$/;
const TEMPLATES = [
  { id: 'tpl_comfyui', name: 'ComfyUI', category: 'image', source: 'devup', default: false, compatible: true, ssh: true, gpu_counts: [1] },
  { id: 'tpl_pytorch28', name: 'PyTorch 2.8', category: 'pytorch', source: 'devup', default: true, compatible: true, ssh: true, gpu_counts: [1, 2, 4, 8] },
  { id: 'tpl_pytorch_legacy', name: 'PyTorch 1.13 legacy', category: 'pytorch', source: 'devup', default: false, compatible: false, ssh: true, gpu_counts: [1] },
];
const DEFAULTS = {
  readLimit: LIMITS.read,
  e2Delay: null,
  stuckSuffix: null,
  leakDecoy: false,
  balance: 'plenty',
  maxLive: 10,
  availability: 'high',
  readOnlyWrite: false,
  secondAccountWrite: false,
  chargeMs: false,
  overchargeOne: false,
  endDelayMs: END_MS,
  neverEnd: false,
  capTest: { deleteMinutes: 1, lookAheadMinutes: null, placement: 'inside' },
  enforceLookAheadMinutes: null,
  capStopLateTicks: 0,
  capStopNever: false,
  e2Stop503: false,
  readSliding: false,
  noRateHeaders: false,
  readHiddenLimit: null,
  limit429NoHeaders: false,
  firstOverAs500: false,
  afterReset429Once: false,
};

let S;
let server;
let timer;
let prices;
let roleAuth;
let credentialValue;

const hex = (n) => crypto.randomBytes(n).toString('hex');
const letters = (n) => Array.from({ length: n }, () => LETTERS[crypto.randomInt(LETTERS.length)]).join('');
const nowMs = () => Date.now();
const nowS = () => Math.floor(Date.now() / 1000);
const share = (lowPercent, highPercent) => (lowPercent + Math.random() * (highPercent - lowPercent)) / 100;
const lastDigitNotZero = (micro) => (micro % 10 === 0 ? micro + 1 : micro);
const sleep = (ms) => new Promise((resolve) => { setTimeout(resolve, ms); });

export function fmt6(micro) {
  const negative = micro < 0;
  const a = Math.abs(micro);
  const text = `${Math.floor(a / 1e6)}.${String(a % 1e6).padStart(6, '0')}`;
  return negative ? `-${text}` : text;
}

function roundDiv(num, den) {
  const q = Math.floor(num / den);
  return 2 * (num - q * den) >= den ? q + 1 : q;
}

function drawPrices() {
  const run = lastDigitNotZero(10 ** 8 + crypto.randomInt(9 * 10 ** 8));
  let disk;
  let compute;
  do {
    disk = lastDigitNotZero(Math.floor(run * share(1, 3)));
    compute = run - disk;
  } while (compute % 10 === 0);
  const stop = lastDigitNotZero(Math.floor(run * share(2, 8)));
  return { run, compute, disk, stop, hold: run };
}

export function lookAheadMicro(minutes) {
  return {
    one: Math.floor((prices.hold * minutes + 59) / 60),
    two: Math.floor((2 * prices.hold * minutes + 59) / 60),
  };
}

function capTestAmount({ deleteMinutes = 1, lookAheadMinutes = null, placement = 'inside' }) {
  const reach = Math.floor((prices.run * deleteMinutes) / 120);
  if (lookAheadMinutes == null) return lastDigitNotZero(Math.floor(reach * share(30, 50)));
  const { one, two } = lookAheadMicro(lookAheadMinutes);
  if (placement === 'below') return lastDigitNotZero(Math.floor(one * share(50, 90)));
  const high = Math.min(two, reach);
  return lastDigitNotZero(one + Math.floor((high - one) * share(25, 75)));
}

function balanceAmount(kind) {
  const holds = kind === 'holdsShort' ? share(300, 350) : share(80_000, 120_000);
  return lastDigitNotZero(Math.floor(prices.hold * holds));
}

function servedText(micro) {
  const text = fmt6(micro);
  S.served.add(text);
  return text;
}

const servedRaw = (micro) => `@@RAW@@${servedText(micro)}@@`;

function servedBalance() {
  S.balances.add(fmt6(S.balanceMicro));
  return servedRaw(S.balanceMicro);
}
const toJson = (obj) => JSON.stringify(obj).replace(/"@@RAW@@(-?[0-9.]+)@@"/g, '$1');

function roleInfo(role) {
  switch (role) {
    case 'fleet': return { acct: 'main', kind: 'compute', write: true, cap: S.capFleet };
    case 'limit-test': return { acct: 'main', kind: 'compute', write: true, cap: S.capTest };
    case 'read-only': return { acct: 'main', kind: 'compute', write: S.opts.readOnlyWrite, cap: null };
    case 'instances-read-only': return { acct: 'main', kind: 'compute', write: false, cap: null };
    case 'second-account': return { acct: 'second', kind: 'compute', write: S.opts.secondAccountWrite, cap: null };
    case 'switched-off': return { acct: 'main', kind: 'compute', off: true };
    case 'model': return { acct: 'main', kind: 'model' };
    default: return undefined;
  }
}

const roleOf = (auth) => ROLES.find((role) => roleAuth[role] === auth);
const capOf = (role) => roleInfo(role)?.cap ?? null;

function gpuTypes() {
  return [
    { id: 'NVIDIA L40S', name: 'L40S', memory_gb: 48, offered: true, countries: ['CA', 'US'], availability: S.opts.availability },
    { id: 'NVIDIA L4', name: 'L4', memory_gb: 24, offered: true, countries: ['CA', 'US'], availability: 'high' },
    { id: 'NVIDIA H100 80GB HBM3', name: 'H100 SXM', memory_gb: 80, offered: false, countries: ['US'], availability: 'high' },
  ];
}

export function reset(opts = {}) {
  S = {
    opts: { ...DEFAULTS, ...opts },
    instances: new Map(),
    lines: [],
    idem: new Map(),
    buckets: new Map(),
    startLock: {},
    lastBillMs: nowMs(),
    seq: 0,
    log: [],
    served: new Set(),
    balances: new Set(),
    overcharged: null,
    ticks: 0,
    cap: {},
    refusals: [],
    e2Stop503Sent: 0,
    sliding: new Map(),
    read429Sent: 0,
    hidden429Sent: 0,
    forced429Sent: 0,
    read500Sent: 0,
    firstRead429ResetMs: null,
    forcedDone: false,
    first500Done: false,
  };
  S.capFleet = lastDigitNotZero(Math.floor(prices.run * share(500, 1000)));
  S.capTest = capTestAmount({ ...DEFAULTS.capTest, ...S.opts.capTest });
  S.balanceMicro = balanceAmount(S.opts.balance);
  S.startBalanceMicro = S.balanceMicro;
  const decoy = newInstance({ acct: 'main', role: 'fleet', name: DECOY_NAME, minutes: null });
  decoy.status = 'running';
  decoy.started_at = nowS() - 600;
  decoy.noBill = true;
}

export function amounts() {
  return { ...prices, capFleet: S.capFleet, capTest: S.capTest, balanceStart: S.startBalanceMicro };
}

export const roleAuthorization = () => ({ ...roleAuth });
export const credential = () => credentialValue;
export const servedAmounts = () => [...S.served];
export const servedBalances = () => [...S.balances];

export function getState() {
  return {
    balanceMicro: S.balanceMicro,
    instances: [...S.instances.values()].map((i) => ({ id: i.id, name: i.name, status: i.status, acct: i.acct, role: i.role, ended_at: i.ended_at })),
    log: S.log.map((e) => ({ ...e })),
    linesMicroSum: S.lines.filter((l) => l.acct === 'main').reduce((a, l) => a + l.micro, 0),
    overcharged: S.overcharged ? { ...S.overcharged, name: S.instances.get(S.overcharged.instId)?.name ?? null } : null,
    ticks: S.ticks,
    cap: JSON.parse(JSON.stringify(S.cap)),
    refusals: S.refusals.map((x) => ({ ...x })),
    e2Stop503Sent: S.e2Stop503Sent,
    read429Sent: S.read429Sent,
    hidden429Sent: S.hidden429Sent,
    forced429Sent: S.forced429Sent,
    read500Sent: S.read500Sent,
  };
}

function newInstance({ acct, role, name, minutes, gpuType = 'NVIDIA L40S', template = 'tpl_pytorch28', disk = 20 }) {
  S.seq += 1;
  const inst = {
    id: `gpu_${hex(16)}`, seq: S.seq, acct, role, name, gpuType, template, disk, minutes,
    status: 'pending', created_at: nowS(), started_at: null, ended_at: null,
    lastBilledMs: null, transitions: [], port: 22000 + S.seq, noBill: false,
  };
  S.instances.set(inst.id, inst);
  return inst;
}

function autoAt(i) {
  if (i.minutes == null) return null;
  return (i.started_at ?? i.created_at) + i.minutes * 60;
}

function view(i) {
  const running = i.status === 'running';
  return {
    id: i.id, object: 'compute.instance', type: 'gpu', name: i.name, status: i.status,
    gpu_type: i.gpuType, gpu_count: 1, cpu_type: null, vcpu_count: null, memory_gb: null,
    container_disk_gb: i.disk, volume_disk_gb: 0, network_volume: null,
    region: { id: 'reg_ca_1', name: 'Canada 1', country: 'CA' },
    template: { id: i.template, name: 'PyTorch 2.8', model: null },
    access: { ssh: true, jupyter: true, web: false }, credential: { kind: 'jupyter' },
    connection: running ? { ssh: { host: INSTANCE_HOST, port: i.port, user: 'root' }, ports: [] } : null,
    web_url: null, web_ready: false,
    price: { compute_per_hour_dzd: servedRaw(prices.compute), running_per_hour_dzd: servedRaw(prices.run), stopped_per_hour_dzd: servedRaw(prices.stop), stopped_minimum_applies: false },
    hf_token_set: null, created_at: i.created_at, started_at: i.started_at, ended_at: i.ended_at, auto_terminate_at: autoAt(i),
  };
}

function endsNever(i) {
  const n = S.opts.neverEnd;
  return n === true || (typeof n === 'string' && n !== '' && i.name.endsWith(n));
}

function bill(i, toMs) {
  if (i.noBill || i.lastBilledMs == null) return;
  if (i.status !== 'running' && i.status !== 'stopped') return;
  const durMs = toMs - i.lastBilledMs;
  if (durMs <= 0) return;
  const rate = i.status === 'running' ? prices.run : prices.stop;
  let micro = roundDiv(rate * durMs, HOUR_MS);
  const id = `chg_${hex(12)}`;
  if (S.opts.overchargeOne && !S.overcharged && i.status === 'running' && !endsNever(i)) {
    micro += roundDiv(rate * 2, 3600);
    S.overcharged = { instId: i.id, lineId: id };
  }
  S.seq += 1;
  S.lines.push({
    id, seq: S.seq, instId: i.id, acct: i.acct, role: i.role, type: 'charge', billed_status: i.status,
    period_start_at: Math.floor(i.lastBilledMs / 1000), period_end_at: Math.floor(toMs / 1000),
    seconds: Math.round(durMs / 1000), durMs, micro, rateMicro: rate,
  });
  S.balanceMicro -= micro;
  i.lastBilledMs = toMs;
}

function usedMicro(role) {
  return S.lines.filter((l) => l.role === role).reduce((a, l) => a + (l.type === 'credit' ? -l.micro : l.micro), 0);
}

function unbilledMicro(i, ms) {
  if (i.noBill || i.lastBilledMs == null) return 0;
  if (i.status !== 'running' && i.status !== 'stopped') return 0;
  const durMs = ms - i.lastBilledMs;
  if (durMs <= 0) return 0;
  return roundDiv((i.status === 'running' ? prices.run : prices.stop) * durMs, HOUR_MS);
}

function lookAheadShort(role, cap, startingId = null) {
  const minutes = S.opts.enforceLookAheadMinutes;
  if (minutes == null || cap == null) return null;
  const ms = nowMs();
  const live = [...S.instances.values()].filter((x) => x.role === role && LIVE.includes(x.status));
  const unbilled = live.reduce((a, x) => a + unbilledMicro(x, ms), 0);
  const remaining = cap - usedMicro(role) - unbilled;
  let hours = prices.hold;
  for (const x of live) {
    if (x.id !== startingId) hours += x.status === 'stopped' ? prices.stop : prices.hold;
  }
  const required = Math.floor((hours * minutes + 59) / 60);
  return remaining < required ? { remainingMicro: remaining, requiredMicro: required } : null;
}

function setStatus(i, status) {
  const ms = nowMs();
  bill(i, ms);
  i.status = status;
  if (status === 'running') {
    if (i.started_at == null) i.started_at = Math.floor(ms / 1000);
    i.lastBilledMs = ms;
  }
  if (status === 'stopped' && i.lastBilledMs == null) i.lastBilledMs = ms;
}

function terminate(i) {
  bill(i, nowMs());
  i.transitions = [];
  i.status = 'terminating';
  i.ended_at = null;
  if (!endsNever(i)) i.transitions.push({ at: nowMs() + S.opts.endDelayMs, to: 'terminated' });
}

function applyTransitions(i, ms) {
  const due = i.transitions.filter((x) => x.at <= ms);
  if (!due.length) return;
  i.transitions = i.transitions.filter((x) => x.at > ms);
  for (const d of due) {
    if (d.to === 'terminated') {
      i.status = 'terminated';
      i.ended_at = nowS();
    } else {
      setStatus(i, d.to);
    }
  }
}

function applyAutomaticDelete(i, ms) {
  const at = autoAt(i);
  const stuck = S.opts.stuckSuffix && i.name.endsWith(S.opts.stuckSuffix);
  if (at != null && i.started_at != null && !stuck && LIVE.includes(i.status) && ms >= at * 1000) terminate(i);
}

function applyCapStops(ms) {
  for (const role of CAPPED_ROLES) {
    const cap = capOf(role);
    if (cap == null || usedMicro(role) < cap) continue;
    S.cap[role] ??= { reachedTick: S.ticks, reachedMs: ms, stopPushedTick: null, stopPushedMs: null, stops: [] };
    const c = S.cap[role];
    if (S.opts.capStopNever || S.ticks - c.reachedTick < S.opts.capStopLateTicks) continue;
    for (const i of S.instances.values()) {
      if (i.role !== role || i.status !== 'running' || i.transitions.some((x) => x.to === 'stopped')) continue;
      i.transitions.push({ at: ms + STOP_MS, to: 'stopped' });
      if (c.stopPushedTick == null) {
        c.stopPushedTick = S.ticks;
        c.stopPushedMs = ms;
      }
      c.stops.push(i.id);
    }
  }
}

function step() {
  const ms = nowMs();
  for (const i of S.instances.values()) {
    applyTransitions(i, ms);
    applyAutomaticDelete(i, ms);
  }
  if (ms - S.lastBillMs < BILL_EVERY_MS) return;
  S.lastBillMs = ms;
  S.ticks += 1;
  for (const i of S.instances.values()) bill(i, ms);
  applyCapStops(ms);
}

const rateHeaders = (limit, remaining, resetMs) => ({
  'X-RateLimit-Limit': String(limit),
  'X-RateLimit-Remaining': String(Math.max(0, remaining)),
  'X-RateLimit-Reset': String(resetMs),
});

function bucket(acct, cls) {
  const name = `${acct}|${cls}`;
  const limit = cls === 'read' ? S.opts.readLimit : (cls.startsWith('poll:') ? LIMITS.poll : LIMITS[cls]);
  let b = S.buckets.get(name);
  const ms = nowMs();
  if (!b || b.resetMs <= ms) {
    b = { resetMs: ms + WINDOW_MS, used: 0 };
    S.buckets.set(name, b);
  }
  return { b, limit };
}

function takeSliding(acct, limit, refuseAt) {
  const ms = nowMs();
  const win = Math.floor(ms / WINDOW_MS);
  let st = S.sliding.get(acct);
  if (!st) {
    st = { win, cur: 0, prev: 0 };
    S.sliding.set(acct, st);
  }
  if (st.win !== win) {
    st.prev = win === st.win + 1 ? st.cur : 0;
    st.cur = 0;
    st.win = win;
  }
  const elapsed = ms - win * WINDOW_MS;
  const prevWeight = Math.floor((st.prev * (WINDOW_MS - elapsed)) / WINDOW_MS);
  const over = prevWeight + st.cur >= refuseAt;
  if (!over) st.cur += 1;
  const resetMs = (win + 1) * WINDOW_MS;
  return { over, hidden: over && prevWeight + st.cur < limit, headers: rateHeaders(limit, limit - (st.cur + prevWeight), resetMs), resetMs };
}

function take(acct, cls) {
  const isRead = cls === 'read';
  if (isRead && S.opts.afterReset429Once && S.firstRead429ResetMs != null && !S.forcedDone && nowMs() >= S.firstRead429ResetMs) {
    S.forcedDone = true;
    S.forced429Sent += 1;
    const resetMs = nowMs() + 1000;
    return { over: true, cls, forced: true, headers: rateHeaders(S.opts.readLimit, 0, resetMs), resetMs };
  }
  if (S.opts.noRateHeaders) {
    const { b, limit } = bucket(acct, cls);
    const over = !isRead && b.used >= limit;
    if (!over) b.used += 1;
    return { over, cls, headers: {}, resetMs: b.resetMs };
  }
  const hiddenAt = isRead && S.opts.readHiddenLimit != null ? S.opts.readHiddenLimit : null;
  if (isRead && S.opts.readSliding) return { cls, ...takeSliding(acct, S.opts.readLimit, hiddenAt ?? S.opts.readLimit) };
  const { b, limit } = bucket(acct, cls);
  const over = b.used >= (hiddenAt ?? limit);
  if (!over) b.used += 1;
  return { over, cls, hidden: over && b.used < limit, headers: rateHeaders(limit, limit - b.used, b.resetMs), resetMs: b.resetMs };
}

function send(res, status, body, headers = {}) {
  if (res.entry) res.entry.status = status;
  const h = { 'x-request-id': `req_${hex(16)}`, ...headers };
  if (body === undefined) {
    res.writeHead(status, h);
    res.end();
    return;
  }
  res.writeHead(status, { 'content-type': 'application/json', ...h });
  res.end(toJson(body));
}

const err = (code, message, type = 'invalid_request_error') => ({ error: { message, type, code, param: null } });
const capBody = () => err('budget_exhausted', 'This key has reached its spending cap.', 'billing_error');
const busyBody = () => err('concurrency_limit_exceeded', 'Another start for this account is in progress. Try again in a moment.', 'rate_limit_error');
const retrySoon = { 'Retry-After': '1', 'retry-after-ms': '400' };

function limited(res, t) {
  const ms = Math.max(1, t.resetMs - nowMs());
  const body = err('rate_limit_exceeded', 'Too many requests of this kind for this key. Try again after the time in Retry-After.', 'rate_limit_error');
  if (t.cls === 'read') {
    if (S.opts.firstOverAs500 && !t.forced && !S.first500Done) {
      S.first500Done = true;
      S.read500Sent += 1;
      return send(res, 500, err('internal_error', 'The request did not complete.', 'api_error'));
    }
    S.read429Sent += 1;
    if (t.hidden) S.hidden429Sent += 1;
    if (S.firstRead429ResetMs == null && !t.forced) S.firstRead429ResetMs = t.resetMs;
    if (S.opts.limit429NoHeaders) return send(res, 429, body);
  }
  return send(res, 429, body, { ...t.headers, 'Retry-After': String(Math.ceil(ms / 1000)), 'retry-after-ms': String(ms) });
}

function readBody(req) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', () => resolve(''));
  });
}

function parseJson(text) {
  if (!text) return { empty: true };
  try {
    const v = JSON.parse(text);
    return v && typeof v === 'object' && !Array.isArray(v) ? { value: v } : { bad: true };
  } catch {
    return { bad: true };
  }
}

function rateClass(method, leaf) {
  if (/^instances\/[^/]+\/(charges|load)$/.test(leaf) || leaf === 'usage') return 'usage';
  if (/^instances\/[^/]+\/credentials$/.test(leaf)) return 'credential';
  if (/^instances\/[^/]+\/start$/.test(leaf)) return 'start';
  if (/^instances\/[^/]+\/stop$/.test(leaf)) return 'action';
  const m = /^instances\/([^/]+)$/.exec(leaf);
  if (m) return method === 'DELETE' ? 'action' : `poll:${m[1]}`;
  if (/^(instances|volumes)$/.test(leaf) && method === 'POST') return 'start';
  if (/^volumes\/[^/]+$/.test(leaf) && method === 'DELETE') return 'action';
  return 'read';
}

function allowFor(leaf) {
  if (leaf === 'instances') return 'GET, POST, OPTIONS';
  if (leaf === 'quotes') return 'POST, OPTIONS';
  if (/^instances\/[^/]+$/.test(leaf)) return 'GET, DELETE, OPTIONS';
  if (/^instances\/[^/]+\/(stop|start)$/.test(leaf)) return 'POST, OPTIONS';
  if (/^volumes\/[^/]+$/.test(leaf)) return 'GET, DELETE, OPTIONS';
  return 'GET, OPTIONS';
}

function list(res, items, url, headers, mapFn) {
  const limit = Math.min(100, Math.max(1, Number(url.searchParams.get('limit') || 20)));
  const after = url.searchParams.get('after');
  let start = 0;
  if (after) {
    const idx = items.findIndex((x) => x.id === after);
    if (idx < 0) return send(res, 400, err('validation_error', 'after must be an id from this list.'), headers);
    start = idx + 1;
  }
  const page = items.slice(start, start + limit);
  return send(res, 200, { object: 'list', data: page.map(mapFn), has_more: start + limit < items.length, first_id: page[0]?.id ?? null, last_id: page.at(-1)?.id ?? null }, headers);
}

function lineView(l) {
  const computeMicro = l.billed_status === 'running' ? Math.min(l.micro, roundDiv(prices.compute * l.durMs, HOUR_MS)) : 0;
  const v = {
    id: l.id, object: 'compute.charge', instance_id: l.instId, type: l.type, billed_status: l.billed_status,
    period_start_at: l.period_start_at, period_end_at: l.period_end_at, seconds: l.seconds,
    amount_dzd: servedText(l.micro), compute_dzd: servedText(computeMicro), disk_dzd: servedText(l.micro - computeMicro),
    rates: { per_hour_dzd: servedRaw(l.rateMicro) }, trigger: 'billing_run',
  };
  if (S.opts.chargeMs) v.duration_ms = l.durMs;
  return v;
}

function validCreate(v) {
  const allowed = ['type', 'name', 'gpu_type', 'gpu_count', 'template', 'container_disk_gb', 'auto_terminate_after_minutes'];
  if (!v || Object.keys(v).some((k) => !allowed.includes(k))) return false;
  if (v.type !== 'gpu' || typeof v.name !== 'string' || v.name.length > 50) return false;
  if (typeof v.gpu_type !== 'string' || typeof v.container_disk_gb !== 'number') return false;
  return v.auto_terminate_after_minutes == null || (Number.isInteger(v.auto_terminate_after_minutes) && v.auto_terminate_after_minutes >= 1);
}

async function handleCreate(req, res, ctx) {
  const { role, info, acct, auth, body } = ctx;
  const idemHeader = req.headers['idempotency-key'];
  res.entry.idem = idemHeader ?? null;
  if (!idemHeader || !IDEM_RE.test(idemHeader)) {
    const t = take(acct, 'start');
    if (t.over) return limited(res, t);
    return send(res, 400, err('idempotency_key_required', 'Send an Idempotency-Key header of 1 to 128 letters, digits, - or _.'), t.headers);
  }
  const v = parseJson(body).value;
  if (!validCreate(v)) {
    const t = take(acct, 'start');
    if (t.over) return limited(res, t);
    return send(res, 400, err('validation_error', 'The request body is not a valid instance create.'), t.headers);
  }
  res.entry.name = v.name;
  const slot = `${auth}|${idemHeader}`;
  const hash = crypto.createHash('sha256').update(toJson(v)).digest('hex');
  const prior = S.idem.get(slot);
  if (prior) {
    const t = take(acct, 'read');
    if (t.over) return limited(res, t);
    if (prior.hash !== hash) return send(res, 422, err('idempotency_key_reused', 'This Idempotency-Key was used with another request body.'), t.headers);
    if (prior.inProgress) return send(res, 409, err('duplicate_request', 'A request with this Idempotency-Key is in progress. Try again in a moment.'), { ...t.headers, ...retrySoon });
    return send(res, 201, view(S.instances.get(prior.instId)), { ...t.headers, 'Idempotent-Replayed': 'true' });
  }
  const t = take(acct, 'start');
  if (t.over) return limited(res, t);
  if (!gpuTypes().some((g) => g.id === v.gpu_type && g.offered)) return send(res, 400, err('invalid_gpu', 'This GPU type is not offered.'), t.headers);
  if ((S.startLock[acct] || 0) > nowMs()) return send(res, 429, busyBody(), { ...t.headers, ...retrySoon });
  S.startLock[acct] = nowMs() + ENGINE_MS;
  S.idem.set(slot, { hash, inProgress: true });
  await sleep(ENGINE_MS);
  const refusal = createRefusal(role, info.cap, v.name);
  if (refusal) {
    S.idem.delete(slot);
    return send(res, 402, refusal, t.headers);
  }
  const inst = newInstance({ acct, role, name: v.name, minutes: v.auto_terminate_after_minutes ?? null, gpuType: v.gpu_type, template: v.template, disk: v.container_disk_gb });
  inst.transitions.push({ at: nowMs() + PENDING_MS, to: 'running' });
  S.idem.set(slot, { hash, inProgress: false, instId: inst.id });
  return send(res, 201, view(inst), t.headers);
}

function createRefusal(role, cap, name) {
  if (cap != null && usedMicro(role) >= cap) {
    S.refusals.push({ role, op: 'create', why: 'cap', name });
    return capBody();
  }
  const short = lookAheadShort(role, cap);
  if (short) {
    S.refusals.push({ role, op: 'create', why: 'look-ahead', name, ...short });
    return capBody();
  }
  const acct = roleInfo(role).acct;
  const pendingOthers = [...S.instances.values()].filter((x) => x.acct === acct && x.status === 'pending').length;
  if (S.balanceMicro - prices.hold < prices.hold * pendingOthers) {
    return err('insufficient_balance', 'The balance does not cover the first-hour hold of this instance. Top up, then try again.', 'billing_error');
  }
  return null;
}

function sendLimits(res, role, info, acct, headers) {
  const live = [...S.instances.values()].filter((i) => i.acct === acct && ['pending', 'running'].includes(i.status)).length;
  return send(res, 200, {
    object: 'compute.limits', max_live_instances: S.opts.maxLive, live_instances: live, max_network_volumes: 5, network_volumes: 0,
    consent: { accepted: true, countries: ['CA', 'US', 'FR'] }, top_up_ready: true, access_restricted: false,
    balance_dzd: servedBalance(), ssh_key_set: true, idempotency_window_hours: 24,
    spending_cap_dzd: info.cap == null ? null : servedRaw(info.cap), spending_cap_used_dzd: servedRaw(usedMicro(role)),
  }, headers);
}

function sendQuote(res, body, headers) {
  const v = parseJson(body).value;
  const allowed = ['type', 'gpu_type', 'gpu_count', 'container_disk_gb', 'volume_disk_gb'];
  if (!v || Object.keys(v).some((k) => !allowed.includes(k)) || v.type !== 'gpu' || typeof v.container_disk_gb !== 'number') {
    return send(res, 400, err('validation_error', 'The request body is not a valid quote.'), headers);
  }
  if (!gpuTypes().some((g) => g.id === v.gpu_type && g.offered)) return send(res, 400, err('invalid_gpu', 'This GPU type is not offered.'), headers);
  return send(res, 200, {
    object: 'compute.quote', container_disk_gb: v.container_disk_gb,
    compute_per_hour_dzd: servedRaw(prices.compute), running_disk_per_hour_dzd: servedRaw(prices.disk),
    running_per_hour_dzd: servedRaw(prices.run), stopped_per_hour_dzd: servedRaw(prices.stop), first_hour_hold_dzd: servedRaw(prices.hold),
  }, headers);
}

function sendUsage(res, url, acct, headers) {
  const st = url.searchParams.get('start_time');
  const en = url.searchParams.get('end_time');
  if (!TIME_RE.test(st || '') || !TIME_RE.test(en || '')) return send(res, 400, err('validation_error', 'start_time and end_time are Unix seconds.'), headers);
  const ls = S.lines.filter((l) => l.acct === acct && l.period_start_at >= Number(st) && l.period_start_at <= Number(en));
  const charges = ls.filter((l) => l.type === 'charge').reduce((a, l) => a + l.micro, 0);
  const credits = ls.filter((l) => l.type === 'credit').reduce((a, l) => a + l.micro, 0);
  return send(res, 200, {
    object: 'compute.usage', start_time: Number(st), end_time: Number(en),
    totals: { charges_dzd: servedText(charges), credits_dzd: servedText(credits), total_dzd: servedText(charges - credits) },
  }, headers);
}

function sendInstanceList(res, url, acct, headers) {
  const name = url.searchParams.get('name');
  const status = url.searchParams.get('status');
  if (name != null && name.length > 50) return send(res, 400, err('validation_error', 'name is at most 50 characters.'), headers);
  if (status != null && !['pending', 'running', 'stopped', 'terminating', 'terminated', 'failed'].includes(status)) {
    return send(res, 400, err('validation_error', 'status is not a filter value.'), headers);
  }
  let items = [...S.instances.values()].filter((i) => i.acct === acct);
  if (name != null) items = items.filter((i) => i.name === name || (S.opts.leakDecoy && i.name === DECOY_NAME));
  if (status != null) items = items.filter((i) => i.status === status);
  items.sort((a, b) => b.seq - a.seq);
  return list(res, items, url, headers, view);
}

function sendCharges(res, url, id, headers) {
  const st = url.searchParams.get('start_time');
  const en = url.searchParams.get('end_time');
  if ((st != null && !TIME_RE.test(st)) || (en != null && !TIME_RE.test(en))) return send(res, 400, err('validation_error', 'start_time and end_time are Unix seconds.'), headers);
  let ls = S.lines.filter((l) => l.instId === id);
  if (st != null) ls = ls.filter((l) => l.period_start_at >= Number(st));
  if (en != null) ls = ls.filter((l) => l.period_start_at <= Number(en));
  ls = ls.slice().sort((a, b) => b.seq - a.seq);
  return list(res, ls, url, headers, lineView);
}

async function stopInstance(res, i, headers) {
  const isSecond = i.name.endsWith('-f2');
  if (isSecond && (S.opts.e2Delay === 'stop' || S.opts.e2Stop503)) await sleep(300);
  if (isSecond && S.opts.e2Stop503 && ['terminating', 'terminated'].includes(i.status)) {
    S.e2Stop503Sent += 1;
    return send(res, 503, err('compute_temporarily_unavailable', 'The service is temporarily unavailable. Try again later.', 'api_error'), headers);
  }
  if (i.status === 'stopped' || i.transitions.some((x) => x.to === 'stopped')) return send(res, 200, view(i), headers);
  if (i.status !== 'running') return send(res, 409, err('invalid_instance_state', `The instance is ${i.status}; it cannot be stopped now.`), headers);
  i.transitions.push({ at: nowMs() + STOP_MS, to: 'stopped' });
  return send(res, 200, view(i), headers);
}

async function startInstance(res, i, ctx, headers) {
  const { role, info, acct } = ctx;
  if (['pending', 'running'].includes(i.status)) return send(res, 200, view(i), headers);
  if (i.status !== 'stopped') return send(res, 409, err('invalid_instance_state', `The instance is ${i.status}; it cannot be started.`), headers);
  if (i.transitions.length) return send(res, 200, view(i), headers);
  if ((S.startLock[acct] || 0) > nowMs()) return send(res, 429, busyBody(), { ...headers, ...retrySoon });
  if (info.cap != null && usedMicro(role) >= info.cap) {
    S.refusals.push({ role, op: 'start', why: 'cap', name: i.name });
    return send(res, 402, capBody(), headers);
  }
  const short = lookAheadShort(role, info.cap, i.id);
  if (short) {
    S.refusals.push({ role, op: 'start', why: 'look-ahead', name: i.name, ...short });
    return send(res, 402, capBody(), headers);
  }
  S.startLock[acct] = nowMs() + ENGINE_MS;
  await sleep(ENGINE_MS);
  setStatus(i, 'stopped');
  i.status = 'pending';
  i.lastBilledMs = null;
  i.transitions.push({ at: nowMs() + START_MS, to: 'running' });
  return send(res, 200, view(i), headers);
}

async function deleteInstance(res, i, headers) {
  if (i.name.endsWith('-f2') && S.opts.e2Delay === 'delete') await sleep(300);
  if (['terminating', 'terminated', 'failed'].includes(i.status)) return send(res, 200, view(i), headers);
  if (S.opts.stuckSuffix && i.name.endsWith(S.opts.stuckSuffix)) return send(res, 200, view(i), headers);
  terminate(i);
  return send(res, 200, view(i), headers);
}

async function handleInstance(res, url, method, leaf, ctx, headers) {
  const m = /^instances\/([^/]+)(?:\/(stop|start|credentials|charges))?$/.exec(leaf);
  if (!m) return send(res, 404, err('not_found', 'Unknown path.'), headers);
  const [, id, sub] = m;
  if (!ID_RE.test(id)) return send(res, 400, err('validation_error', 'The instance id is not valid.'), headers);
  const i = S.instances.get(id);
  if (!i || i.acct !== ctx.acct) return send(res, 404, err('not_found', 'No instance with this id.'), headers);
  if (!sub && method === 'GET') return send(res, 200, view(i), headers);
  if (sub === 'credentials') return send(res, 200, { object: 'compute.credentials', kind: 'jupyter', value: credentialValue }, headers);
  if (sub === 'charges') return sendCharges(res, url, id, headers);
  if (sub === 'stop') return stopInstance(res, i, headers);
  if (sub === 'start') return startInstance(res, i, ctx, headers);
  return deleteInstance(res, i, headers);
}

async function handleCompute(req, res, url, ctx) {
  const { method, leaf, acct, body } = ctx;
  if (leaf === 'instances' && method === 'POST') return handleCreate(req, res, ctx);
  const cls = rateClass(method, leaf);
  const t = take(acct, cls);
  if (cls.startsWith('poll:')) {
    const read = take(acct, 'read');
    if (read.over) return limited(res, read);
  }
  if (t.over) return limited(res, t);
  const headers = t.headers;
  if (leaf === 'limits') return sendLimits(res, ctx.role, ctx.info, acct, headers);
  if (leaf === 'gpu-types') {
    const include = url.searchParams.get('include');
    if (include != null && include !== 'availability') return send(res, 400, err('validation_error', 'include accepts availability.'), headers);
    return send(res, 200, { object: 'list', data: gpuTypes() }, headers);
  }
  if (leaf === 'templates') return send(res, 200, { object: 'list', data: TEMPLATES }, headers);
  if (leaf === 'quotes') return sendQuote(res, body, headers);
  if (leaf === 'usage') return sendUsage(res, url, acct, headers);
  if (leaf === 'volumes') return send(res, 200, { object: 'list', data: [], has_more: false, first_id: null, last_id: null }, headers);
  const vol = /^volumes\/([^/]+)$/.exec(leaf);
  if (vol) {
    if (!VOL_RE.test(vol[1])) return send(res, 400, err('validation_error', 'The volume id is not valid.'), headers);
    return send(res, 404, err('network_volume_not_found', 'No network volume with this id.'), headers);
  }
  if (leaf === 'instances') return sendInstanceList(res, url, acct, headers);
  return handleInstance(res, url, method, leaf, ctx, headers);
}

function sendBalance(res, auth, role) {
  const cors = { 'Access-Control-Allow-Origin': '*' };
  if (!auth) return send(res, 401, err('missing_api_key', 'An API key is required.', 'authentication_error'), cors);
  if (role !== 'model') return send(res, 401, err('invalid_api_key', 'The API key provided is invalid or has been deactivated.', 'authentication_error'), cors);
  return send(res, 200, { balance_dzd: servedBalance() }, cors);
}

async function handle(req, res) {
  const url = new URL(req.url, 'http://127.0.0.1');
  const p = url.pathname;
  const method = req.method;
  const body = await readBody(req);
  const auth = (req.headers.authorization || '').replace(/^Bearer\s+/i, '');
  const role = auth ? roleOf(auth) : undefined;
  const info = role ? roleInfo(role) : undefined;
  res.entry = { role: auth ? (role ?? '?') : '-', method, path: p, status: null, idem: null, name: null };
  S.log.push(res.entry);
  if (p === '/v1/user/balance') return sendBalance(res, auth, role);
  if (!p.startsWith('/v1/compute/')) return send(res, 404, err('not_found', 'Unknown path.'));
  const leaf = p.slice('/v1/compute/'.length);
  const allow = allowFor(leaf);
  if (method === 'OPTIONS') return send(res, 204, undefined, { Allow: allow });
  if (!allow.split(', ').includes(method)) return send(res, 405, err('method_not_allowed', `This path accepts ${allow}.`), { Allow: allow });
  const write = (method === 'POST' && leaf !== 'quotes') || method === 'DELETE';
  if (write && req.headers.cookie) return send(res, 403, err('forbidden_origin', 'Write requests with a browser session are not accepted on this API.', 'permission_error'));
  if (!auth) return send(res, 401, err('missing_api_key', 'An API key is required.', 'authentication_error'));
  if (!info || info.off) return send(res, 401, err('invalid_api_key', 'The API key provided is invalid or has been deactivated.', 'authentication_error'));
  if (info.kind !== 'compute') return send(res, 403, err('compute_key_required', 'This endpoint takes a compute API key.', 'permission_error'));
  if (write && !info.write) return send(res, 403, err('compute_scope_insufficient', 'This key does not have write access to instances.', 'permission_error'));
  return handleCompute(req, res, url, { method, leaf, role, info, acct: info.acct, auth, body });
}

export function startMock() {
  prices = drawPrices();
  roleAuth = Object.fromEntries(ROLES.map((role) => [role, `mock_${hex(6)}_${letters(12)}`]));
  credentialValue = `cred_${letters(20)}`;
  reset();
  return new Promise((resolve) => {
    server = http.createServer((req, res) => {
      handle(req, res).catch(() => {
        if (!res.headersSent) send(res, 500, err('internal_error', 'The request did not complete.', 'api_error'));
      });
    });
    server.listen(0, '127.0.0.1', () => {
      timer = setInterval(step, 100);
      resolve({ port: server.address().port });
    });
  });
}

export function stopMock() {
  clearInterval(timer);
  timer = null;
  if (!server) return Promise.resolve();
  const s = server;
  server = null;
  s.closeAllConnections();
  return new Promise((resolve) => { s.close(() => resolve()); });
}
