// Compare received Claude Code api_request events against local transcripts.
import { createReadStream } from 'node:fs';
import { glob } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { parseArgs } from 'node:util';

const tolerance = 5 * 60_000;

async function* rows(path, reviver) {
  const stream = createReadStream(path, { encoding: 'utf8' });
  let pending = '';
  let number = 0;
  for await (const chunk of stream) {
    const lines = (pending + chunk).split('\n');
    pending = lines.pop();
    for (const line of lines) {
      number++;
      const text = line.replace(/^\0+/, '').trim();
      if (!text) continue;
      try {
        yield JSON.parse(text, reviver);
      } catch {
        throw new Error(`Invalid JSON on line ${number} of ${basename(path)}`);
      }
    }
  }
  // An active writer can leave a partial final record visible until its next write.
  let last;
  try { last = JSON.parse(pending.replace(/^\0+/, ''), reviver); } catch { return; }
  yield last;
}

function timestamp(value) {
  if (typeof value !== 'string' || !/(?:Z|[+-]\d\d:\d\d)$/i.test(value) || !Number.isFinite(Date.parse(value))) {
    throw new Error('Expected an ISO timestamp with a UTC offset');
  }
  return Date.parse(value);
}

function signature(model, usage, read, create) {
  const tokens = ['input_tokens', 'output_tokens', read, create].map(key =>
    Number.isSafeInteger(usage[key]) && usage[key] >= 0 ? usage[key] : null);
  return [typeof model === 'string' ? model : null, ...tokens];
}

async function transcript(main, session) {
  const requests = new Map();
  const snapshots = [];
  let start;
  const nested = join(dirname(main), session, 'subagents');
  const paths = [main];
  for await (const path of glob('**/*.jsonl', { cwd: nested })) paths.push(join(nested, path));
  for (const path of paths) {
    for await (const row of rows(path)) {
      if (path === main && row.type === 'cost-state' && row.sessionId === session &&
          Number.isSafeInteger(row.startTime)) start = row.startTime;
      const msg = row.message;
      if (!msg?.usage || msg.model === '<synthetic>') continue;
      const time = timestamp(row.timestamp);
      const key = msg.id && row.requestId ? JSON.stringify([msg.id, row.requestId]) : Symbol();
      let request = requests.get(key);
      if (!request) {
        request = { time, events: 0 };
        requests.set(key, request);
      }
      request.time = Math.max(request.time, time);
      const fields = signature(msg.model, msg.usage, 'cache_read_input_tokens', 'cache_creation_input_tokens');
      const unfinished = msg.stop_reason == null;
      if (!unfinished) {
        request.finalOutputs ??= new Set();
        request.finalOutputs.add(fields[2]);
      }
      snapshots.push({ request, time, unfinished, fields });
    }
  }
  return { start, requests, snapshots: snapshots.sort((a, b) => a.time - b.time) };
}

// A smaller recorded output can be a partial streaming snapshot.
function match(snapshot, event) {
  const output = event.fields[2];
  const finals = snapshot.request.finalOutputs;
  if (snapshot.unfinished && output != null && finals && !finals.has(null) && !finals.has(output)) return null;
  let result = 'exact';
  for (const [i, value] of snapshot.fields.entries()) {
    const other = event.fields[i];
    if (value == null || other == null) result = 'possible';
    else if (value !== other) {
      if (i !== 2 || !snapshot.unfinished || value > other) return null;
      result = 'possible';
    }
  }
  return result;
}

// Keep the export's decimal precision until the daily sum is rounded for CSV.
function amount(value) {
  if (value == null) return null;
  const parts = /^(\d+)(?:\.(\d+))?(?:e([+-]?\d+))?$/i.exec(value);
  if (!parts || !Number.isFinite(Number(value))) throw new Error('Invalid event cost');
  const [, whole, fraction = '', exponent = 0] = parts;
  if (Number(value) === 0) return { units: 0n, scale: 0 };
  return { units: BigInt(whole + fraction), scale: fraction.length - Number(exponent) };
}

function add(sum, cost) {
  const scale = Math.max(sum.scale, cost.scale);
  sum.units = sum.units * 10n ** BigInt(scale - sum.scale) + cost.units * 10n ** BigInt(scale - cost.scale);
  sum.scale = scale;
}

function formatUsd(sum) {
  const divisor = 10n ** BigInt(sum.scale - 8);
  let rounded = sum.units / divisor;
  const twiceRemainder = 2n * (sum.units % divisor);
  if (twiceRemainder > divisor || (twiceRemainder === divisor && rounded % 2n)) rounded++;
  const digits = rounded.toString().padStart(9, '0');
  return digits.slice(0, -8) + '.' + digits.slice(-8);
}

function summarize({ requests, snapshots, start }, events, day) {
  const groups = new Map();
  function bucket(time) {
    const period = start == null ? 'unknown' : time < start ? 'before' : 'since';
    const key = [day.format(time), period].join(',');
    if (!groups.has(key)) groups.set(key, { matched: 0, transcript_only: 0, ambiguous: 0,
      event_only: 0, usd: { units: 0n, scale: 8 }, event_only_unpriced: 0 });
    return groups.get(key);
  }

  let first = 0;
  for (const event of events.sort((a, b) => a.time - b.time)) {
    while (first < snapshots.length && snapshots[first].time < event.time - tolerance) first++;
    const candidates = new Map();
    for (let i = first; i < snapshots.length && snapshots[i].time <= event.time + tolerance; i++) {
      const snap = snapshots[i];
      const kind = match(snap, event);
      if (kind && candidates.get(snap.request) !== 'exact') candidates.set(snap.request, kind);
    }
    for (const request of candidates.keys()) request.events++;
    event.candidates = candidates;
  }

  for (const event of events) {
    const counts = bucket(event.time);
    const [candidate] = event.candidates;
    if (event.duplicate) counts.ambiguous++;
    else if (!candidate) {
      counts.event_only++;
      if (event.usd == null) counts.event_only_unpriced++;
      else add(counts.usd, event.usd);
    } else if (event.candidates.size === 1 && candidate[1] === 'exact' && candidate[0].events === 1) counts.matched++;
    else counts.ambiguous++;
  }
  for (const request of requests.values()) if (!request.events) bucket(request.time).transcript_only++;
  return groups;
}

async function main() {
  const { values, positionals } = parseArgs({ allowPositionals: true, options: {
    telemetry: { type: 'string' }, timezone: { type: 'string' }, help: { type: 'boolean' },
  } });
  const usage = 'Usage: node scripts/reconcile-cost.mjs --telemetry API_REQUEST_JSONL [--timezone IANA_ZONE] MAIN_JSONL...';
  if (values.help) { console.log(usage); return; }
  if (!values.telemetry || !positionals.length) throw new Error(usage);
  const day = new Intl.DateTimeFormat('en-CA', { timeZone: values.timezone, year: 'numeric', month: '2-digit', day: '2-digit' });
  const sessions = new Map();
  for (const path of positionals) {
    const id = basename(path, '.jsonl');
    if (sessions.has(id)) throw new Error('Each transcript must identify a different session');
    sessions.set(id, { path, events: [], seen: new Map() });
  }
  const keepCostText = (key, value, context) =>
    key === 'cost_usd' && typeof value === 'number' ? context.source : value;
  for await (const row of rows(values.telemetry, keepCostText)) {
    const session = sessions.get(row['session.id']);
    if (!session) continue;
    const usd = amount(row.cost_usd);
    const event = { usd, time: timestamp(row['event.timestamp']), fields: signature(row.model, row, 'cache_read_tokens', 'cache_creation_tokens') };
    const key = JSON.stringify([row['event.timestamp'], event.fields, row.query_source, row['prompt.id']]);
    const previous = session.seen.get(key);
    if (previous) previous.duplicate = event.duplicate = true;
    session.seen.set(key, event);
    session.events.push(event);
  }
  console.log('session,date,cost_period,matched,transcript_only,ambiguous,event_only,event_only_usd,event_only_unpriced');
  let n = 0;
  for (const [id, session] of sessions) {
    n++;
    const groups = summarize(await transcript(session.path, id), session.events, day);
    for (const key of [...groups.keys()].sort()) {
      const c = groups.get(key);
      console.log([n, key, c.matched, c.transcript_only, c.ambiguous, c.event_only, formatUsd(c.usd), c.event_only_unpriced].join(','));
    }
  }
}

main().catch(error => { console.error(error.message); process.exitCode = 1; });
