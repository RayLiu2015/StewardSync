import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { sha256 } from './apple-health-sync-status.mjs';
import { validateIntakeBundle } from './vita-store.mjs';

function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  if (value && typeof value === 'object') return `{${Object.keys(value).sort().map(key => `${JSON.stringify(key)}:${canonical(value[key])}`).join(',')}}`;
  return JSON.stringify(value);
}

function content(event, id = event.id) {
  const source = { ...event.source };
  delete source.original_path;
  delete source.sha256;
  return canonical({ ...event, id, source });
}

// Only the known sleep aggregate export can reuse an ID with updated content.
// Raw samples and other conflicts continue to require attention.
function sameSleepSeries(event, old) {
  const dateKey = value => {
    const parts = new Intl.DateTimeFormat('en', { timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit' }).formatToParts(new Date(value));
    return ['year', 'month', 'day'].map(type => parts.find(part => part.type === type).value).join('');
  };
  return /^evt-hk-daily-sleep-\d{8}$/.test(event.id)
    && event.event_type === 'sleep' && old.event_type === 'sleep'
    && event.sleep_date_basis === 'wake_date' && old.sleep_date_basis === 'wake_date'
    && event.source.kind === 'device' && old.source.kind === 'device'
    && event.source.source_ref === 'HKCategoryTypeIdentifierSleepAnalysis'
    && event.source.source_ref === old.source.source_ref
    && event.id.endsWith(dateKey(event.occurred_at)) && event.id.endsWith(dateKey(old.occurred_at))
    && event.source.title === old.source.title
    && event.device_context?.aggregation_method === 'duration'
    && old.device_context?.aggregation_method === 'duration'
    && event.device_context.source_device === old.device_context.source_device
    && event.device_context.source_app === old.device_context.source_app;
}

async function originalExportTime(event, originalId, workspaceRoot) {
  const manifest = path.resolve(workspaceRoot, event.source.original_path ?? '');
  if (!manifest.includes(`${path.sep}source-bundles${path.sep}sha256${path.sep}`) || path.basename(manifest) !== 'manifest.json') {
    throw new Error('睡眠汇总版本缺少可验证的原始导出');
  }
  const exported = JSON.parse(await readFile(path.join(path.dirname(manifest), 'originals', '001.json'), 'utf8'));
  const original = exported.events?.find(item => item.id === originalId);
  if (!original || content(original) !== content(event, originalId) || !Number.isFinite(Date.parse(exported.received_at))) {
    throw new Error('睡眠汇总版本与原始导出不一致');
  }
  return exported.received_at;
}

// The phone stamps the envelope at export start, but records the end of a
// HealthKit interval as recorded_at. Preserve the event and the original bytes.
// Only a known, already-started raw interval can use the later Mac receipt.
function intakeTime(bundle, now) {
  const exported = bundle.received_at;
  if (typeof exported !== 'string' || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/.test(exported)
      || !Array.isArray(bundle.events)) return exported;
  const late = bundle.events.filter(e => Date.parse(e?.recorded_at) > Date.parse(exported));
  if (late.length && late.every(e => {
    const d = e.device_context;
    return e.event_type === 'measurement' && e.occurred_at_precision === 'exact'
      && /^evt-hk-restingheartrate-[a-f0-9]{32}$/.test(e.id)
      && e.source?.kind === 'device' && e.source.source_ref === 'HKQuantityTypeIdentifierRestingHeartRate'
      && e.facts?.length === 1 && e.facts[0]?.metric_id === 'resting_heart_rate'
      && d?.aggregation_method === 'raw' && d.sample_count === 1
      && e.occurred_at === d.start_time && e.recorded_at === d.end_time
      && Date.parse(d.start_time) <= Date.parse(exported) && Date.parse(d.end_time) <= Date.parse(now);
  })) return now;
  return exported;
}

export async function reconcileHealthExport({ db, bundle, workspaceRoot, now }) {
  const receivedAt = intakeTime(bundle, now);
  validateIntakeBundle({ ...bundle, received_at: receivedAt });
  const groups = [];
  let reconciled = false;
  const lookup = db.prepare('SELECT payload_json FROM health_events WHERE id = ?');
  for (const event of bundle.events) {
    const existing = lookup.get(event.id);
    if (!existing) { groups.push([event]); continue; }
    const old = JSON.parse(existing.payload_json);
    if (!sameSleepSeries(event, old)) {
      if (content(old) !== content(event)) throw new Error(`HealthKit 事件标识已存在但内容不同：${event.id}`);
      continue;
    }
    const revisions = db.prepare('SELECT payload_json FROM health_events WHERE id LIKE ?').all(`${event.id}-rev-%`).map(row => JSON.parse(row.payload_json));
    if (!revisions.length && content(old) === content(event)) continue;
    reconciled = true;
    const versions = await Promise.all([old, ...revisions].map(async record => ({
      record, exportedAt: await originalExportTime(record, event.id, workspaceRoot),
    })));
    versions.sort((a, b) => Date.parse(b.exportedAt) - Date.parse(a.exportedAt));
    const latest = versions[0];
    if (content(latest.record, event.id) === content(event)) continue;
    const difference = Date.parse(bundle.received_at) - Date.parse(latest.exportedAt);
    if (difference === 0) throw new Error('同一导出时间的睡眠汇总内容冲突，需核对来源');
    const suffix = sha256(Buffer.from(`${content(event)}\n${bundle.received_at}`)).slice(0, 20);
    const revised = { ...event, id: `${event.id}-rev-${suffix}` };
    const target = difference > 0 ? latest.record : revised;
    const correction = {
      schema_version: 1, id: `evt-hk-sleep-reconcile-${suffix}`, event_type: 'user_correction',
      occurred_at: bundle.received_at, recorded_at: bundle.received_at,
      source: { kind: 'device', title: 'Apple Health 睡眠汇总版本核对', source_ref: event.source.source_ref },
      device_context: event.device_context, facts: [], visibility: event.visibility,
      public_summary: { title: '设备睡眠汇总更新', summary: '保留原始导出，以较晚导出的设备汇总作为有效记录。', status: 'recorded' },
      notes: `原始设备标识：${event.id}。来源导出时间：${bundle.received_at}。保留各版原件；${difference > 0 ? '新版替代较早汇总' : '迟到旧版仅保留历史'}，不合并、不累加各版时长。`,
      fact_corrections: target.facts.map(fact => ({ target_event_id: target.id, domain: fact.domain, name: fact.name, operation: 'retract' })),
    };
    if (lookup.get(revised.id) && lookup.get(correction.id)) continue;
    // Keep a version and its retractions in the same atomic intake batch.
    groups.push([revised, correction]);
  }
  const parts = [];
  let events = [];
  for (const group of groups) {
    if (events.length + group.length > 50) { parts.push(events); events = []; }
    events.push(...group);
  }
  if (events.length) parts.push(events);
  return parts.map(items => ({
    ...bundle,
    received_at: receivedAt,
    batch_id: reconciled ? `batch-hk-reconciled-${sha256(Buffer.from(canonical(items))).slice(0, 32)}` : bundle.batch_id,
    events: items,
  }));
}
