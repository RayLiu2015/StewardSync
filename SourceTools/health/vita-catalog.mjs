import { createHash, randomUUID } from 'node:crypto';
import { lstat, mkdir, readFile, readdir, realpath, rename, rm, symlink, writeFile } from 'node:fs/promises';
import path from 'node:path';

export const EVENT_LABELS = {
  physical_exam: '体检', lab_result: '化验', imaging_result: '影像检查', medical_visit: '门诊', prescription: '处方',
  diet: '饮食', sleep: '睡眠', exercise: '运动', symptom: '症状', measurement: '身体测量', supplement: '补充剂',
  profile: '个人背景', care_plan: '医疗建议历史', lifestyle_review: '生活复盘历史', action_feedback: '行动反馈',
  user_correction: '更正', record_annotation: '补录与注释',
};
const MEDICAL = new Set(['physical_exam', 'lab_result', 'imaging_result', 'medical_visit', 'prescription']);
const DAILY = new Set(['diet', 'sleep', 'exercise', 'symptom', 'measurement']);
const CONTROL = new Set(['record_annotation', 'user_correction']);
const STATUS = { normal: '报告范围内', high: '偏高', low: '偏低', context: '记录', follow_up: '待随访', unknown: '未知' };
const byRecorded = (a, b) => Date.parse(a.recorded_at) - Date.parse(b.recorded_at) || a.id.localeCompare(b.id);
const key = (f) => `${f.domain}\0${f.name}`;
const md = (s) => String(s ?? '').replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('|', '\\|').replaceAll('[', '\\[').replaceAll(']', '\\]').replaceAll('`', '\\`').replace(/\r?\n/g, '<br>');
const display = (v) => v === null || v === undefined ? '未知' : typeof v === 'object' ? JSON.stringify(v) : String(v);
const date = (stamp) => new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Taipei', year: 'numeric', month: '2-digit', day: '2-digit' }).format(new Date(stamp));
const link = (label, from, to) => `[${md(label)}](<${path.relative(path.dirname(from), to).split(path.sep).join('/')}>)`;

// Private reading deliberately includes every visibility and publish setting.
// It is separate from the application's explicitly publishable projection.
export function readPrivateArchive(db) {
  const events = db.prepare('SELECT payload_json, archive_path, content_sha256 FROM health_events').all().map(row => ({
    ...JSON.parse(row.payload_json), archive_path: row.archive_path, content_sha256: row.content_sha256,
  }));
  const targets = new Map(events.map(e => [e.id, e]));
  const facts = new Map(events.map(e => [e.id, new Map(e.facts.map(f => [key(f), structuredClone(f)]))]));
  const corrections = new Map();
  const annotations = new Map();
  for (const event of [...events].sort(byRecorded)) {
    for (const addition of event.fact_additions ?? []) {
      const map = facts.get(addition.target_event_id);
      const fact = structuredClone(addition);
      delete fact.target_event_id;
      if (!map || map.has(key(fact))) throw new Error('Invalid or duplicate fact addition in private archive');
      map.set(key(fact), structuredClone(fact));
    }
    for (const correction of event.fact_corrections ?? []) {
      corrections.set(`${correction.target_event_id}\0${key(correction)}`, { ...correction, event });
    }
    for (const annotation of event.fact_annotations ?? []) {
      const identity = `${annotation.target_event_id}\0${key(annotation)}`;
      const fields = annotations.get(identity) ?? {};
      for (const field of ['metric_id', 'reference', 'source_member']) {
        if (Object.hasOwn(annotation, field)) fields[field] = { value: annotation[field], event };
      }
      annotations.set(identity, fields);
    }
    if (event.source_archive_annotation) {
      const { target_event_id, ...values } = event.source_archive_annotation;
      const target = targets.get(target_event_id);
      if (target) target.source_archive_annotation_effective = { ...target.source_archive_annotation_effective, ...values };
    }
  }
  return events.map(event => ({
    ...event,
    date: date(event.occurred_at),
    effective_facts: [...facts.get(event.id).values()].flatMap(fact => {
      const identity = `${event.id}\0${key(fact)}`;
      const correction = corrections.get(identity);
      if (correction?.operation === 'retract') return [];
      // Replacements contain values and metadata; identity stays on the target.
      const effective = { ...structuredClone(correction ? correction.replacement : fact), domain: fact.domain, name: fact.name };
      const fields = annotations.get(identity) ?? {};
      for (const [field, annotation] of Object.entries(fields)) {
        // Page attribution still locates the original report; semantic metadata
        // only supersedes a complete replacement when recorded strictly later.
        if (field === 'source_member' || !correction || Date.parse(annotation.event.recorded_at) > Date.parse(correction.event.recorded_at)) {
          effective[field] = annotation.value;
        }
      }
      if (correction) effective.correction_event_id = correction.event.id;
      return [effective];
    }),
  })).sort((a, b) => Date.parse(a.occurred_at) - Date.parse(b.occurred_at) || a.id.localeCompare(b.id));
}

export function queryPrivateArchive(events, { text = '', metric, type, from, to } = {}) {
  for (const [name, value] of Object.entries({ from, to })) {
    if (value && (!/^\d{4}-\d{2}-\d{2}$/.test(value) || new Date(`${value}T00:00:00Z`).toISOString().slice(0, 10) !== value)) throw new Error(`Invalid ${name} date`);
  }
  if (from && to && from > to) throw new Error('--from must not be after --to');
  if (type && !Object.hasOwn(EVENT_LABELS, type)) throw new Error('Unknown event type');
  const needle = text.toLocaleLowerCase();
  return events.flatMap(event => {
    if ((type && event.event_type !== type) || (from && event.date < from) || (to && event.date > to)) return [];
    const entries = event.effective_facts.length ? event.effective_facts : [{ name: EVENT_LABELS[event.event_type] ?? event.event_type, value: null }];
    return entries.filter(f => (!metric || f.metric_id === metric) && (!needle || [event.source.title, event.public_summary?.title, f.name, f.metric_id, display(f.value)].join(' ').toLocaleLowerCase().includes(needle))).map(f => ({
      date: event.date, occurred_at: event.occurred_at, time_precision: event.occurred_at_precision ?? 'legacy_unspecified',
      event_type: event.event_type, title: event.source.title, name: f.name, metric_id: f.metric_id ?? '',
      value: f.value, unit: f.unit ?? '', reference: f.reference ?? '', status: f.status ?? '',
      event_id: event.id, source_kind: event.source.kind, source_path: event.source.original_path ?? '',
      event_path: event.archive_path, source_member: f.source_member ?? '', correction_event_id: f.correction_event_id ?? '',
    }));
  });
}

export function csvRows(rows, columns) {
  const cell = value => {
    let text = value === null || value === undefined ? '' : display(value);
    // Keep numeric negatives numeric; neutralize formulas only in text cells.
    if (typeof value !== 'number' && /^[\s]*[=+\-@]/.test(text)) text = `'${text}`;
    return `"${text.replaceAll('"', '""')}"`;
  };
  return '\uFEFF' + [columns.map(c => cell(c[1])).join(','), ...rows.map(row => columns.map(c => cell(row[c[0]])).join(','))].join('\r\n') + '\r\n';
}

export const QUERY_COLUMNS = [['date', '日期'], ['event_type', '记录类型'], ['name', '项目'], ['value', '结果'], ['unit', '单位'], ['reference', '当次参考范围'], ['title', '来源'], ['metric_id', '指标标识'], ['event_id', '记录标识'], ['event_path', '记录文件'], ['source_path', '原件清单'], ['source_member', '原页文件'], ['occurred_at', '原始时间'], ['time_precision', '时间精度'], ['correction_event_id', '有效更正']];

export function groupMedicalReports(events) {
  const groups = new Map();
  for (const event of events.filter(e => MEDICAL.has(e.event_type))) {
    const identity = `${event.date}\0${event.event_type}\0${event.source.sha256 ?? event.id}`;
    const group = groups.get(identity) ?? []; group.push(event); groups.set(identity, group);
  }
  return [...groups.values()].map(group => group.sort(byRecorded));
}

async function insidePrivate(target, privateRoot) {
  const actual = await realpath(target);
  const relative = path.relative(await realpath(privateRoot), actual);
  if (relative.startsWith('..') || path.isAbsolute(relative)) throw new Error('Catalog evidence escapes private archive');
  return actual;
}

async function sourceLinks(event, from, privateRoot, workspaceRoot) {
  if (!event.source.original_path) return `${md(event.source.kind)}：${md(event.source.title)}`;
  const source = await insidePrivate(path.resolve(workspaceRoot, event.source.original_path), privateRoot);
  if (path.basename(source) !== 'manifest.json') return link('打开原件', from, source);
  const manifest = JSON.parse(await readFile(source, 'utf8'));
  const members = manifest.files ?? [];
  const links = [];
  for (const [i, member] of members.entries()) {
    const file = await insidePrivate(path.join(path.dirname(source), 'originals', member.name), privateRoot);
    links.push(link(members.length === 1 ? '打开原始报告' : `原件 ${i + 1}`, from, file));
  }
  return links.join(' · ');
}

async function ensureAlias(workspaceRoot, name, relativeTarget) {
  const destination = path.join(workspaceRoot, name);
  try {
    const info = await lstat(destination);
    if (!info.isSymbolicLink() || await realpath(destination) !== await realpath(path.join(workspaceRoot, relativeTarget))) throw new Error(`${name} already exists and is not the managed archive entry`);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    await symlink(relativeTarget, destination, 'dir');
  }
}

export async function writeArchiveCatalog({ db, privateRoot, workspaceRoot, generatedAt = new Date().toISOString() }) {
  const events = readPrivateArchive(db);
  const catalogRoot = path.join(workspaceRoot, '健康档案');
  const snapshot = createHash('sha256').update(events.map(e => `${e.id}:${e.content_sha256}`).sort().join('\n')).digest('hex');
  const files = new Map();
  const add = (name, content) => files.set(name, content.endsWith('\n') ? content : content + '\n');
  const absolute = name => path.join(catalogRoot, name);
  const eventLink = (e, from) => link(e.source.title, absolute(from), path.join(privateRoot, e.archive_path));
  const counts = Object.fromEntries(Object.entries(EVENT_LABELS).map(([type, label]) => [type, { label, count: events.filter(e => e.event_type === type).length }]));
  const medical = events.filter(e => MEDICAL.has(e.event_type));
  const medicalGroups = groupMedicalReports(events);
  const medicalRows = [];
  const names = new Map();
  for (const group of medicalGroups) {
    const event = group[0];
    const base = `${event.date} ${EVENT_LABELS[event.event_type]}`;
    const n = (names.get(base) ?? 0) + 1; names.set(base, n);
    const filename = `医疗资料/${event.date.slice(0, 4)}/${base}${n > 1 ? ` ${n}` : ''}.md`;
    const original = await sourceLinks(event, absolute(filename), privateRoot, workspaceRoot);
    const sections = group.map((record, i) => {
      const table = record.effective_facts.map(f => `| ${md(f.name)} | ${md(display(f.value))} | ${md(f.unit)} | ${md(f.reference)} | ${md(STATUS[f.status] ?? f.status)} | ${md(f.source_member)} |`).join('\n');
      return `## 关联记录 ${i + 1}\n\n${eventLink(record, filename)} · 录入时间：${md(record.recorded_at)}。下表包含该记录已登记的补录与更正。\n\n| 项目 | 结果 | 单位 | 当次参考范围 | 状态 | 原页文件 |\n|---|---|---|---|---|---|\n${table}\n\n历史备注：${md(record.notes ?? '无附加备注')}\n`;
    }).join('\n');
    add(filename, `# ${md(event.source.title)}\n\n检查日期：${event.date}。资料类型：${EVENT_LABELS[event.event_type]}。\n\n${original}\n\n同一原件关联 ${group.length} 条结构化记录；原始记录和为应用另存的摘要在此合并浏览，不计作多份报告。各记录逐条保留，不静默合并冲突值。状态和参考范围保留报告口径，不据此新增诊断。\n\n${sections}`);
    medicalRows.push(`| ${event.date} | ${EVENT_LABELS[event.event_type]} | ${link(event.source.title, absolute('医疗资料.md'), absolute(filename))} | ${group.length} |`);
  }
  add('医疗资料.md', `# 医疗资料\n\n包含本地已归档的全部可见性资料；按实际检查日期排序。同一日期、类型和原件的记录在同一页展示。共 ${medicalGroups.length} 份资料，关联 ${medical.length} 条结构化记录。每份资料页可打开原件并查阅有效指标。\n\n| 日期 | 类型 | 资料 | 关联记录数 |\n|---|---|---|---|\n${medicalRows.join('\n')}\n`);

  const daily = events.filter(e => DAILY.has(e.event_type));
  const months = [...new Set(daily.map(e => e.date.slice(0, 7)))];
  for (const month of months) {
    const filename = `日常记录/${month}.md`;
    const rows = daily.filter(e => e.date.startsWith(month)).map(e => `| ${e.date} | ${EVENT_LABELS[e.event_type]} | ${md(e.effective_facts.map(f => `${f.name}：${display(f.value)}${f.unit ? ` ${f.unit}` : ''}`).join('；'))} | ${eventLink(e, filename)} |`).join('\n');
    add(filename, `# ${month} 日常记录\n\n此处按日期列出原始记录，不混合设备汇总和单次样本，也不自动求平均。精确时间及来源见记录文件。\n\n| 日期 | 类型 | 已记录内容 | 来源记录 |\n|---|---|---|---|\n${rows}\n`);
  }
  add('日常记录.md', `# 日常记录\n\n包括饮食、睡眠、运动、症状和身体测量。\n\n${months.map(m => `- ${link(m, absolute('日常记录.md'), absolute(`日常记录/${m}.md`))}：${daily.filter(e => e.date.startsWith(m)).length} 条记录`).join('\n') || '暂无日常记录。'}\n`);

  for (const [filename, title, filtered] of [
    ['个人背景.md', '个人背景记录', events.filter(e => e.event_type === 'profile')],
    ['用药与补充剂.md', '用药、处方与补充剂记录', events.filter(e => e.event_type === 'prescription' || e.event_type === 'supplement' || (!CONTROL.has(e.event_type) && e.effective_facts.some(f => f.domain === 'medication')))],
    ['分析与建议.md', '分析与建议历史', events.filter(e => ['care_plan', 'lifestyle_review', 'action_feedback'].includes(e.event_type))],
    ['更正与补录.md', '更正与补录记录', events.filter(e => CONTROL.has(e.event_type))],
  ]) {
    const rows = filtered.map(e => `| ${e.date} | ${eventLink(e, filename)} | ${md(e.effective_facts.map(f => `${f.name}：${display(f.value)}${f.unit ? ` ${f.unit}` : ''}`).join('；')) || '见来源记录'} |`).join('\n');
    const caution = filename === '分析与建议.md' ? '以下均为历史记录，不表示建议仍然有效。当前建议须另行核对证据、时效与医生安排。' : filename === '用药与补充剂.md' ? '处方、实际服用和停药分别记录；处方存在不代表正在服用。这里只按时间展示，不猜测当前状态。' : '逐次保留有来源的记录；未知不视为没有。';
    add(filename, `# ${title}\n\n${caution}\n\n| 日期 | 来源记录 | 已记录内容 |\n|---|---|---|\n${rows}\n`);
  }
  const auditDirs = await readdir(path.join(privateRoot, 'audits'), { withFileTypes: true }).catch(error => { if (error.code === 'ENOENT') return []; throw error; });
  files.set('分析与建议.md', files.get('分析与建议.md') + `\n## 分析工作材料\n\n这些文件可能包含尚未正式入档的对话补充、提取文本或临时结论，不自动成为正式健康事实。\n\n${auditDirs.filter(e => e.isDirectory()).map(e => `- ${link(e.name, absolute('分析与建议.md'), path.join(privateRoot, 'audits', e.name))}`).join('\n')}\n`);
  const rows = queryPrivateArchive(events);
  add('查询数据/全部记录.csv', csvRows(rows, QUERY_COLUMNS));
  const numeric = rows.filter(r => typeof r.value === 'number' && r.metric_id);
  add('查询数据/数值指标.csv', csvRows(numeric, QUERY_COLUMNS));
  const metrics = new Map();
  for (const row of numeric) {
    const identity = `${row.metric_id}\0${row.unit}`;
    const series = metrics.get(identity) ?? []; series.push(row); metrics.set(identity, series);
  }
  add('指标查询.md', `# 指标查询\n\n${link('数值指标 CSV', absolute('指标查询.md'), absolute('查询数据/数值指标.csv'))} · ${link('全部记录 CSV', absolute('指标查询.md'), absolute('查询数据/全部记录.csv'))}\n\n同一指标不同单位分开列出，未作换算或医学判断。CSV 的时间精度列区分原始时间与日期排序锚点。\n\n| 指标 | 单位 | 记录数 | 覆盖日期 | 查询标识 |\n|---|---|---|---|---|\n${[...metrics.values()].map(series => `| ${md(series.at(-1).name)} | ${md(series[0].unit)} | ${series.length} | ${series[0].date} 至 ${series.at(-1).date} | ${md(series[0].metric_id)} |`).join('\n')}\n`);
  const navigation = [['医疗资料.md', '体检、化验、影像、门诊与处方'], ['日常记录.md', '饮食、睡眠、运动、症状与测量'], ['个人背景.md', '病史、家族史、过敏及其他背景'], ['用药与补充剂.md', '处方与实际使用记录'], ['指标查询.md', '指标目录及可筛选的 CSV'], ['分析与建议.md', '历史分析、建议及工作材料'], ['更正与补录.md', '资料修订历史']];
  add('开始阅读.md', `# 我的健康档案\n\n更新时间：${new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Taipei', dateStyle: 'medium', timeStyle: 'short' }).format(new Date(generatedAt))}（Asia/Taipei）。\n\n这里是本地完整档案的可读目录，包含私密资料。无需启动网页或手机应用。\n\n${navigation.map(([file, label]) => `- ${link(label, absolute('开始阅读.md'), absolute(file))}`).join('\n')}\n\n## 已归档资料\n\n共 ${events.length} 条事件，其中 ${medicalGroups.length} 份医疗资料（对应 ${medical.length} 条结构化记录）、${daily.length} 条日常记录。事件数包含更正、补录等管理记录，不等于报告份数。\n\n| 类型 | 数量 |\n|---|---|\n${Object.values(counts).filter(c => c.count).map(c => `| ${c.label} | ${c.count} |`).join('\n')}\n\n## 如何维护\n\n此目录根据原件和正式记录自动生成。更新健康档案前请备份原件和本地记录。归档后会刷新可读目录，请勿直接编辑这里的生成文件。\n\n${link('本地回执', absolute('开始阅读.md'), path.join(privateRoot, 'receipts'))}\n`);

  // Only replace a directory already owned by this generator. Unknown files
  // are preserved by rejecting the refresh, not removed as stale output.
  let oldExists = false;
  try {
    const info = await lstat(catalogRoot);
    if (!info.isDirectory() || info.isSymbolicLink()) throw new Error('Catalog destination must be an ordinary directory');
    const previous = JSON.parse(await readFile(path.join(catalogRoot, 'catalog-manifest.json'), 'utf8'));
    if (previous.generator !== 'vita-private-catalog-v1') throw new Error('Unrecognized catalog destination');
    const allowed = new Set([...previous.files, 'catalog-manifest.json']);
    async function check(dir, prefix = '') {
      for (const entry of await readdir(dir, { withFileTypes: true })) {
        const name = prefix + entry.name;
        if (entry.isDirectory()) await check(path.join(dir, entry.name), name + '/');
        else if (!entry.isFile() || (!allowed.has(name) && entry.name !== '.DS_Store')) throw new Error(`Unmanaged catalog file: ${name}`);
      }
    }
    await check(catalogRoot); oldExists = true;
  } catch (error) { if (error.code !== 'ENOENT') throw error; if (await lstat(catalogRoot).catch(() => null)) throw new Error('Existing catalog is missing its ownership manifest'); }
  const stage = path.join(workspaceRoot, `.vita-catalog-build-${randomUUID()}`);
  const old = path.join(workspaceRoot, `.vita-catalog-old-${randomUUID()}`);
  await mkdir(stage, { mode: 0o700 });
  try {
    for (const [name, content] of files) {
      const target = path.join(stage, name);
      await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
      await writeFile(target, content, { mode: 0o600 });
    }
    await writeFile(path.join(stage, 'catalog-manifest.json'), JSON.stringify({ generator: 'vita-private-catalog-v1', generated_at: generatedAt, event_snapshot: snapshot, event_count: events.length, files: [...files.keys()] }, null, 2) + '\n', { mode: 0o600 });
    if (oldExists) await rename(catalogRoot, old);
    try { await rename(stage, catalogRoot); }
    catch (error) { if (oldExists) await rename(old, catalogRoot); throw error; }
    if (oldExists) await rm(old, { recursive: true });
  } finally { await rm(stage, { recursive: true, force: true }); }
  const inbox = path.join(privateRoot, 'inbox', 'manual');
  await mkdir(inbox, { recursive: true, mode: 0o700 });
  await ensureAlias(workspaceRoot, '待归档', path.relative(workspaceRoot, inbox));
  return { status: 'updated', event_count: events.length, medical_report_count: medicalGroups.length, medical_record_count: medical.length, file_count: files.size, entry: '健康档案/开始阅读.md' };
}
