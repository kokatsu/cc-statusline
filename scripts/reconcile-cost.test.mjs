import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const before = '2030-01-01T14:59:59Z';
const after = '2030-01-01T15:00:01Z';
const cli = fileURLToPath(new URL('./reconcile-cost.mjs', import.meta.url));

function message(output, model = 'A') {
  return { timestamp: before, requestId: 'r', message: { id: 'm', model, usage: {
    input_tokens: 2, output_tokens: output, cache_read_input_tokens: 0, cache_creation_input_tokens: 0,
  } } };
}

function event(output, extra = {}) {
  return { 'session.id': 's', 'event.timestamp': after, model: 'A', input_tokens: 2, output_tokens: output,
    cache_read_tokens: 0, cache_creation_tokens: 0, cost_usd: 1, ...extra };
}

async function report(t, messages, events, { nested = [], tail = '', invalid = false } = {}) {
  const dir = await mkdtemp(join(tmpdir(), 'reconcile-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const transcript = join(dir, 's.jsonl');
  const telemetry = join(dir, 'api_request.jsonl');
  const lines = rows => rows.map(row => JSON.stringify(row)).join('\n') + '\n';
  await writeFile(transcript, lines(messages) + tail);
  if (nested.length) {
    await mkdir(join(dir, 's', 'subagents', 'workflows'), { recursive: true });
    await writeFile(join(dir, 's', 'subagents', 'workflows', 'child.jsonl'), lines(nested));
  }
  await writeFile(telemetry, lines(events));
  const result = spawnSync(process.execPath, [cli, '--telemetry', telemetry, '--timezone', 'Asia/Tokyo', transcript], { encoding: 'utf8' });
  assert.ifError(result.error);
  if (invalid) {
    assert.equal(result.status, 1);
    assert.match(result.stderr, /Invalid JSON on line/);
    return;
  }
  assert.equal(result.status, 0, result.stderr);
  return result.stdout.trimEnd().split('\n').slice(1);
}

test('replays remain one request across files, row order and midnight', async t => {
  const full = message(100), partial = message(8);
  const duplicate = event(1, { input_tokens: 9 });
  const events = [event(100), duplicate, duplicate, event(1, { input_tokens: 3, cost_usd: 0.5 }), event(4, { 'session.id': 'other' })];
  for (const rows of [[full, partial], [partial, full]]) {
    assert.deepEqual(await report(t, rows, events, { nested: [partial], tail: '\n{"partial":' }),
      ['1,2030-01-02,unknown,1,0,2,1,0.50000000,0']);
  }
});

test('only compatible missing fields and partial outputs create uncertainty', async t => {
  const partial = message(5);
  const incomplete = message(undefined, 'B');
  incomplete.requestId = 'r2';
  const events = [event(100), event(15, { model: 'B' }), event(15, { model: 'C' }),
    event(100, { model: 'B', input_tokens: 5 })];
  assert.deepEqual(await report(t, [partial, incomplete], events), ['1,2030-01-02,unknown,0,0,2,2,2.00000000,0']);
});

test('a completed response matches only its recorded output count', async t => {
  const completed = message(8);
  completed.message.stop_reason = 'end_turn';
  for (const rows of [[completed], [message(3), completed], [completed, message(3)], [message(undefined), completed]]) {
    assert.deepEqual(await report(t, rows, [event(8), event(100, { cost_usd: 0.25 })]),
      ['1,2030-01-02,unknown,1,0,0,1,0.25000000,0']);
  }
});

test('an event equal to a replayed partial count cannot match a different final count', async t => {
  const completed = message(8);
  completed.message.stop_reason = 'end_turn';
  for (const rows of [[message(3), completed], [completed, message(3)]]) {
    assert.deepEqual(await report(t, rows, [event(8), event(3, { cost_usd: 0.25 })]),
      ['1,2030-01-02,unknown,1,0,0,1,0.25000000,0']);
  }
});

test('unpriced events count on matched and event-only paths', async t => {
  const events = [event(100, { cost_usd: undefined }), event(1, { model: 'C', cost_usd: null }),
    event(1, { model: 'D', cost_usd: 0.25 })];
  assert.deepEqual(await report(t, [message(100)], events), ['1,2030-01-02,unknown,1,0,0,2,0.25000000,1']);
});

test('a complete malformed line is reported even at the end of a file', async t => {
  await report(t, [], [], { tail: '{broken}\n', invalid: true });
});

test('known prices are summed before rounding at the CSV precision', async t => {
  const events = [event(1, { cost_usd: 0.000000005 }), event(2, { cost_usd: '0.000000005' }),
    event(3, { cost_usd: 0 })];
  assert.deepEqual(await report(t, [], events), ['1,2030-01-02,unknown,0,0,0,3,0.00000001,0']);
});
