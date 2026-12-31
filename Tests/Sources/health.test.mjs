import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { syncAppleHealth } from '../../SourceTools/health/apple-health-sync.mjs';
import { readHealthExport } from '../../SourceTools/health/apple-health-export-reader.mjs';
import { captureSourceBundle, ingestBatch, initSchema, openStore, validateIntakeBundle, verifyStore } from '../../SourceTools/health/vita-store.mjs';
import { readPrivateArchive } from '../../SourceTools/health/vita-catalog.mjs';
import { reconcileHealthExport } from '../../SourceTools/health/apple-health-reconcile.mjs';

function healthBundle() {
  return {
    schema_version: 1,
    batch_id: 'batch-hk-20260829-010203-abcdef123456',
    received_at: '2026-08-29T01:02:03.000Z',
    source_title: 'Vita 健康桥 HealthKit 增量导出',
    events: [{
      schema_version: 1,
      id: 'evt-hk-daily-steps-20260828',
      event_type: 'measurement',
      occurred_at: '2026-08-28T23:59:59.000+08:00',
      occurred_at_precision: 'day',
      recorded_at: '2026-08-29T00:00:00.000+08:00',
      source: { kind: 'device', title: 'Apple Health 步数', source_ref: 'HKQuantityTypeIdentifierStepCount' },
      device_context: {
        source_device: '测试设备名不得公开',
        source_app: '测试来源应用不得公开',
        start_time: '2026-08-28T00:00:00.000+08:00',
        end_time: '2026-08-28T23:59:59.000+08:00',
        aggregation_method: 'sum',
        sample_count: 12,
      },
      facts: [{ domain: 'body', name: '步数', metric_id: 'step_count', value: 6789, unit: '步', status: 'context', publish: true }],
      visibility: 'publishable',
      public_summary: { title: '步数', summary: 'Apple Health 按日汇总记录。', status: 'recorded' },
    }],
  };
}

function healthBundleWithEvents({ batchId, receivedAt, startIndex, count = 21 }) {
  const template = healthBundle().events[0];
  return {
    ...healthBundle(),
    batch_id: batchId,
    received_at: receivedAt,
    events: Array.from({ length: count }, (_, offset) => {
      const index = startIndex + offset;
      return {
        ...template,
        id: `evt-hk-daily-steps-20260828-${String(index).padStart(3, '0')}`,
        facts: [{ ...template.facts[0], value: 6_000 + index }],
      };
    }),
  };
}

function sleepBundle({ receivedAt, suffix, value, count = 1 }) {
  const base = healthBundle();
  return {
    ...base, batch_id: `batch-hk-sleep-${suffix}`, received_at: receivedAt,
    events: Array.from({ length: count }, (_, index) => ({
      ...base.events[0], id: `evt-hk-daily-sleep-202608${String(index + 1).padStart(2, '0')}`,
      event_type: 'sleep', sleep_date_basis: 'wake_date',
      occurred_at: `2026-08-${String(index + 1).padStart(2, '0')}T07:00:00Z`,
      recorded_at: `2026-08-${String(index + 1).padStart(2, '0')}T07:00:00Z`,
      source: { kind: 'device', title: 'Apple Health 睡眠汇总', source_ref: 'HKCategoryTypeIdentifierSleepAnalysis' },
      device_context: { ...base.events[0].device_context, aggregation_method: 'duration', sample_count: value * 10,
        start_time: `2026-08-${String(index + 1).padStart(2, '0')}T00:00:00Z`, end_time: `2026-08-${String(index + 1).padStart(2, '0')}T07:00:00Z` },
      facts: [{ domain: 'sleep', name: '睡眠时长', metric_id: 'sleep_duration', value, unit: '小时', status: 'context', publish: true }],
    })),
  };
}

async function setup() {
  const root = await mkdtemp(path.join(os.tmpdir(), 'vita-apple-health-test-'));
  const privateRoot = path.join(root, 'private-data');
  const inboxPath = path.join(root, 'VitaHealthInbox');
  const outputPath = path.join(root, 'data', 'archive-index.json');
  const backupRoot = path.join(root, 'private-backups');
  await mkdir(privateRoot, { recursive: true });
  await mkdir(inboxPath, { recursive: true });
  const db = openStore(path.join(privateRoot, 'vita.sqlite'));
  initSchema(db);
  return { root, privateRoot, inboxPath, outputPath, backupRoot, db };
}

test('imports a HealthKit export once, preserves raw evidence, without generating a public index', async (t) => {
  const context = await setup();
  t.after(async () => {
    context.db.close();
    await rm(context.root, { recursive: true, force: true });
  });
  const filePath = path.join(context.inboxPath, 'vita-health-20260829-010203-001-abcdef12.json');
  await writeFile(filePath, `${JSON.stringify(healthBundle(), null, 2)}\n`);

  const first = await syncAppleHealth({
    ...context,
    workspaceRoot: context.root,
    clinicalReviewDocument: null,
    now: '2026-08-29T09:10:00+08:00',
  });
  assert.equal(first.status, 'current');
  assert.equal(first.imported_now, 1);
  assert.equal(first.events_imported_now, 1);

  const archivedEvent = JSON.parse(await readFile(path.join(context.privateRoot, 'events', '2026', '08', '28', 'evt-hk-daily-steps-20260828.json'), 'utf8'));
  assert.match(archivedEvent.source.original_path, /^private-data\/source-bundles\/sha256\//);
  assert.match(archivedEvent.source.sha256, /^[a-f0-9]{64}$/);

  await assert.rejects(readFile(context.outputPath), { code: 'ENOENT' });

  const second = await syncAppleHealth({
    ...context,
    workspaceRoot: context.root,
    clinicalReviewDocument: null,
    now: '2026-08-29T10:10:00+08:00',
  });
  assert.equal(second.imported_now, 0);
  assert.equal(second.events_imported_now, 0);
  assert.equal(context.db.prepare('SELECT COUNT(*) AS count FROM health_events').get().count, 1);
  assert.equal((await readdir(path.join(context.privateRoot, 'receipts'), { recursive: true })).filter((name) => name.endsWith('.json')).length, 1);

  const statePath = path.join(context.privateRoot, 'apple-health-sync-state.json');
  const damagedAccounting = JSON.parse(await readFile(statePath, 'utf8'));
  damagedAccounting.processed_files[0].newly_inserted_count = 0;
  damagedAccounting.imported_event_count = 0;
  await writeFile(statePath, `${JSON.stringify(damagedAccounting, null, 2)}\n`);
  const reconciled = await syncAppleHealth({
    ...context,
    workspaceRoot: context.root,
    clinicalReviewDocument: null,
    now: '2026-08-29T10:20:00+08:00',
  });
  assert.equal(reconciled.imported_now, 0);
  assert.equal(reconciled.imported_event_count, 1);

  const repeatedBundle = { ...healthBundle(), batch_id: 'batch-hk-20260829-110203-fedcba654321', received_at: '2026-08-29T11:02:03.000Z' };
  await writeFile(path.join(context.inboxPath, 'vita-health-20260829-110203-001-fedcba65.json'), `${JSON.stringify(repeatedBundle)}\n`);
  const repeated = await syncAppleHealth({
    ...context,
    workspaceRoot: context.root,
    clinicalReviewDocument: null,
    now: '2026-08-29T11:10:00+08:00',
  });
  assert.equal(repeated.status, 'current');
  assert.equal(repeated.imported_now, 1);
  assert.equal(repeated.events_imported_now, 0);
  assert.equal(repeated.imported_file_count, 2);
  assert.equal(context.db.prepare('SELECT COUNT(*) AS count FROM health_events').get().count, 1);
  assert.equal((await readdir(path.join(context.privateRoot, 'receipts'), { recursive: true })).filter((name) => name.endsWith('.json')).length, 1);
});

test('reads the managed iCloud container and legacy inbox in one pass', async (t) => {
  const context = await setup();
  t.after(async () => {
    context.db.close();
    await rm(context.root, { recursive: true, force: true });
  });
  const managedInbox = path.join(context.root, 'managed', 'VitaHealthInbox');
  const legacyInbox = path.join(context.root, 'legacy', 'VitaHealthInbox');
  await mkdir(managedInbox, { recursive: true });
  await mkdir(legacyInbox, { recursive: true });
  await writeFile(path.join(managedInbox, 'vita-health-20260829-010203-001-abcdef12.json'), `${JSON.stringify(healthBundle())}\n`);
  await writeFile(path.join(legacyInbox, 'vita-health-20260829-020203-001-fedcba65.json'), `${JSON.stringify({
    ...healthBundle(),
    batch_id: 'batch-hk-20260829-020203-fedcba654321',
    received_at: '2026-08-29T02:02:03.000Z',
  })}\n`);

  const result = await syncAppleHealth({
    ...context,
    inboxPaths: [managedInbox, legacyInbox],
    workspaceRoot: context.root,
    clinicalReviewDocument: null,
    now: '2026-08-29T09:10:00+08:00',
  });
  assert.equal(result.status, 'current');
  assert.equal(result.imported_now, 2);
  assert.equal(result.events_imported_now, 1);
  assert.equal(result.imported_file_count, 2);
});

test('uses a unique backup timestamp for each newly archived export in one sync', async (t) => {
  const context = await setup();
  t.after(async () => {
    context.db.close();
    await rm(context.root, { recursive: true, force: true });
  });
  await writeFile(
    path.join(context.inboxPath, 'vita-health-20260829-010203-001-aabbccdd.json'),
    `${JSON.stringify(healthBundleWithEvents({
      batchId: 'batch-hk-20260829-010203-aabbccddeeff',
      receivedAt: '2026-08-29T01:02:03.000Z',
      startIndex: 1,
    }))}\n`,
  );
  await writeFile(
    path.join(context.inboxPath, 'vita-health-20260829-010203-002-eeff0011.json'),
    `${JSON.stringify(healthBundleWithEvents({
      batchId: 'batch-hk-20260829-010203-eeff00112233',
      receivedAt: '2026-08-29T01:02:03.000Z',
      startIndex: 22,
    }))}\n`,
  );

  const result = await syncAppleHealth({
    ...context,
    workspaceRoot: context.root,
    clinicalReviewDocument: null,
    now: '2026-08-29T09:10:00.000Z',
  });
  assert.equal(result.status, 'current');
  assert.equal(result.imported_now, 2);
  assert.equal(result.events_imported_now, 42);
  assert.equal((await readdir(context.backupRoot)).filter((name) => name.startsWith('vita-backup-')).length, 2);
});

test('stops at an invalid export without inserting partial health events', async (t) => {
  const context = await setup();
  t.after(async () => {
    context.db.close();
    await rm(context.root, { recursive: true, force: true });
  });
  const invalid = { ...healthBundle(), source_title: '未知导出器' };
  await writeFile(path.join(context.inboxPath, 'vita-health-20260829-010203-001-deadbeef.json'), `${JSON.stringify(invalid)}\n`);

  const result = await syncAppleHealth({
    ...context,
    workspaceRoot: context.root,
    clinicalReviewDocument: null,
    now: '2026-08-29T09:10:00+08:00',
  });
  assert.equal(result.status, 'attention');
  assert.equal(result.imported_now, 0);
  assert.equal(result.pending_file_count, 1);
  assert.equal(result.failed_file_count, 1);
  assert.equal(context.db.prepare('SELECT COUNT(*) AS count FROM health_events').get().count, 0);
  assert.equal(context.db.prepare('SELECT COUNT(*) AS count FROM source_evidence').get().count, 0);

  await assert.rejects(readFile(context.outputPath), { code: 'ENOENT' });
});

test('archives without app files, keeps unread exports pending, then retries without duplicates', async (t) => {
  const context = await setup();
  t.after(async () => {
    context.db.close();
    await rm(context.root, { recursive: true, force: true });
  });
  const firstPath = path.join(context.inboxPath, 'vita-health-20260829-010203-001-abcdef12.json');
  const secondPath = path.join(context.inboxPath, 'vita-health-20260829-020203-001-abcdef12.json');
  await writeFile(firstPath, JSON.stringify(healthBundle()));
  await writeFile(secondPath, JSON.stringify(healthBundleWithEvents({
    batchId: 'batch-hk-20260829-020203-abcdef123456', receivedAt: '2026-08-29T02:02:03.000Z', startIndex: 1, count: 1,
  })));
  const args = { ...context, workspaceRoot: context.root, outputPath: null, now: '2026-08-29T09:10:00.000Z' };
  const partial = await syncAppleHealth({ ...args, readExport: async (file) => {
    if (file === secondPath) throw Object.assign(new Error('not downloaded'), { code: 'ICLOUD_READ_TIMEOUT' });
    return readFile(file);
  } });
  assert.equal(partial.status, 'attention');
  assert.equal(partial.imported_now, 1);
  assert.equal(partial.pending_file_count, 1);
  assert.equal(partial.unscanned_file_count, 1);
  assert.equal(partial.failed_file_count, 1);
  assert.match(await readFile(path.join(context.root, '健康档案', '开始阅读.md'), 'utf8'), /共 1 条事件/);
  await assert.rejects(readFile(context.outputPath), { code: 'ENOENT' });
  const resumed = await syncAppleHealth({ ...args, now: '2026-08-29T10:10:00.000Z' });
  assert.equal(resumed.status, 'current');
  assert.equal(resumed.events_imported_now, 1);
  assert.equal(resumed.pending_file_count, 0);
  assert.equal(resumed.failed_file_count, 0);
  const replay = await syncAppleHealth(args);
  assert.equal(replay.events_imported_now, 0);
  assert.equal(replay.imported_now, 0);
  assert.equal(context.db.prepare('SELECT COUNT(*) AS count FROM health_events').get().count, 2);
});

function rawPulse() {
  const base = healthBundle();
  const start = '2026-08-29T00:00:00.000Z';
  const end = '2026-08-29T01:00:00.000Z';
  return {
    ...base, received_at: '2026-08-29T01:02:03.100Z',
    events: [{
      ...base.events[0], id: 'evt-hk-restingheartrate-' + 'a'.repeat(32),
      occurred_at: start, occurred_at_precision: 'exact', recorded_at: end,
      source: { kind: 'device', title: 'Apple Health 静息心率', source_ref: 'HKQuantityTypeIdentifierRestingHeartRate' },
      device_context: { ...base.events[0].device_context, start_time: start, end_time: end, aggregation_method: 'raw', sample_count: 1 },
      facts: [{ domain: 'body', name: '静息心率', metric_id: 'resting_heart_rate', value: 70, unit: '次/分钟', status: 'context', publish: false }],
      visibility: 'private',
    }],
  };
}

function retractPulse(sample, at) {
  const original = sample.events[0];
  return {
    ...sample, batch_id: 'batch-hk-withdrawal', received_at: at,
    events: [{
      ...original, id: 'evt-hk-delete-restingheartrate-' + 'a'.repeat(32),
      event_type: 'user_correction', occurred_at: at, recorded_at: at,
      facts: [], fact_corrections: [{ operation: 'retract', target_event_id: original.id, domain: 'body', name: '静息心率' }],
    }],
  };
}

async function localSync(t) {
  const c = await setup();
  t.after(async () => { c.db.close(); await rm(c.root, { recursive: true, force: true }); });
  const args = { ...c, workspaceRoot: c.root, outputPath: null, now: '2026-08-29T02:00:00.000Z' };
  const put = (suffix, value) => writeFile(path.join(c.inboxPath, `vita-health-20260829-010203-001-${suffix}.json`), JSON.stringify(value));
  return { ...args, put, sync: (opts) => syncAppleHealth({ ...args, ...opts }) };
}

for (const fractional of ['900', '100']) {
  test(`same-second withdrawal waits for its original despite filename order (.${fractional})`, async (t) => {
    const { put, sync, db } = await localSync(t);
    const original = rawPulse();
    await put('00000001', retractPulse(original, `2026-08-29T01:02:03.${fractional}Z`));
    const blocked = await sync();
    assert.equal(blocked.status, 'attention');
    assert.equal(blocked.pending_file_count, 1);
    assert.equal(blocked.events_imported_now, 0);
    await put('ffffffff', original);
    const result = await sync();
    assert.equal(result.status, 'current');
    assert.equal(result.events_imported_now, 2);
    assert.equal(result.failed_file_count, 0);
    assert.equal(readPrivateArchive(db).flatMap(e => e.effective_facts).length, 0);
    assert.equal((await sync()).imported_now, 0);
  });
}

test('same-second independent exports follow milliseconds without crossing a malformed file', async (t) => {
  const c = await localSync(t);
  const putBatch = (suffix, index, ms) => c.put(suffix, healthBundleWithEvents({
    batchId: 'batch-hk-order-' + index, receivedAt: `2026-08-29T01:02:03.${ms}Z`, startIndex: index, count: 1,
  }));
  await putBatch('11111111', 2, '300');
  await putBatch('22222222', 1, '200');
  await c.put('33333333', { invalid: true });
  await putBatch('44444444', 3, '100');
  const result = await c.sync();
  assert.equal(result.status, 'attention');
  assert.equal(result.pending_file_count, 2);
  const state = JSON.parse(await readFile(path.join(c.privateRoot, 'apple-health-sync-state.json'), 'utf8'));
  assert.deepEqual(state.processed_files.map(x => x.batch_id), ['batch-hk-order-1', 'batch-hk-order-2']);
});

test('same-second circular corrections stop without creating evidence or skipping ahead', async (t) => {
  const c = await localSync(t);
  const first = retractPulse(rawPulse(), '2026-08-29T01:02:03.100Z');
  const second = retractPulse(rawPulse(), '2026-08-29T01:02:03.200Z');
  second.batch_id = 'batch-hk-second';
  second.events[0].id = 'evt-hk-other-correction';
  first.events[0].fact_corrections[0].target_event_id = second.events[0].id;
  second.events[0].fact_corrections[0].target_event_id = first.events[0].id;
  await c.put('11111111', first);
  await c.put('22222222', second);
  const result = await c.sync();
  assert.equal(result.status, 'attention');
  assert.equal(result.pending_file_count, 2);
  assert.equal(result.failed_file_count, 1);
  assert.equal(c.db.prepare('SELECT COUNT(*) AS count FROM source_evidence').get().count, 0);
});

test('raw interval spanning export keeps the source and event times and waits for the interval to end', async (t) => {
  const c = await localSync(t);
  const sample = rawPulse();
  const e = sample.events[0];
  e.recorded_at = e.device_context.end_time = '2026-08-29T01:28:00.000Z';
  assert.throws(() => validateIntakeBundle(sample), /cannot be later/);
  await c.put('ffffffff', sample);
  const early = await c.sync({ now: '2026-08-29T01:10:00.000Z' });
  assert.equal(early.status, 'attention');
  assert.equal(early.events_imported_now, 0);
  const result = await c.sync();
  assert.equal(result.status, 'current');
  assert.equal(result.events_imported_now, 1);
  const stored = JSON.parse(c.db.prepare('SELECT payload_json FROM health_events WHERE id = ?').get(e.id).payload_json);
  assert.deepEqual({ ...stored, source: e.source }, e);
  const evidence = path.join(c.root, path.dirname(stored.source.original_path), 'originals/001.json');
  assert.equal(await readFile(evidence, 'utf8'), JSON.stringify(sample));
  const receipt = JSON.parse(await readFile(path.join(c.privateRoot, 'receipts/2026/08/29', sample.batch_id + '.json'), 'utf8'));
  assert.equal(receipt.received_at, c.now);
  assert.equal((await c.sync({ now: '2026-08-30T12:00:00Z' })).events_imported_now, 0);
  await c.put('11111111', retractPulse(sample, '2026-08-29T01:40:00Z'));
  assert.equal((await c.sync()).events_imported_now, 1);
  assert.equal(readPrivateArchive(c.db).flatMap(x => x.effective_facts).length, 0);
  assert.ok((await verifyStore(c)).ok);
});

test('time conflict handling rejects unrelated metrics, unstarted or mismatched intervals and mixed invalid batches', async (t) => {
  const c = await localSync(t);
  for (const change of [
    (s, e) => { e.source.source_ref = 'unrelated'; },
    (s, e) => { e.occurred_at = e.device_context.start_time = '2026-08-29T01:12:00Z'; },
    (s, e) => { e.device_context.end_time = '2026-08-29T01:22:00Z'; },
    (s, e) => { e.device_context.aggregation_method = 'sum'; },
    (s, e) => { s.events.push({ ...healthBundle().events[0], recorded_at: e.recorded_at }); },
    (s) => { s.received_at = '2026-08-29 01:02:03'; },
  ]) {
    const sample = rawPulse();
    const e = sample.events[0];
    e.recorded_at = e.device_context.end_time = '2026-08-29T01:28:00.000Z';
    change(sample, e);
    await c.put('ffffffff', sample);
    const result = await c.sync();
    assert.equal(result.status, 'attention');
    assert.equal(result.events_imported_now, 0);
  }
  assert.equal(c.db.prepare('SELECT COUNT(*) AS count FROM source_evidence').get().count, 0);
});

test('bounded export reader preserves bytes and terminates a blocked read', async (t) => {
  const context = await setup();
  t.after(async () => {
    context.db.close();
    await rm(context.root, { recursive: true, force: true });
  });
  const file = path.join(context.root, 'bytes.json');
  const bytes = Buffer.from('{"source":"健康"}\n');
  await writeFile(file, bytes);
  assert.deepEqual(await readHealthExport(file), bytes);
  if (process.platform === 'win32') return;
  const { execFileSync } = await import('node:child_process');
  const fifo = path.join(context.root, 'blocked-pipe');
  execFileSync('mkfifo', [fifo]);
  await assert.rejects(readHealthExport(fifo, { timeoutMs: 200 }), { code: 'ICLOUD_READ_TIMEOUT' });
});

test('archive-only preflight rejects invalid health facts before capturing any source', async (t) => {
  const context = await setup();
  t.after(async () => {
    context.db.close();
    await rm(context.root, { recursive: true, force: true });
  });
  const invalid = healthBundle();
  invalid.events[0].facts[0].value = null;
  await writeFile(path.join(context.inboxPath, 'vita-health-20260829-010203-001-aabbccdd.json'), JSON.stringify(invalid));
  const result = await syncAppleHealth({ ...context, workspaceRoot: context.root, outputPath: null });
  assert.equal(result.status, 'attention');
  assert.equal(result.events_imported_now, 0);
  assert.equal(result.failed_file_count, 1);
  assert.equal(context.db.prepare('SELECT COUNT(*) AS count FROM health_events').get().count, 0);
  assert.equal(context.db.prepare('SELECT COUNT(*) AS count FROM source_evidence').get().count, 0);
});

test('revised sleep exports preserve history, update effective facts and replay without duplication', async (t) => {
  const context = await setup();
  t.after(async () => { context.db.close(); await rm(context.root, { recursive: true, force: true }); });
  const args = { ...context, workspaceRoot: context.root, outputPath: null };
  const put = async (index, bundle) => writeFile(path.join(context.inboxPath, `vita-health-2026090${index}-010203-001-aabbccdd.json`), JSON.stringify(bundle));
  const effective = () => readPrivateArchive(context.db).filter(event => event.event_type === 'sleep').flatMap(event => event.effective_facts).map(fact => fact.value);
  await put(1, sleepBundle({ receivedAt: '2026-09-01T01:00:00Z', suffix: 'first-version', value: 1 }));
  assert.equal((await syncAppleHealth(args)).status, 'current');
  const oldPath = path.join(context.privateRoot, 'events/2026/08/01/evt-hk-daily-sleep-20260801.json');
  const original = await readFile(oldPath);
  await put(2, sleepBundle({ receivedAt: '2026-09-02T01:00:00Z', suffix: 'second-version', value: 3 }));
  const update = await syncAppleHealth(args);
  assert.equal(update.status, 'current');
  assert.equal(update.events_imported_now, 2);
  assert.deepEqual(effective(), [3]);
  assert.deepEqual(await readFile(oldPath), original);
  assert.equal((await syncAppleHealth(args)).events_imported_now, 0);
  // Reverting to a prior value is a new source-backed version, not a duplicate.
  await put(3, sleepBundle({ receivedAt: '2026-09-03T01:00:00Z', suffix: 'third-version', value: 1 }));
  assert.equal((await syncAppleHealth(args)).status, 'current');
  assert.deepEqual(effective(), [1]);
  // An older export arriving late must not replace the newer effective value.
  await put(4, sleepBundle({ receivedAt: '2026-09-01T02:00:00Z', suffix: 'late-old-version', value: 2 }));
  assert.equal((await syncAppleHealth(args)).status, 'current');
  assert.deepEqual(effective(), [1]);
});

test('large sleep revisions keep each revision and retraction atomic across batch limits', async (t) => {
  const context = await setup();
  t.after(async () => { context.db.close(); await rm(context.root, { recursive: true, force: true }); });
  const args = { ...context, workspaceRoot: context.root, outputPath: null };
  await writeFile(path.join(context.inboxPath, 'vita-health-20260901-010203-001-aabbccdd.json'), JSON.stringify(sleepBundle({ receivedAt: '2026-09-01T01:00:00Z', suffix: 'many-original', value: 1, count: 26 })));
  assert.equal((await syncAppleHealth(args)).status, 'current');
  await writeFile(path.join(context.inboxPath, 'vita-health-20260902-010203-001-aabbccdd.json'), JSON.stringify(sleepBundle({ receivedAt: '2026-09-02T01:00:00Z', suffix: 'many-updated', value: 3, count: 26 })));
  const result = await syncAppleHealth(args);
  assert.equal(result.status, 'current');
  assert.equal(result.events_imported_now, 52);
  const effective = readPrivateArchive(context.db).filter(event => event.event_type === 'sleep').flatMap(event => event.effective_facts);
  assert.equal(effective.length, 26);
  assert.ok(effective.every(fact => fact.value === 3));
  assert.equal((await syncAppleHealth(args)).events_imported_now, 0);
  // Simulate interruption after the first atomic part, before file checkpoint.
  const third = sleepBundle({ receivedAt: '2026-09-03T01:00:00Z', suffix: 'many-resumed', value: 4, count: 26 });
  const thirdPath = path.join(context.inboxPath, 'vita-health-20260903-010203-001-aabbccdd.json');
  await writeFile(thirdPath, JSON.stringify(third));
  const parts = await reconcileHealthExport({ db: context.db, bundle: third, workspaceRoot: context.root });
  assert.equal(parts.length, 2);
  const captured = await captureSourceBundle({ ...args, inputPaths: [thirdPath], intakeContext: {
    material_type: 'device_export', expected_file_count: 1, file_structure: 'single_file', completeness: 'complete', conclusion_state: 'not_applicable',
  } });
  await ingestBatch({ ...args, bundle: { ...parts[0], events: parts[0].events.map(event => ({
    ...event, source: { ...event.source, original_path: captured.original_path, sha256: captured.sha256 },
  })) } });
  const resumed = await syncAppleHealth(args);
  assert.equal(resumed.status, 'current');
  assert.equal(resumed.events_imported_now, 2);
  assert.equal(resumed.imported_event_count, 130);
  assert.ok(readPrivateArchive(context.db).filter(event => event.event_type === 'sleep').flatMap(event => event.effective_facts).every(fact => fact.value === 4));
});

test('retry after commit but before checkpoint repairs backup coverage even with no new events', async (t) => {
  const context = await setup();
  t.after(async () => { context.db.close(); await rm(context.root, { recursive: true, force: true }); });
  const args = { ...context, workspaceRoot: context.root, outputPath: null };
  const bundle = healthBundleWithEvents({ batchId: 'batch-hk-resume-before-backup', receivedAt: '2026-08-29T02:02:03Z', startIndex: 1 });
  const file = path.join(context.inboxPath, 'vita-health-20260829-020203-001-aabbccdd.json');
  await writeFile(file, JSON.stringify(bundle));
  const captured = await captureSourceBundle({ ...args, inputPaths: [file], intakeContext: {
    material_type: 'device_export', expected_file_count: 1, file_structure: 'single_file', completeness: 'complete', conclusion_state: 'not_applicable',
  } });
  await ingestBatch({ ...args, bundle: { ...bundle, events: bundle.events.map(event => ({
    ...event, source: { ...event.source, original_path: captured.original_path, sha256: captured.sha256 },
  })) } });
  const result = await syncAppleHealth(args);
  assert.equal(result.status, 'current');
  assert.equal(result.events_imported_now, 0);
  assert.equal(result.imported_event_count, 21);
  assert.equal(result.backup.status, 'verified');
  assert.equal(result.backup.unbacked_events, 0);
});
