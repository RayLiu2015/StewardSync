import { createHash, randomUUID } from 'node:crypto';
import { existsSync } from 'node:fs';
import { link, lstat, mkdir, readFile, readdir, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';

export const EVENT_TYPES = new Set([
  'physical_exam', 'diet', 'sleep', 'exercise', 'symptom', 'measurement',
  'supplement', 'lab_result', 'imaging_result', 'medical_visit', 'prescription',
  'profile', 'care_plan', 'action_feedback', 'user_correction',
  'record_annotation', 'lifestyle_review',
]);
export const SOURCE_KINDS = new Set(['user_statement', 'medical_report', 'device', 'image', 'import', 'vita']);
export const DOMAINS = new Set(['body', 'diet', 'sleep', 'exercise', 'symptom', 'lab', 'imaging', 'medication', 'supplement', 'allergy', 'care', 'profile']);
export const FACT_STATUSES = new Set(['normal', 'high', 'low', 'context', 'follow_up', 'unknown']);
export const VISIBILITIES = new Set(['private', 'publishable']);
export const PUBLIC_STATUSES = new Set(['normal', 'attention', 'follow_up', 'recorded', 'unknown']);
export const ACTION_RESULTS = new Set(['started', 'completed', 'skipped', 'adjusted', 'paused', 'resumed']);
export const CARE_CATEGORIES = new Set(['medical_visit', 'follow_up', 'lifestyle', 'data_collection', 'monitoring']);
export const CARE_URGENCIES = new Set(['emergency', 'prompt', 'planned', 'routine']);
export const CARE_EVIDENCE_KINDS = new Set(['medical_report', 'guideline', 'user_statement', 'vita_policy']);
export const DEVICE_AGGREGATION_METHODS = new Set(['raw', 'sum', 'average', 'minimum', 'maximum', 'latest', 'duration', 'workout_summary']);
export const FACT_CORRECTION_OPERATIONS = new Set(['replace', 'retract']);
export const OCCURRED_AT_PRECISIONS = new Set(['exact', 'minute', 'hour', 'part_of_day', 'day']);
export const SLEEP_DATE_BASES = new Set(['wake_date', 'sleep_start_date', 'same_day']);
export const LIFESTYLE_REVIEW_DOMAINS = new Set(['diet', 'sleep', 'exercise', 'measurement']);
export const LIFESTYLE_REVIEW_SCOPES = new Set(['focused', 'cross_domain']);
export const LIFESTYLE_REVIEW_CAPACITIES = new Set(['standard', 'light', 'observe_only']);
export const LIFESTYLE_REVIEW_DECISIONS = new Set(['observe_only', 'keep_current', 'adjust_one']);
export const CLINICAL_REFERENCE_KINDS = new Set(['guideline', 'authoritative_health_info']);
export const SOURCE_BUNDLE_MATERIAL_TYPES = new Set(['physical_exam', 'lab_result', 'imaging_result', 'medical_visit', 'prescription', 'device_export']);
export const SOURCE_BUNDLE_FILE_STRUCTURES = new Set(['single_file', 'ordered_files', 'unordered_files']);
export const SOURCE_BUNDLE_COMPLETENESS_STATES = new Set(['complete', 'partial', 'unknown']);
export const SOURCE_BUNDLE_CONCLUSION_STATES = new Set(['included', 'not_separate', 'not_sent', 'unknown', 'not_applicable']);
export const SOURCE_ARCHIVE_ANNOTATION_FILE_STRUCTURES = new Set([...SOURCE_BUNDLE_FILE_STRUCTURES, 'unknown']);

const ID_PATTERN = /^evt-[a-z0-9][a-z0-9-]{7,95}$/;
const BATCH_ID_PATTERN = /^batch-[a-z0-9][a-z0-9-]{7,95}$/;
const ACTION_ID_PATTERN = /^[a-z0-9][a-z0-9-]{2,95}$/;
const METRIC_ID_PATTERN = /^[a-z][a-z0-9_]{1,63}$/;
const SHA_PATTERN = /^[a-f0-9]{64}$/;
const DAILY_EVENT_TYPES = ['diet', 'sleep', 'exercise', 'symptom', 'measurement'];
const MEDICAL_REPORT_EVENT_TYPES = ['physical_exam', 'lab_result', 'imaging_result', 'medical_visit', 'prescription'];
const MEDICAL_REPORT_EVENT_TYPE_SET = new Set(MEDICAL_REPORT_EVENT_TYPES);
const SOURCE_BUNDLE_EVENT_TYPES_BY_MATERIAL = Object.freeze({
  physical_exam: new Set(['physical_exam']),
  lab_result: new Set(['lab_result']),
  imaging_result: new Set(['imaging_result']),
  medical_visit: new Set(['medical_visit']),
  prescription: new Set(['prescription']),
  device_export: new Set([...DAILY_EVENT_TYPES, 'user_correction']),
});
const SOURCE_BUNDLE_SOURCE_KINDS_BY_MATERIAL = Object.freeze({
  physical_exam: new Set(['medical_report']),
  lab_result: new Set(['medical_report']),
  imaging_result: new Set(['medical_report']),
  medical_visit: new Set(['medical_report']),
  prescription: new Set(['medical_report']),
  device_export: new Set(['device', 'import']),
});
const MEDICAL_FACT_DOMAINS_BY_EVENT = Object.freeze({
  lab_result: new Set(['lab']),
  imaging_result: new Set(['imaging']),
  prescription: new Set(['medication', 'care']),
});
const DAILY_FACT_DOMAIN_BY_EVENT = Object.freeze({
  diet: 'diet',
  sleep: 'sleep',
  exercise: 'exercise',
  symptom: 'symptom',
  measurement: 'body',
});
const ALLOWED_EVENT_KEYS = new Set(['schema_version', 'id', 'event_type', 'occurred_at', 'occurred_at_precision', 'sleep_date_basis', 'recorded_at', 'source', 'device_context', 'facts', 'notes', 'tags', 'visibility', 'public_summary', 'care_actions', 'care_review_basis', 'action_feedback', 'lifestyle_review', 'fact_annotations', 'fact_additions', 'source_archive_annotation', 'fact_corrections']);
const ALLOWED_SOURCE_KEYS = new Set(['kind', 'title', 'source_ref', 'original_path', 'sha256']);
const ALLOWED_DEVICE_CONTEXT_KEYS = new Set(['source_device', 'source_app', 'start_time', 'end_time', 'aggregation_method', 'sample_count']);
const ALLOWED_FACT_KEYS = new Set(['domain', 'name', 'metric_id', 'value', 'unit', 'reference', 'status', 'publish']);
const ALLOWED_SUMMARY_KEYS = new Set(['title', 'summary', 'status']);
const ALLOWED_FEEDBACK_KEYS = new Set(['target_care_plan_event_id', 'action_id', 'result', 'energy', 'version', 'difficulty', 'autonomy', 'note']);
const ALLOWED_CARE_ACTION_KEYS = new Set(['action_id', 'category', 'priority', 'urgency', 'title', 'rationale', 'window', 'standard_action', 'light_action', 'preparation', 'escalate_if', 'simplify_if', 'pause_if', 'evaluation', 'evidence']);
const ALLOWED_CARE_EVALUATION_KEYS = new Set(['review_at', 'review_after', 'observe', 'progress_signals']);
const ALLOWED_CARE_EVIDENCE_KEYS = new Set(['kind', 'title', 'url', 'retrieved_at']);
const ALLOWED_CARE_REVIEW_BASIS_KEYS = new Set(['reviewed_at', 'evidence_through', 'review_due_at', 'reviewed_event_ids', 'known_limitations']);
const ALLOWED_BUNDLE_KEYS = new Set(['schema_version', 'batch_id', 'received_at', 'source_title', 'events']);
const ALLOWED_HEALTH_REVIEW_KEYS = new Set(['schema_version', 'reviewed_at', 'review_due_at', 'review_basis', 'person', 'data_boundaries', 'latest_exam_presentation', 'metric_catalog', 'findings', 'references']);
const ALLOWED_METRIC_CATALOG_KEYS = new Set(['id', 'domain', 'group', 'name', 'reference']);
const ALLOWED_FINDING_KEYS = new Set(['id', 'name', 'severity', 'fact_names', 'reported', 'interpretation', 'doctor_advice', 'reference_ids']);
const ALLOWED_CLINICAL_REFERENCE_KEYS = new Set(['id', 'kind', 'title', 'url', 'retrieved_at']);
const ALLOWED_FACT_ANNOTATION_KEYS = new Set(['target_event_id', 'domain', 'name', 'reference', 'metric_id', 'source_member']);
const ALLOWED_FACT_ADDITION_KEYS = new Set(['target_event_id', 'domain', 'name', 'metric_id', 'value', 'unit', 'reference', 'status', 'publish']);
const ALLOWED_SOURCE_ARCHIVE_ANNOTATION_KEYS = new Set(['target_event_id', 'file_structure', 'completeness', 'conclusion_state']);
const ALLOWED_FACT_CORRECTION_KEYS = new Set(['target_event_id', 'domain', 'name', 'operation', 'replacement']);
const ALLOWED_FACT_REPLACEMENT_KEYS = new Set(['metric_id', 'value', 'unit', 'reference', 'status', 'publish']);
const ALLOWED_LIFESTYLE_REVIEW_KEYS = new Set(['scope', 'domains', 'measurement_metric', 'reviewed_at', 'evidence_start', 'evidence_end', 'reviewed_event_ids', 'question', 'constraint_state', 'constraints', 'capacity', 'known_limitations', 'findings', 'decision', 'adjustment']);
const ALLOWED_LIFESTYLE_MEASUREMENT_METRIC_KEYS = new Set(['metric_id', 'unit']);
const ALLOWED_LIFESTYLE_ADJUSTMENT_KEYS = new Set(['variable', 'rationale', 'standard_action', 'light_action', 'review_at', 'observe', 'progress_signals', 'stop_if']);
const ALLOWED_SOURCE_BUNDLE_INTAKE_CONTEXT_KEYS = new Set(['material_type', 'expected_file_count', 'file_structure', 'completeness', 'conclusion_state']);
const LIFESTYLE_EVENT_BY_DOMAIN = Object.freeze({ diet: 'diet', sleep: 'sleep', exercise: 'exercise', measurement: 'measurement' });
const LIFESTYLE_REVIEW_MINIMUM_DAYS = 7;

function isPlainObject(value) {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function assertOnlyKeys(value, allowed, label) {
  for (const key of Object.keys(value)) {
    if (!allowed.has(key)) throw new Error(`${label} contains unsupported field: ${key}`);
  }
}

function assertText(value, label, { min = 1, max = 1000, optional = false } = {}) {
  if (optional && value === undefined) return;
  if (typeof value !== 'string' || value.length < min || value.length > max) {
    throw new Error(`${label} must be text between ${min} and ${max} characters`);
  }
}

function isValidSourceMemberName(value) {
  return typeof value === 'string'
    && value.length >= 1
    && value.length <= 255
    && path.basename(value) === value
    && !value.includes('\\')
    && !value.includes('\0')
    && value !== '.'
    && value !== '..';
}

function assertDateTime(value, label) {
  assertText(value, label, { max: 80 });
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(value) || Number.isNaN(Date.parse(value))) {
    throw new Error(`${label} must be an ISO 8601 date-time with timezone`);
  }
}

function assertCalendarDate(value, label) {
  assertText(value, label, { max: 10 });
  const match = value.match(/^(\d{4})-(\d{2})-(\d{2})$/);
  if (!match) throw new Error(`${label} must be a valid YYYY-MM-DD date`);
  const date = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3])));
  if (date.getUTCFullYear() !== Number(match[1]) || date.getUTCMonth() !== Number(match[2]) - 1 || date.getUTCDate() !== Number(match[3])) {
    throw new Error(`${label} must be a valid YYYY-MM-DD date`);
  }
}

function assertTextArray(value, label, { min = 0, max = 20, itemMax = 500 } = {}) {
  if (!Array.isArray(value) || value.length < min || value.length > max) throw new Error(`${label} must contain between ${min} and ${max} items`);
  value.forEach((item, index) => assertText(item, `${label}[${index}]`, { max: itemMax }));
}

function isMeaningfulScalarValue(value) {
  if (typeof value === 'number') return Number.isFinite(value);
  if (typeof value === 'string') return value.trim().length > 0;
  return typeof value === 'boolean';
}

function storedFactHasMeaningfulValue(fact) {
  return (typeof fact.value_number === 'number' && Number.isFinite(fact.value_number))
    || (typeof fact.value_text === 'string' && fact.value_text.trim().length > 0);
}

function compareRecordedEvents(left, right) {
  const timeDifference = validTimestamp(left.recorded_at) - validTimestamp(right.recorded_at);
  return timeDifference || left.id.localeCompare(right.id);
}

function buildFactCorrectionsAt({ db, candidateEvents = [], cutoff }) {
  const stored = db.prepare(`
    SELECT correction_event.id, correction_event.recorded_at,
      fc.target_event_id, fc.domain, fc.name, fc.operation, fc.replacement_json
    FROM fact_corrections fc
    JOIN health_events correction_event ON correction_event.id = fc.correction_event_id
    WHERE julianday(correction_event.recorded_at) <= julianday(?)
  `).all(cutoff).map((correction) => ({
    ...correction,
    replacement: correction.replacement_json === null ? undefined : JSON.parse(correction.replacement_json),
  }));
  const candidates = candidateEvents
    .filter((candidate) => candidate.event_type === 'user_correction'
      && validTimestamp(candidate.recorded_at) <= validTimestamp(cutoff))
    .flatMap((candidate) => (candidate.fact_corrections ?? []).map((correction) => ({
      id: candidate.id,
      recorded_at: candidate.recorded_at,
      target_event_id: correction.target_event_id,
      domain: correction.domain,
      name: correction.name,
      operation: correction.operation,
      replacement: correction.replacement,
    })));
  const latestByFact = new Map();
  for (const correction of [...stored, ...candidates]) {
    const key = `${correction.target_event_id}\u0000${correction.domain}\u0000${correction.name}`;
    const current = latestByFact.get(key);
    if (!current || compareRecordedEvents(current, correction) < 0) latestByFact.set(key, correction);
  }
  return latestByFact;
}

function dailyEventHasMeaningfulFactsAt(event, correctionsByFact) {
  const expectedDomain = DAILY_FACT_DOMAIN_BY_EVENT[event.event_type];
  if (!expectedDomain || !Array.isArray(event.facts)) return false;
  return event.facts.some((fact) => {
    if (fact?.domain !== expectedDomain) return false;
    const correction = correctionsByFact.get(`${event.id}\u0000${fact.domain}\u0000${fact.name}`);
    if (!correction) return isMeaningfulScalarValue(fact.value);
    if (correction.operation === 'retract') return false;
    return isMeaningfulScalarValue(correction.replacement?.value);
  });
}

function measurementEventHasMetricAt(event, correctionsByFact, measurementMetric) {
  if (event.event_type !== 'measurement' || !Array.isArray(event.facts)) return false;
  return event.facts.some((fact) => {
    if (fact?.domain !== DAILY_FACT_DOMAIN_BY_EVENT.measurement) return false;
    const correction = correctionsByFact.get(`${event.id}\u0000${fact.domain}\u0000${fact.name}`);
    if (correction?.operation === 'retract') return false;
    const effective = correction ? correction.replacement : fact;
    return typeof effective?.value === 'number'
      && Number.isFinite(effective.value)
      && effective.metric_id === measurementMetric.metric_id
      && effective.unit === measurementMetric.unit;
  });
}

function validateCareActions(event, { allowLegacyCareActionsWithoutEvaluation = false, allowLegacyCarePlan = false } = {}) {
  if (event.care_actions === undefined) return;
  if (event.event_type !== 'care_plan') throw new Error('care_actions is only allowed for care_plan events');
  if (!Array.isArray(event.care_actions) || event.care_actions.length < 1 || event.care_actions.length > 20) {
    throw new Error('care_actions must contain between 1 and 20 actions');
  }
  const ids = new Set();
  for (const [index, action] of event.care_actions.entries()) {
    const label = `care_actions[${index}]`;
    if (!isPlainObject(action)) throw new Error(`${label} must be an object`);
    assertOnlyKeys(action, ALLOWED_CARE_ACTION_KEYS, label);
    if (typeof action.action_id !== 'string' || !ACTION_ID_PATTERN.test(action.action_id)) throw new Error(`${label}.action_id is invalid`);
    if (ids.has(action.action_id)) throw new Error('care action ids must be unique within a plan');
    ids.add(action.action_id);
    if (!CARE_CATEGORIES.has(action.category)) throw new Error(`${label}.category is invalid`);
    if (!Number.isInteger(action.priority) || action.priority < 1 || action.priority > 20) throw new Error(`${label}.priority must be 1–20`);
    if (!CARE_URGENCIES.has(action.urgency)) throw new Error(`${label}.urgency is invalid`);
    assertText(action.title, `${label}.title`, { max: 160 });
    assertText(action.rationale, `${label}.rationale`, { max: 1000 });
    assertText(action.window, `${label}.window`, { max: 240 });
    assertText(action.standard_action, `${label}.standard_action`, { max: 800 });
    assertText(action.light_action, `${label}.light_action`, { max: 800 });
    assertTextArray(action.preparation, `${label}.preparation`, { max: 20, itemMax: 500 });
    assertTextArray(action.escalate_if, `${label}.escalate_if`, { min: 1, max: 12, itemMax: 500 });
    assertTextArray(action.simplify_if, `${label}.simplify_if`, { min: 1, max: 12, itemMax: 500 });
    assertTextArray(action.pause_if, `${label}.pause_if`, { min: 1, max: 12, itemMax: 500 });
    if (action.evaluation === undefined) {
      if (!allowLegacyCareActionsWithoutEvaluation) throw new Error(`${label}.evaluation is required for new care plans`);
    } else {
      if (!isPlainObject(action.evaluation)) throw new Error(`${label}.evaluation must be an object`);
      assertOnlyKeys(action.evaluation, ALLOWED_CARE_EVALUATION_KEYS, `${label}.evaluation`);
      if (action.evaluation.review_at === undefined) {
        if (!allowLegacyCareActionsWithoutEvaluation) throw new Error(`${label}.evaluation.review_at is required for new care plans`);
      } else {
        assertDateTime(action.evaluation.review_at, `${label}.evaluation.review_at`);
        const reviewDelay = Date.parse(action.evaluation.review_at) - Date.parse(event.occurred_at);
        if (reviewDelay <= 0) throw new Error(`${label}.evaluation.review_at must be later than the care plan occurred_at`);
        if (reviewDelay > 366 * 24 * 60 * 60 * 1000) throw new Error(`${label}.evaluation.review_at must be within 366 days of the care plan`);
      }
      assertText(action.evaluation.review_after, `${label}.evaluation.review_after`, { max: 300 });
      assertTextArray(action.evaluation.observe, `${label}.evaluation.observe`, { min: 1, max: 12, itemMax: 500 });
      assertTextArray(action.evaluation.progress_signals, `${label}.evaluation.progress_signals`, { min: 1, max: 12, itemMax: 500 });
    }
    if (!Array.isArray(action.evidence) || action.evidence.length < 1 || action.evidence.length > 12) throw new Error(`${label}.evidence must contain between 1 and 12 entries`);
    for (const [evidenceIndex, evidence] of action.evidence.entries()) {
      const evidenceLabel = `${label}.evidence[${evidenceIndex}]`;
      if (!isPlainObject(evidence)) throw new Error(`${evidenceLabel} must be an object`);
      assertOnlyKeys(evidence, ALLOWED_CARE_EVIDENCE_KEYS, evidenceLabel);
      if (!CARE_EVIDENCE_KINDS.has(evidence.kind)) throw new Error(`${evidenceLabel}.kind is invalid`);
      assertText(evidence.title, `${evidenceLabel}.title`, { max: 240 });
      if (evidence.url !== undefined) {
        assertText(evidence.url, `${evidenceLabel}.url`, { max: 1000 });
        let parsed;
        try { parsed = new URL(evidence.url); } catch { throw new Error(`${evidenceLabel}.url must be an HTTP URL`); }
        if (!['http:', 'https:'].includes(parsed.protocol)) throw new Error(`${evidenceLabel}.url must be an HTTP URL`);
      }
      if (evidence.retrieved_at !== undefined) assertCalendarDate(evidence.retrieved_at, `${evidenceLabel}.retrieved_at`);
      if (evidence.kind === 'guideline' && !allowLegacyCarePlan) {
        if (evidence.url === undefined) throw new Error(`${evidenceLabel}.url is required for guideline evidence`);
        if (evidence.retrieved_at === undefined) throw new Error(`${evidenceLabel}.retrieved_at is required for guideline evidence`);
        const reviewedDay = event.care_review_basis?.reviewed_at?.slice(0, 10) ?? event.recorded_at.slice(0, 10);
        if (evidence.retrieved_at > reviewedDay) throw new Error(`${evidenceLabel}.retrieved_at cannot be later than the care review`);
        const ageDays = (Date.parse(`${reviewedDay}T00:00:00Z`) - Date.parse(`${evidence.retrieved_at}T00:00:00Z`)) / (24 * 60 * 60 * 1000);
        if (ageDays > 366) throw new Error(`${evidenceLabel}.retrieved_at must be within 366 days of the care review`);
      }
    }
  }
}

function validateCareReviewBasis(event, { allowLegacyCarePlan = false } = {}) {
  if (event.event_type !== 'care_plan') {
    if (event.care_review_basis !== undefined) throw new Error('care_review_basis is only allowed for care_plan events');
    return;
  }
  if (event.care_review_basis === undefined) {
    if (!allowLegacyCarePlan) throw new Error('care_review_basis is required for new care plans');
    return;
  }
  const basis = event.care_review_basis;
  if (!isPlainObject(basis)) throw new Error('care_review_basis must be an object');
  assertOnlyKeys(basis, ALLOWED_CARE_REVIEW_BASIS_KEYS, 'care_review_basis');
  assertDateTime(basis.reviewed_at, 'care_review_basis.reviewed_at');
  assertDateTime(basis.evidence_through, 'care_review_basis.evidence_through');
  if (basis.review_due_at !== undefined) {
    assertDateTime(basis.review_due_at, 'care_review_basis.review_due_at');
    const reviewInterval = Date.parse(basis.review_due_at) - Date.parse(basis.reviewed_at);
    if (reviewInterval <= 0) throw new Error('care_review_basis.review_due_at must be later than reviewed_at');
    if (reviewInterval > 366 * 24 * 60 * 60 * 1000) throw new Error('care_review_basis.review_due_at must be within 366 days of reviewed_at');
  } else if (!allowLegacyCarePlan) throw new Error('care_review_basis.review_due_at is required for new care plans');
  if (Date.parse(basis.reviewed_at) > Date.parse(event.recorded_at)) throw new Error('care_review_basis.reviewed_at cannot be later than recorded_at');
  if (Date.parse(basis.reviewed_at) > Date.parse(event.occurred_at)) throw new Error('care_review_basis.reviewed_at cannot be later than occurred_at');
  if (Date.parse(basis.reviewed_at) < Date.parse(basis.evidence_through)) throw new Error('care_review_basis.reviewed_at cannot be earlier than evidence_through');
  if (Date.parse(basis.evidence_through) > Date.parse(event.occurred_at)) throw new Error('care_review_basis.evidence_through cannot be later than occurred_at');
  if (!Array.isArray(basis.reviewed_event_ids) || basis.reviewed_event_ids.length < 1 || basis.reviewed_event_ids.length > 500) {
    throw new Error('care_review_basis.reviewed_event_ids must contain between 1 and 500 event ids');
  }
  const ids = new Set();
  for (const [index, id] of basis.reviewed_event_ids.entries()) {
    if (typeof id !== 'string' || !ID_PATTERN.test(id)) throw new Error(`care_review_basis.reviewed_event_ids[${index}] is invalid`);
    if (ids.has(id)) throw new Error('care_review_basis.reviewed_event_ids must be unique');
    if (id === event.id) throw new Error('care_review_basis cannot review its own care plan event');
    ids.add(id);
  }
  assertTextArray(basis.known_limitations, 'care_review_basis.known_limitations', { max: 30, itemMax: 500 });
}

function validateFactAnnotations(event) {
  if (event.event_type !== 'record_annotation') {
    if (event.fact_annotations !== undefined) throw new Error('fact_annotations is only allowed for record_annotation events');
    return;
  }
  if (event.facts.length !== 0) throw new Error('record_annotation facts must be empty; use fact_additions for targeted facts');
  if (event.fact_annotations === undefined) {
    if (event.fact_additions === undefined && event.source_archive_annotation === undefined) {
      throw new Error('record_annotation events must contain fact_annotations, fact_additions or source_archive_annotation');
    }
    return;
  }
  if (!Array.isArray(event.fact_annotations) || event.fact_annotations.length < 1 || event.fact_annotations.length > 100) {
    throw new Error('fact_annotations must contain between 1 and 100 items when provided');
  }
  const keys = new Set();
  for (const [index, annotation] of event.fact_annotations.entries()) {
    const label = `fact_annotations[${index}]`;
    if (!isPlainObject(annotation)) throw new Error(`${label} must be an object`);
    assertOnlyKeys(annotation, ALLOWED_FACT_ANNOTATION_KEYS, label);
    if (typeof annotation.target_event_id !== 'string' || !ID_PATTERN.test(annotation.target_event_id)) throw new Error(`${label}.target_event_id is invalid`);
    if (!DOMAINS.has(annotation.domain)) throw new Error(`${label}.domain is unsupported`);
    assertText(annotation.name, `${label}.name`, { max: 120 });
    assertText(annotation.reference, `${label}.reference`, { max: 160, optional: true });
    if (annotation.metric_id !== undefined && (typeof annotation.metric_id !== 'string' || !METRIC_ID_PATTERN.test(annotation.metric_id))) {
      throw new Error(`${label}.metric_id is invalid`);
    }
    if (annotation.source_member !== undefined && !isValidSourceMemberName(annotation.source_member)) {
      throw new Error(`${label}.source_member is invalid`);
    }
    if (annotation.reference === undefined && annotation.metric_id === undefined && annotation.source_member === undefined) {
      throw new Error(`${label} must include reference, metric_id or source_member`);
    }
    const key = `${annotation.target_event_id}\u0000${annotation.domain}\u0000${annotation.name}`;
    if (keys.has(key)) throw new Error('fact_annotations must be unique within an event');
    keys.add(key);
  }
}

function validateSourceArchiveAnnotation(event) {
  if (event.event_type !== 'record_annotation') {
    if (event.source_archive_annotation !== undefined) throw new Error('source_archive_annotation is only allowed for record_annotation events');
    return;
  }
  if (event.source_archive_annotation === undefined) return;
  if (event.source.kind !== 'user_statement') throw new Error('source_archive_annotation must use source.kind user_statement');
  const annotation = event.source_archive_annotation;
  if (!isPlainObject(annotation)) throw new Error('source_archive_annotation must be an object');
  assertOnlyKeys(annotation, ALLOWED_SOURCE_ARCHIVE_ANNOTATION_KEYS, 'source_archive_annotation');
  if (typeof annotation.target_event_id !== 'string' || !ID_PATTERN.test(annotation.target_event_id)) {
    throw new Error('source_archive_annotation.target_event_id is invalid');
  }
  if (annotation.target_event_id === event.id) throw new Error('source_archive_annotation cannot target its own event');
  if (!SOURCE_ARCHIVE_ANNOTATION_FILE_STRUCTURES.has(annotation.file_structure)) {
    throw new Error('source_archive_annotation.file_structure is invalid');
  }
  if (!SOURCE_BUNDLE_COMPLETENESS_STATES.has(annotation.completeness)) {
    throw new Error('source_archive_annotation.completeness is invalid');
  }
  if (!SOURCE_BUNDLE_CONCLUSION_STATES.has(annotation.conclusion_state)) {
    throw new Error('source_archive_annotation.conclusion_state is invalid');
  }
  if (annotation.completeness === 'complete' && annotation.conclusion_state === 'not_sent') {
    throw new Error('complete physical_exam cannot have an unsent conclusion page');
  }
  if (annotation.file_structure === 'unknown'
    && annotation.completeness === 'unknown'
    && ['unknown', 'not_applicable'].includes(annotation.conclusion_state)) {
    throw new Error('source_archive_annotation must confirm at least one previously unknown intake detail');
  }
}

function validateFactAdditions(event) {
  if (event.event_type !== 'record_annotation') {
    if (event.fact_additions !== undefined) throw new Error('fact_additions is only allowed for record_annotation events');
    return;
  }
  if (event.fact_additions === undefined) return;
  if (!Array.isArray(event.fact_additions) || event.fact_additions.length < 1 || event.fact_additions.length > 200) {
    throw new Error('fact_additions must contain between 1 and 200 items when provided');
  }
  const factNames = new Set();
  const factMetrics = new Set();
  for (const [index, addition] of event.fact_additions.entries()) {
    const label = `fact_additions[${index}]`;
    if (!isPlainObject(addition)) throw new Error(`${label} must be an object`);
    assertOnlyKeys(addition, ALLOWED_FACT_ADDITION_KEYS, label);
    if (typeof addition.target_event_id !== 'string' || !ID_PATTERN.test(addition.target_event_id)) throw new Error(`${label}.target_event_id is invalid`);
    if (addition.target_event_id === event.id) throw new Error(`${label} cannot target its own annotation event`);
    if (!DOMAINS.has(addition.domain)) throw new Error(`${label}.domain is unsupported`);
    assertText(addition.name, `${label}.name`, { max: 120 });
    if (addition.metric_id !== undefined && (typeof addition.metric_id !== 'string' || !METRIC_ID_PATTERN.test(addition.metric_id))) {
      throw new Error(`${label}.metric_id is invalid`);
    }
    if (!Object.hasOwn(addition, 'value')) throw new Error(`${label}.value is required`);
    if (!['string', 'number', 'boolean'].includes(typeof addition.value) && addition.value !== null && addition.value !== undefined) {
      throw new Error(`${label}.value must be scalar`);
    }
    assertText(addition.unit, `${label}.unit`, { max: 40, optional: true });
    assertText(addition.reference, `${label}.reference`, { max: 160, optional: true });
    if (!FACT_STATUSES.has(addition.status)) throw new Error(`${label}.status is required and must be supported`);
    if (typeof addition.publish !== 'boolean') throw new Error(`${label}.publish must be boolean`);
    const nameKey = `${addition.target_event_id}\u0000${addition.domain}\u0000${addition.name}`;
    if (factNames.has(nameKey)) throw new Error('fact_additions must not repeat the same target, domain and name within one event');
    factNames.add(nameKey);
    if (addition.metric_id !== undefined) {
      const metricKey = `${addition.target_event_id}\u0000${addition.metric_id}\u0000${addition.unit ?? ''}`;
      if (factMetrics.has(metricKey)) throw new Error('fact_additions must not repeat the same target, metric_id and unit within one event');
      factMetrics.add(metricKey);
    }
  }
}

function validateFactCorrections(event) {
  if (event.event_type !== 'user_correction') {
    if (event.fact_corrections !== undefined) throw new Error('fact_corrections is only allowed for user_correction events');
    return;
  }
  if (!Array.isArray(event.fact_corrections) || event.fact_corrections.length < 1 || event.fact_corrections.length > 100) {
    throw new Error('fact_corrections must contain between 1 and 100 items');
  }
  if (event.facts.length !== 0) throw new Error('user_correction facts must be empty; use fact_corrections replacements');
  const keys = new Set();
  for (const [index, correction] of event.fact_corrections.entries()) {
    const label = `fact_corrections[${index}]`;
    if (!isPlainObject(correction)) throw new Error(`${label} must be an object`);
    assertOnlyKeys(correction, ALLOWED_FACT_CORRECTION_KEYS, label);
    if (typeof correction.target_event_id !== 'string' || !ID_PATTERN.test(correction.target_event_id)) throw new Error(`${label}.target_event_id is invalid`);
    if (correction.target_event_id === event.id) throw new Error(`${label} cannot target its own correction event`);
    if (!DOMAINS.has(correction.domain)) throw new Error(`${label}.domain is unsupported`);
    assertText(correction.name, `${label}.name`, { max: 120 });
    if (!FACT_CORRECTION_OPERATIONS.has(correction.operation)) throw new Error(`${label}.operation is invalid`);
    if (correction.operation === 'replace') {
      if (!isPlainObject(correction.replacement)) throw new Error(`${label}.replacement is required for replace`);
      assertOnlyKeys(correction.replacement, ALLOWED_FACT_REPLACEMENT_KEYS, `${label}.replacement`);
      if (!Object.hasOwn(correction.replacement, 'value')) throw new Error(`${label}.replacement.value is required`);
      const value = correction.replacement.value;
      if (!['string', 'number', 'boolean'].includes(typeof value) && value !== null) throw new Error(`${label}.replacement.value must be scalar`);
      if (correction.replacement.metric_id !== undefined && (typeof correction.replacement.metric_id !== 'string' || !METRIC_ID_PATTERN.test(correction.replacement.metric_id))) {
        throw new Error(`${label}.replacement.metric_id is invalid`);
      }
      assertText(correction.replacement.unit, `${label}.replacement.unit`, { max: 40, optional: true });
      assertText(correction.replacement.reference, `${label}.replacement.reference`, { max: 160, optional: true });
      if (!FACT_STATUSES.has(correction.replacement.status)) throw new Error(`${label}.replacement.status is required and must be supported`);
      if (typeof correction.replacement.publish !== 'boolean') throw new Error(`${label}.replacement.publish must be boolean`);
    } else if (correction.replacement !== undefined) {
      throw new Error(`${label}.replacement is not allowed for retract`);
    }
    const key = `${correction.target_event_id}\u0000${correction.domain}\u0000${correction.name}`;
    if (keys.has(key)) throw new Error('fact_corrections must be unique within an event');
    keys.add(key);
  }
}

function validateDeviceContext(event) {
  if (event.source.kind !== 'device') {
    if (event.device_context !== undefined) throw new Error('device_context is only allowed when source.kind is device');
    return;
  }
  if (!isPlainObject(event.device_context)) throw new Error('device_context is required when source.kind is device');
  assertOnlyKeys(event.device_context, ALLOWED_DEVICE_CONTEXT_KEYS, 'device_context');
  assertText(event.device_context.source_device, 'device_context.source_device', { max: 200 });
  assertText(event.device_context.source_app, 'device_context.source_app', { max: 200, optional: true });
  assertDateTime(event.device_context.start_time, 'device_context.start_time');
  assertDateTime(event.device_context.end_time, 'device_context.end_time');
  if (Date.parse(event.device_context.end_time) < Date.parse(event.device_context.start_time)) {
    throw new Error('device_context.end_time must be equal to or later than start_time');
  }
  if (!DEVICE_AGGREGATION_METHODS.has(event.device_context.aggregation_method)) {
    throw new Error('device_context.aggregation_method is unsupported');
  }
  if (event.device_context.sample_count !== undefined && (!Number.isInteger(event.device_context.sample_count) || event.device_context.sample_count < 1)) {
    throw new Error('device_context.sample_count must be a positive integer');
  }
}

function validateLifestyleReview(event) {
  if (event.event_type !== 'lifestyle_review') {
    if (event.lifestyle_review !== undefined) throw new Error('lifestyle_review is only allowed for lifestyle_review events');
    return;
  }
  if (!isPlainObject(event.lifestyle_review)) throw new Error('lifestyle_review is required for lifestyle_review events');
  if (event.source.kind !== 'vita') throw new Error('lifestyle_review events must use source.kind vita');
  if (event.facts.length !== 0) throw new Error('lifestyle_review events must not store observations as facts');
  const review = event.lifestyle_review;
  assertOnlyKeys(review, ALLOWED_LIFESTYLE_REVIEW_KEYS, 'lifestyle_review');
  if (!LIFESTYLE_REVIEW_SCOPES.has(review.scope)) throw new Error('lifestyle_review.scope is invalid');
  if (!Array.isArray(review.domains) || review.domains.length < 1 || review.domains.length > LIFESTYLE_REVIEW_DOMAINS.size) {
    throw new Error('lifestyle_review.domains must contain between 1 and 4 domains');
  }
  if (new Set(review.domains).size !== review.domains.length || review.domains.some((domain) => !LIFESTYLE_REVIEW_DOMAINS.has(domain))) {
    throw new Error('lifestyle_review.domains must be unique supported lifestyle domains');
  }
  if (review.scope === 'focused' && review.domains.length !== 1) throw new Error('a focused lifestyle review must select exactly one domain');
  if (review.scope === 'cross_domain' && review.domains.length < 2) throw new Error('a cross-domain lifestyle review must select at least two domains');
  if (review.domains.includes('measurement')) {
    if (!isPlainObject(review.measurement_metric)) throw new Error('measurement lifestyle reviews require measurement_metric');
    assertOnlyKeys(review.measurement_metric, ALLOWED_LIFESTYLE_MEASUREMENT_METRIC_KEYS, 'lifestyle_review.measurement_metric');
    if (typeof review.measurement_metric.metric_id !== 'string' || !METRIC_ID_PATTERN.test(review.measurement_metric.metric_id)) {
      throw new Error('lifestyle_review.measurement_metric.metric_id is invalid');
    }
    assertText(review.measurement_metric.unit, 'lifestyle_review.measurement_metric.unit', { max: 80 });
  } else if (review.measurement_metric !== undefined) {
    throw new Error('lifestyle_review.measurement_metric is only allowed when measurement is selected');
  }
  assertDateTime(review.reviewed_at, 'lifestyle_review.reviewed_at');
  assertDateTime(review.evidence_start, 'lifestyle_review.evidence_start');
  assertDateTime(review.evidence_end, 'lifestyle_review.evidence_end');
  const reviewedAt = Date.parse(review.reviewed_at);
  if (reviewedAt !== Date.parse(event.occurred_at)) throw new Error('lifestyle_review.reviewed_at must equal the review event time');
  if (Date.parse(review.evidence_start) > Date.parse(review.evidence_end)) throw new Error('lifestyle review evidence_start cannot be after evidence_end');
  if (Date.parse(review.evidence_end) > reviewedAt) throw new Error('lifestyle review evidence cannot extend past reviewed_at');
  if (!Array.isArray(review.reviewed_event_ids) || review.reviewed_event_ids.length < 1 || review.reviewed_event_ids.length > 500) {
    throw new Error('lifestyle_review.reviewed_event_ids must contain between 1 and 500 event ids');
  }
  if (new Set(review.reviewed_event_ids).size !== review.reviewed_event_ids.length
    || review.reviewed_event_ids.some((id) => typeof id !== 'string' || !ID_PATTERN.test(id) || id === event.id)) {
    throw new Error('lifestyle_review.reviewed_event_ids must contain unique valid evidence ids');
  }
  assertText(review.question, 'lifestyle_review.question', { max: 500 });
  if (!['has_constraints', 'none_stated', 'unknown'].includes(review.constraint_state)) throw new Error('lifestyle_review.constraint_state is invalid');
  assertTextArray(review.constraints, 'lifestyle_review.constraints', { max: 12, itemMax: 500 });
  if (review.constraint_state === 'has_constraints' && review.constraints.length === 0) throw new Error('known lifestyle review constraints must be described');
  if (review.constraint_state !== 'has_constraints' && review.constraints.length > 0) throw new Error('lifestyle review constraints contradict constraint_state');
  if (!LIFESTYLE_REVIEW_CAPACITIES.has(review.capacity)) throw new Error('lifestyle_review.capacity is invalid');
  assertTextArray(review.known_limitations, 'lifestyle_review.known_limitations', { max: 30, itemMax: 500 });
  assertTextArray(review.findings, 'lifestyle_review.findings', { min: 1, max: 12, itemMax: 1000 });
  if (!LIFESTYLE_REVIEW_DECISIONS.has(review.decision)) throw new Error('lifestyle_review.decision is invalid');
  if (review.capacity === 'observe_only' && review.decision !== 'observe_only') {
    throw new Error('observe-only capacity cannot produce a lifestyle adjustment');
  }
  if (review.decision === 'adjust_one') {
    if (!isPlainObject(review.adjustment)) throw new Error('adjust_one lifestyle reviews require one adjustment');
    assertOnlyKeys(review.adjustment, ALLOWED_LIFESTYLE_ADJUSTMENT_KEYS, 'lifestyle_review.adjustment');
    assertText(review.adjustment.variable, 'lifestyle_review.adjustment.variable', { max: 160 });
    assertText(review.adjustment.rationale, 'lifestyle_review.adjustment.rationale', { max: 1000 });
    assertText(review.adjustment.standard_action, 'lifestyle_review.adjustment.standard_action', { max: 800 });
    assertText(review.adjustment.light_action, 'lifestyle_review.adjustment.light_action', { max: 800 });
    assertDateTime(review.adjustment.review_at, 'lifestyle_review.adjustment.review_at');
    const reviewAt = Date.parse(review.adjustment.review_at);
    if (reviewAt <= reviewedAt) throw new Error('lifestyle adjustment review_at must be after reviewed_at');
    if (reviewAt - reviewedAt > 90 * 24 * 60 * 60 * 1000) throw new Error('lifestyle adjustment review_at must be within 90 days');
    assertTextArray(review.adjustment.observe, 'lifestyle_review.adjustment.observe', { min: 1, max: 12, itemMax: 500 });
    assertTextArray(review.adjustment.progress_signals, 'lifestyle_review.adjustment.progress_signals', { min: 1, max: 12, itemMax: 500 });
    assertTextArray(review.adjustment.stop_if, 'lifestyle_review.adjustment.stop_if', { min: 1, max: 12, itemMax: 500 });
  } else if (review.adjustment !== undefined) {
    throw new Error('observe-only and keep-current lifestyle reviews must not include an adjustment');
  }
}

export function validateEvent(event, { allowLegacyUnscopedFeedback = false, allowLegacyCareActionsWithoutEvaluation = false, allowLegacyCarePlan = false, allowLegacyOccurredAtPrecision = false, allowLegacySleepDateBasis = false, allowLegacyDailyEventGrain = false, allowLegacyFactValueQuality = false, allowLegacySourceWithoutEvidence = false, allowLegacyNonPortableSourcePath = false } = {}) {
  if (!isPlainObject(event)) throw new Error('event must be an object');
  assertOnlyKeys(event, ALLOWED_EVENT_KEYS, 'event');
  if (event.schema_version !== 1) throw new Error('schema_version must be 1');
  if (typeof event.id !== 'string' || !ID_PATTERN.test(event.id)) throw new Error('id must match evt-[a-z0-9-]');
  if (!EVENT_TYPES.has(event.event_type)) throw new Error(`unsupported event_type: ${event.event_type}`);
  assertDateTime(event.occurred_at, 'occurred_at');
  if (event.occurred_at_precision === undefined) {
    if (DAILY_EVENT_TYPES.includes(event.event_type) && !allowLegacyOccurredAtPrecision) {
      throw new Error('occurred_at_precision is required for daily health events');
    }
  } else if (!OCCURRED_AT_PRECISIONS.has(event.occurred_at_precision)) {
    throw new Error('occurred_at_precision is unsupported');
  }
  if (event.event_type === 'sleep') {
    if (event.sleep_date_basis === undefined && !allowLegacySleepDateBasis) {
      throw new Error('sleep_date_basis is required for sleep events');
    }
    if (event.sleep_date_basis !== undefined && !SLEEP_DATE_BASES.has(event.sleep_date_basis)) {
      throw new Error('sleep_date_basis is unsupported');
    }
  } else if (event.sleep_date_basis !== undefined) {
    throw new Error('sleep_date_basis is only allowed for sleep events');
  }
  assertDateTime(event.recorded_at, 'recorded_at');
  if (Date.parse(event.recorded_at) < Date.parse(event.occurred_at)) {
    throw new Error('recorded_at cannot be earlier than occurred_at');
  }

  if (!isPlainObject(event.source)) throw new Error('source must be an object');
  assertOnlyKeys(event.source, ALLOWED_SOURCE_KEYS, 'source');
  if (!SOURCE_KINDS.has(event.source.kind)) throw new Error(`unsupported source.kind: ${event.source.kind}`);
  assertText(event.source.title, 'source.title', { max: 160 });
  assertText(event.source.source_ref, 'source.source_ref', { max: 500, optional: true });
  assertText(event.source.original_path, 'source.original_path', { max: 1000, optional: true });
  if (event.source.sha256 !== undefined && (typeof event.source.sha256 !== 'string' || !SHA_PATTERN.test(event.source.sha256))) {
    throw new Error('source.sha256 must be a lowercase SHA-256');
  }
  if ((event.source.original_path !== undefined) !== (event.source.sha256 !== undefined)) {
    throw new Error('source.original_path and source.sha256 must be provided together');
  }
  if (event.source.original_path !== undefined
    && (path.isAbsolute(event.source.original_path) || path.win32.isAbsolute(event.source.original_path))
    && !allowLegacyNonPortableSourcePath) {
    throw new Error('source.original_path must use a portable workspace-relative path');
  }
  if (['medical_report', 'image', 'import'].includes(event.source.kind) && event.source.original_path === undefined && !allowLegacySourceWithoutEvidence) {
    throw new Error(`source.original_path and source.sha256 are required when source.kind is ${event.source.kind}`);
  }
  validateDeviceContext(event);

  if (!Array.isArray(event.facts)) throw new Error('facts must be an array');
  const expectedDailyFactDomain = DAILY_FACT_DOMAIN_BY_EVENT[event.event_type];
  const expectedMedicalFactDomains = MEDICAL_FACT_DOMAINS_BY_EVENT[event.event_type];
  if (expectedDailyFactDomain && event.facts.length === 0 && !allowLegacyDailyEventGrain) {
    throw new Error('daily health events must contain at least one fact');
  }
  const factNames = new Set();
  const factMetrics = new Set();
  for (const [index, fact] of event.facts.entries()) {
    if (!isPlainObject(fact)) throw new Error(`facts[${index}] must be an object`);
    assertOnlyKeys(fact, ALLOWED_FACT_KEYS, `facts[${index}]`);
    if (!DOMAINS.has(fact.domain)) throw new Error(`facts[${index}].domain is unsupported`);
    if (expectedDailyFactDomain && fact.domain !== expectedDailyFactDomain && !allowLegacyDailyEventGrain) {
      throw new Error(`${event.event_type} events may only contain ${expectedDailyFactDomain} facts; create a separate event for ${fact.domain}`);
    }
    if (expectedMedicalFactDomains && !expectedMedicalFactDomains.has(fact.domain)) {
      throw new Error(`${event.event_type} events may only contain ${[...expectedMedicalFactDomains].join(' or ')} facts; create a separate event for ${fact.domain}`);
    }
    assertText(fact.name, `facts[${index}].name`, { max: 120 });
    if (fact.metric_id !== undefined && (typeof fact.metric_id !== 'string' || !METRIC_ID_PATTERN.test(fact.metric_id))) {
      throw new Error(`facts[${index}].metric_id is invalid`);
    }
    if (!['string', 'number', 'boolean'].includes(typeof fact.value) && fact.value !== null && fact.value !== undefined) {
      throw new Error(`facts[${index}].value must be scalar`);
    }
    assertText(fact.unit, `facts[${index}].unit`, { max: 40, optional: true });
    assertText(fact.reference, `facts[${index}].reference`, { max: 160, optional: true });
    if (fact.status !== undefined && !FACT_STATUSES.has(fact.status)) throw new Error(`facts[${index}].status is unsupported`);
    if (typeof fact.publish !== 'boolean') throw new Error(`facts[${index}].publish must be boolean`);
    if (!Object.hasOwn(fact, 'value') && !allowLegacyFactValueQuality) {
      throw new Error(`facts[${index}].value is required; use null only for an explicit unknown non-daily fact`);
    }
    if (typeof fact.value === 'number' && !Number.isFinite(fact.value) && !allowLegacyFactValueQuality) {
      throw new Error(`facts[${index}].value must be a finite number`);
    }
    if (typeof fact.value === 'string' && fact.value.trim().length === 0 && !allowLegacyFactValueQuality) {
      throw new Error(`facts[${index}].value must not be blank`);
    }
    if (expectedDailyFactDomain && !isMeaningfulScalarValue(fact.value) && !allowLegacyDailyEventGrain) {
      throw new Error('daily health facts must have a non-null, non-blank value');
    }
    const nameKey = `${fact.domain}\u0000${fact.name}`;
    if (factNames.has(nameKey)) throw new Error(`facts must not repeat the same domain and name within one event: ${fact.domain}/${fact.name}`);
    factNames.add(nameKey);
    if (fact.metric_id !== undefined) {
      const metricKey = `${fact.metric_id}\u0000${fact.unit ?? ''}`;
      if (factMetrics.has(metricKey)) throw new Error(`facts must not repeat the same metric_id and unit within one event: ${fact.metric_id}/${fact.unit ?? ''}`);
      factMetrics.add(metricKey);
    }
  }

  assertText(event.notes, 'notes', { max: 10000, optional: true });
  if (event.tags !== undefined) {
    if (!Array.isArray(event.tags) || event.tags.some((tag) => typeof tag !== 'string' || tag.length > 60)) throw new Error('tags must be short text values');
    if (new Set(event.tags).size !== event.tags.length) throw new Error('tags must be unique');
  }
  if (!VISIBILITIES.has(event.visibility)) throw new Error(`unsupported visibility: ${event.visibility}`);

  if (!isPlainObject(event.public_summary)) throw new Error('public_summary must be an object');
  assertOnlyKeys(event.public_summary, ALLOWED_SUMMARY_KEYS, 'public_summary');
  assertText(event.public_summary.title, 'public_summary.title', { max: 120 });
  assertText(event.public_summary.summary, 'public_summary.summary', { max: 500 });
  if (event.public_summary.status !== undefined && !PUBLIC_STATUSES.has(event.public_summary.status)) throw new Error('public_summary.status is unsupported');

  if (event.event_type === 'care_plan' && event.care_actions === undefined && !allowLegacyCarePlan) {
    throw new Error('care_actions is required for new care plans');
  }
  validateCareActions(event, { allowLegacyCareActionsWithoutEvaluation, allowLegacyCarePlan });
  validateCareReviewBasis(event, { allowLegacyCarePlan });
  validateFactAnnotations(event);
  validateFactAdditions(event);
  validateSourceArchiveAnnotation(event);
  validateFactCorrections(event);
  validateLifestyleReview(event);

  if (event.event_type === 'action_feedback') {
    if (!isPlainObject(event.action_feedback)) throw new Error('action_feedback is required for action_feedback events');
    assertOnlyKeys(event.action_feedback, ALLOWED_FEEDBACK_KEYS, 'action_feedback');
    if (event.action_feedback.target_care_plan_event_id === undefined) {
      if (!allowLegacyUnscopedFeedback) throw new Error('action_feedback.target_care_plan_event_id is required');
    } else if (typeof event.action_feedback.target_care_plan_event_id !== 'string' || !ID_PATTERN.test(event.action_feedback.target_care_plan_event_id)) {
      throw new Error('action_feedback.target_care_plan_event_id is invalid');
    } else if (event.action_feedback.target_care_plan_event_id === event.id) {
      throw new Error('action_feedback cannot target its own event');
    }
    if (typeof event.action_feedback.action_id !== 'string' || !ACTION_ID_PATTERN.test(event.action_feedback.action_id)) throw new Error('action_feedback.action_id is invalid');
    if (!ACTION_RESULTS.has(event.action_feedback.result)) throw new Error('action_feedback.result is invalid');
    if (event.action_feedback.energy !== undefined && !['low', 'medium', 'high'].includes(event.action_feedback.energy)) throw new Error('action_feedback.energy is invalid');
    if (event.action_feedback.version !== undefined && !['standard', 'light'].includes(event.action_feedback.version)) throw new Error('action_feedback.version is invalid');
    for (const rating of ['difficulty', 'autonomy']) {
      const value = event.action_feedback[rating];
      if (value !== undefined && (!Number.isInteger(value) || value < 1 || value > 5)) throw new Error(`action_feedback.${rating} must be 1–5`);
    }
    assertText(event.action_feedback.note, 'action_feedback.note', { max: 1000, optional: true });
  } else if (event.action_feedback !== undefined) {
    throw new Error('action_feedback is only allowed for action_feedback events');
  }
  return event;
}

export function validateIntakeBundle(bundle) {
  if (!isPlainObject(bundle)) throw new Error('intake bundle must be an object');
  assertOnlyKeys(bundle, ALLOWED_BUNDLE_KEYS, 'intake bundle');
  if (bundle.schema_version !== 1) throw new Error('intake bundle schema_version must be 1');
  if (typeof bundle.batch_id !== 'string' || !BATCH_ID_PATTERN.test(bundle.batch_id)) throw new Error('batch_id must match batch-[a-z0-9-]');
  assertDateTime(bundle.received_at, 'received_at');
  assertText(bundle.source_title, 'source_title', { max: 200 });
  if (!Array.isArray(bundle.events) || bundle.events.length < 1 || bundle.events.length > 50) throw new Error('events must contain between 1 and 50 items');
  const receivedAt = Date.parse(bundle.received_at);
  const ids = new Set();
  const hashes = new Set();
  for (const [index, event] of bundle.events.entries()) {
    try {
      validateEvent(event);
    } catch (error) {
      throw new Error(`events[${index}]: ${error.message}`);
    }
    if (Date.parse(event.recorded_at) > receivedAt) {
      throw new Error(`events[${index}].recorded_at cannot be later than intake bundle received_at`);
    }
    if (ids.has(event.id)) throw new Error(`duplicate event id within bundle: ${event.id}`);
    ids.add(event.id);
    const hash = logicalEventHash(event);
    if (hashes.has(hash)) throw new Error(`duplicate logical event within bundle at index ${index}`);
    hashes.add(hash);
  }
  return bundle;
}

export function stableStringify(value) {
  if (Array.isArray(value)) return `[${value.map(stableStringify).join(',')}]`;
  if (isPlainObject(value)) {
    return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${stableStringify(value[key])}`).join(',')}}`;
  }
  return JSON.stringify(value);
}

export function logicalEventHash(event) {
  const logical = {
    schema_version: event.schema_version,
    event_type: event.event_type,
    occurred_at: event.occurred_at,
    ...(event.occurred_at_precision !== undefined ? { occurred_at_precision: event.occurred_at_precision } : {}),
    ...(event.sleep_date_basis !== undefined ? { sleep_date_basis: event.sleep_date_basis } : {}),
    source: event.source,
    facts: event.facts,
    notes: event.notes ?? null,
    tags: event.tags ?? [],
    visibility: event.visibility,
    public_summary: event.public_summary,
    ...(event.care_actions !== undefined ? { care_actions: event.care_actions } : {}),
    ...(event.care_review_basis !== undefined ? { care_review_basis: event.care_review_basis } : {}),
    ...(event.fact_annotations !== undefined ? { fact_annotations: event.fact_annotations } : {}),
    ...(event.fact_additions !== undefined ? { fact_additions: event.fact_additions } : {}),
    ...(event.source_archive_annotation !== undefined ? { source_archive_annotation: event.source_archive_annotation } : {}),
    ...(event.fact_corrections !== undefined ? { fact_corrections: event.fact_corrections } : {}),
    ...(event.device_context !== undefined ? { device_context: event.device_context } : {}),
    ...(event.lifestyle_review !== undefined ? { lifestyle_review: event.lifestyle_review } : {}),
    action_feedback: event.action_feedback ?? null,
  };
  return createHash('sha256').update(stableStringify(logical)).digest('hex');
}

export function fileSha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function isPathInside(candidatePath, parentPath) {
  const relative = path.relative(parentPath, candidatePath);
  return relative === '' || (!relative.startsWith(`..${path.sep}`) && relative !== '..' && !path.isAbsolute(relative));
}

function workspaceRelativePath(absolutePath, workspaceRoot) {
  if (!isPathInside(absolutePath, workspaceRoot)) throw new Error('captured source must remain inside the workspace');
  return path.relative(workspaceRoot, absolutePath).split(path.sep).join('/');
}

function normalizedSourceExtension(inputPath) {
  const extension = path.extname(inputPath).toLowerCase();
  return /^\.[a-z0-9]{1,10}$/.test(extension) ? extension : '.bin';
}

async function verifiedExistingSource({ candidatePath, sha256 }) {
  try {
    const candidateStat = await lstat(candidatePath);
    if (!candidateStat.isFile()) throw new Error(`captured source is not a regular file: ${candidatePath}`);
    const bytes = await readFile(candidatePath);
    if (fileSha256(bytes) !== sha256) throw new Error(`captured source hash mismatch: ${candidatePath}`);
    return true;
  } catch (error) {
    if (error?.code === 'ENOENT') return false;
    throw error;
  }
}

function registerCapturedSource({ db, candidatePath, privateRoot, sha256, sizeBytes, capturedAt }) {
  if (!isPathInside(candidatePath, privateRoot)) throw new Error('captured source registry path must remain inside private-data');
  const archivePath = path.relative(privateRoot, candidatePath).split(path.sep).join('/');
  const extension = path.extname(candidatePath).toLowerCase();
  db.prepare(`
    INSERT OR IGNORE INTO source_evidence (sha256, archive_path, size_bytes, extension, captured_at)
    VALUES (?, ?, ?, ?, ?)
  `).run(sha256, archivePath, sizeBytes, extension, capturedAt);
  const stored = db.prepare('SELECT archive_path, size_bytes, extension, captured_at FROM source_evidence WHERE sha256 = ?').get(sha256);
  if (!stored || stored.archive_path !== archivePath || stored.size_bytes !== sizeBytes || stored.extension !== extension) {
    throw new Error(`captured source registry mismatch: ${sha256}`);
  }
  return { archivePath, extension, capturedAt: stored.captured_at };
}

function capturedSourceResult({ status, candidatePath, workspaceRoot, sha256, sizeBytes, extension, capturedAt, intakeState }) {
  return {
    status,
    intake_state: intakeState,
    original_path: workspaceRelativePath(candidatePath, workspaceRoot),
    sha256,
    size_bytes: sizeBytes,
    extension,
    captured_at: capturedAt,
  };
}

export async function captureSourceEvidence({ db, inputPath, privateRoot, workspaceRoot = path.dirname(privateRoot), capturedAt = new Date().toISOString() }) {
  const absoluteInput = path.resolve(inputPath);
  const inputStat = await stat(absoluteInput);
  if (!inputStat.isFile()) throw new Error('capture-source requires a regular file');
  assertDateTime(capturedAt, 'capturedAt');
  const bytes = await readFile(absoluteInput);
  const sha256 = fileSha256(bytes);
  const inputExtension = normalizedSourceExtension(absoluteInput);

  const registered = db.prepare('SELECT archive_path, size_bytes, extension, captured_at FROM source_evidence WHERE sha256 = ?').get(sha256);
  if (registered) {
    const candidatePath = path.resolve(privateRoot, registered.archive_path);
    if (!isPathInside(candidatePath, privateRoot)) throw new Error(`captured source registry escapes private-data: ${sha256}`);
    if (!await verifiedExistingSource({ candidatePath, sha256 })) throw new Error(`captured source is missing: ${registered.archive_path}`);
    const intakeState = db.prepare('SELECT 1 FROM health_events WHERE source_sha256 = ? LIMIT 1').get(sha256) ? 'referenced' : 'staged';
    return capturedSourceResult({
      status: 'existing', candidatePath, workspaceRoot, sha256, sizeBytes: registered.size_bytes,
      extension: registered.extension, capturedAt: registered.captured_at, intakeState,
    });
  }

  const referencedRows = db.prepare('SELECT payload_json FROM health_events WHERE source_sha256 = ? ORDER BY julianday(occurred_at) DESC, id DESC').all(sha256);
  for (const row of referencedRows) {
    const source = JSON.parse(row.payload_json)?.source;
    if (!source?.original_path) continue;
    const candidatePath = path.isAbsolute(source.original_path)
      ? path.resolve(source.original_path)
      : path.resolve(workspaceRoot, source.original_path);
    if (!isPathInside(candidatePath, privateRoot)) continue;
    if (await verifiedExistingSource({ candidatePath, sha256 })) {
      return capturedSourceResult({
        status: 'existing', candidatePath, workspaceRoot, sha256, sizeBytes: bytes.length,
        extension: path.extname(candidatePath).toLowerCase() || inputExtension, capturedAt: null, intakeState: 'referenced',
      });
    }
  }

  const bucketRoot = path.join(privateRoot, 'sources', 'sha256', sha256.slice(0, 2));
  await mkdir(bucketRoot, { recursive: true, mode: 0o700 });
  const existingNames = await readdir(bucketRoot);
  const matchingName = existingNames.find((name) => name.startsWith(`${sha256}.`));
  if (matchingName) {
    const candidatePath = path.join(bucketRoot, matchingName);
    if (await verifiedExistingSource({ candidatePath, sha256 })) {
      const registry = registerCapturedSource({ db, candidatePath, privateRoot, sha256, sizeBytes: bytes.length, capturedAt });
      return capturedSourceResult({
        status: 'existing', candidatePath, workspaceRoot, sha256, sizeBytes: bytes.length,
        extension: registry.extension, capturedAt: registry.capturedAt, intakeState: 'staged',
      });
    }
  }

  const destinationPath = path.join(bucketRoot, `${sha256}${inputExtension}`);
  const temporaryPath = path.join(bucketRoot, `.${sha256}.${process.pid}.${randomUUID()}.tmp`);
  await writeFile(temporaryPath, bytes, { flag: 'wx', mode: 0o600 });
  let created = false;
  try {
    await link(temporaryPath, destinationPath);
    created = true;
  } catch (error) {
    if (error?.code !== 'EEXIST') throw error;
    await verifiedExistingSource({ candidatePath: destinationPath, sha256 });
  } finally {
    await rm(temporaryPath, { force: true });
  }

  try {
    const registry = registerCapturedSource({ db, candidatePath: destinationPath, privateRoot, sha256, sizeBytes: bytes.length, capturedAt });
    return capturedSourceResult({
      status: created ? 'captured' : 'existing', candidatePath: destinationPath, workspaceRoot, sha256,
      sizeBytes: bytes.length, extension: registry.extension, capturedAt: registry.capturedAt, intakeState: 'staged',
    });
  } catch (error) {
    if (created) await rm(destinationPath, { force: true });
    throw error;
  }
}

function validateSourceBundleIntakeContext(intakeContext, sourceCount, { optional = false } = {}) {
  if (intakeContext === undefined && optional) return null;
  if (!isPlainObject(intakeContext)) throw new Error('capture-bundle intake_context is required');
  assertOnlyKeys(intakeContext, ALLOWED_SOURCE_BUNDLE_INTAKE_CONTEXT_KEYS, 'capture-bundle intake_context');
  if (!SOURCE_BUNDLE_MATERIAL_TYPES.has(intakeContext.material_type)) throw new Error('capture-bundle intake_context.material_type is unsupported');
  if (!Number.isInteger(intakeContext.expected_file_count)
    || intakeContext.expected_file_count < 1
    || intakeContext.expected_file_count > 500) {
    throw new Error('capture-bundle intake_context.expected_file_count must be an integer between 1 and 500');
  }
  if (intakeContext.expected_file_count !== sourceCount) {
    throw new Error(`capture-bundle expected ${intakeContext.expected_file_count} files but received ${sourceCount}`);
  }
  if (!SOURCE_BUNDLE_FILE_STRUCTURES.has(intakeContext.file_structure)) throw new Error('capture-bundle intake_context.file_structure is unsupported');
  if (intakeContext.file_structure === 'single_file' && sourceCount !== 1) {
    throw new Error('capture-bundle single_file structure requires exactly one file');
  }
  if (intakeContext.file_structure !== 'single_file' && sourceCount < 2) {
    throw new Error('capture-bundle multi-file structure requires at least two files');
  }
  if (!SOURCE_BUNDLE_COMPLETENESS_STATES.has(intakeContext.completeness)) throw new Error('capture-bundle intake_context.completeness is unsupported');
  if (!SOURCE_BUNDLE_CONCLUSION_STATES.has(intakeContext.conclusion_state)) throw new Error('capture-bundle intake_context.conclusion_state is unsupported');
  if (intakeContext.material_type === 'physical_exam') {
    if (intakeContext.conclusion_state === 'not_applicable') {
      throw new Error('capture-bundle physical_exam requires an explicit conclusion_state');
    }
    if (intakeContext.completeness === 'complete' && intakeContext.conclusion_state === 'not_sent') {
      throw new Error('capture-bundle complete physical_exam cannot have an unsent conclusion page');
    }
  } else if (intakeContext.conclusion_state !== 'not_applicable') {
    throw new Error('capture-bundle conclusion_state must be not_applicable outside physical_exam');
  }
  return {
    material_type: intakeContext.material_type,
    expected_file_count: intakeContext.expected_file_count,
    file_structure: intakeContext.file_structure,
    completeness: intakeContext.completeness,
    conclusion_state: intakeContext.conclusion_state,
  };
}

function capturedBundleResult({ status, manifestPath, workspaceRoot, sha256, memberCount, totalBytes, capturedAt, intakeState, intakeContext }) {
  return {
    status,
    intake_state: intakeState,
    original_path: workspaceRelativePath(manifestPath, workspaceRoot),
    sha256,
    source_count: memberCount,
    total_bytes: totalBytes,
    intake_context: intakeContext,
    captured_at: capturedAt,
  };
}

async function verifyExistingSourceBundle({ manifestPath, sha256, sourcePathLabel }) {
  try {
    const manifestStat = await lstat(manifestPath);
    if (!manifestStat.isFile()) throw new Error(`captured source bundle manifest is not a regular file: ${manifestPath}`);
    const bytes = await readFile(manifestPath);
    if (fileSha256(bytes) !== sha256) throw new Error(`captured source bundle manifest hash mismatch: ${manifestPath}`);
    const verified = await verifySourceBundleManifest({
      event: { source: { kind: 'medical_report', original_path: sourcePathLabel } },
      sourcePath: manifestPath,
      bytes,
    });
    if (!verified) throw new Error(`captured source bundle manifest is unsupported: ${manifestPath}`);
    return verified;
  } catch (error) {
    if (error?.code === 'ENOENT') return null;
    throw error;
  }
}

export async function captureSourceBundle({ db, inputPaths, intakeContext, privateRoot, workspaceRoot = path.dirname(privateRoot), capturedAt = new Date().toISOString() }) {
  if (!Array.isArray(inputPaths) || inputPaths.length < 1 || inputPaths.length > 500) {
    throw new Error('capture-bundle requires between 1 and 500 files');
  }
  const normalizedIntakeContext = validateSourceBundleIntakeContext(intakeContext, inputPaths.length);
  assertDateTime(capturedAt, 'capturedAt');
  const members = [];
  const seenHashes = new Set();
  for (const [index, inputPath] of inputPaths.entries()) {
    const absoluteInput = path.resolve(inputPath);
    const inputStat = await lstat(absoluteInput);
    if (!inputStat.isFile()) throw new Error(`capture-bundle files[${index}] must be a regular file`);
    const bytes = await readFile(absoluteInput);
    const sha256 = fileSha256(bytes);
    if (seenHashes.has(sha256)) throw new Error(`capture-bundle contains duplicate content at files[${index}]`);
    seenHashes.add(sha256);
    const extension = normalizedSourceExtension(absoluteInput);
    members.push({
      name: `${String(index + 1).padStart(3, '0')}${extension}`,
      sha256,
      size_bytes: bytes.length,
      bytes,
    });
  }
  const manifest = {
    schema_version: 2,
    source_count: members.length,
    intake_context: normalizedIntakeContext,
    files: members.map(({ name, sha256, size_bytes: sizeBytes }) => ({ name, sha256, size_bytes: sizeBytes })),
  };
  const manifestBytes = Buffer.from(`${JSON.stringify(manifest, null, 2)}\n`);
  const bundleSha256 = fileSha256(manifestBytes);
  const totalBytes = members.reduce((sum, member) => sum + member.size_bytes, 0);
  const registered = db.prepare('SELECT archive_path, size_bytes, captured_at FROM source_evidence WHERE sha256 = ?').get(bundleSha256);
  if (registered) {
    const manifestPath = path.resolve(privateRoot, registered.archive_path);
    if (!isPathInside(manifestPath, privateRoot)) throw new Error(`captured source registry escapes private-data: ${bundleSha256}`);
    const verified = await verifyExistingSourceBundle({ manifestPath, sha256: bundleSha256, sourcePathLabel: registered.archive_path });
    if (!verified || verified.member_count !== members.length || registered.size_bytes !== manifestBytes.length) {
      throw new Error(`captured source bundle registry mismatch: ${bundleSha256}`);
    }
    const intakeState = db.prepare('SELECT 1 FROM health_events WHERE source_sha256 = ? LIMIT 1').get(bundleSha256) ? 'referenced' : 'staged';
    return capturedBundleResult({
      status: 'existing', manifestPath, workspaceRoot, sha256: bundleSha256,
      memberCount: members.length, totalBytes, capturedAt: registered.captured_at, intakeState, intakeContext: normalizedIntakeContext,
    });
  }

  const bucketRoot = path.join(privateRoot, 'source-bundles', 'sha256', bundleSha256.slice(0, 2));
  const bundleRoot = path.join(bucketRoot, bundleSha256);
  const manifestPath = path.join(bundleRoot, 'manifest.json');
  await mkdir(bucketRoot, { recursive: true, mode: 0o700 });
  const existing = await verifyExistingSourceBundle({ manifestPath, sha256: bundleSha256, sourcePathLabel: workspaceRelativePath(manifestPath, workspaceRoot) });
  if (existing) {
    const registry = registerCapturedSource({ db, candidatePath: manifestPath, privateRoot, sha256: bundleSha256, sizeBytes: manifestBytes.length, capturedAt });
    return capturedBundleResult({
      status: 'existing', manifestPath, workspaceRoot, sha256: bundleSha256,
      memberCount: existing.member_count, totalBytes, capturedAt: registry.capturedAt, intakeState: 'staged', intakeContext: normalizedIntakeContext,
    });
  }

  const temporaryRoot = path.join(bucketRoot, `.${bundleSha256}.${process.pid}.${randomUUID()}.tmp`);
  let created = false;
  try {
    await mkdir(path.join(temporaryRoot, 'originals'), { recursive: true, mode: 0o700 });
    for (const member of members) {
      await writeFile(path.join(temporaryRoot, 'originals', member.name), member.bytes, { flag: 'wx', mode: 0o600 });
    }
    await writeFile(path.join(temporaryRoot, 'manifest.json'), manifestBytes, { flag: 'wx', mode: 0o600 });
    try {
      await rename(temporaryRoot, bundleRoot);
      created = true;
    } catch (error) {
      if (!['EEXIST', 'ENOTEMPTY'].includes(error?.code)) throw error;
      const racedExisting = await verifyExistingSourceBundle({ manifestPath, sha256: bundleSha256, sourcePathLabel: workspaceRelativePath(manifestPath, workspaceRoot) });
      if (!racedExisting) throw new Error(`captured source bundle is missing after concurrent creation: ${bundleSha256}`);
    }
  } finally {
    if (!created) await rm(temporaryRoot, { recursive: true, force: true });
  }

  try {
    const registry = registerCapturedSource({ db, candidatePath: manifestPath, privateRoot, sha256: bundleSha256, sizeBytes: manifestBytes.length, capturedAt });
    return capturedBundleResult({
      status: created ? 'captured' : 'existing', manifestPath, workspaceRoot, sha256: bundleSha256,
      memberCount: members.length, totalBytes, capturedAt: registry.capturedAt, intakeState: 'staged', intakeContext: normalizedIntakeContext,
    });
  } catch (error) {
    if (created) await rm(bundleRoot, { recursive: true, force: true });
    throw error;
  }
}

export function openStore(dbPath) {
  const db = new DatabaseSync(dbPath);
  db.exec('PRAGMA foreign_keys = ON');
  db.exec('PRAGMA journal_mode = WAL');
  db.exec('PRAGMA synchronous = FULL');
  return db;
}

function migrateLogicalHashVersion(db) {
  const current = db.prepare("SELECT value FROM store_meta WHERE key = 'logical_hash_version'").get();
  if (current?.value === '2') return;
  if (current && current.value !== '2') throw new Error(`unsupported logical hash version: ${current.value}`);

  const rows = db.prepare('SELECT id, content_sha256, payload_json FROM health_events ORDER BY id').all();
  const updates = rows.map((row) => ({
    id: row.id,
    old_hash: row.content_sha256,
    new_hash: logicalEventHash(JSON.parse(row.payload_json)),
  })).filter((row) => row.old_hash !== row.new_hash);
  const finalHashes = rows.map((row) => updates.find((update) => update.id === row.id)?.new_hash ?? row.content_sha256);
  if (new Set(finalHashes).size !== finalHashes.length) throw new Error('logical hash migration would create duplicate events');

  db.exec('BEGIN IMMEDIATE');
  try {
    const updateHash = db.prepare('UPDATE health_events SET content_sha256 = ? WHERE id = ?');
    for (const row of updates) {
      const temporaryHash = createHash('sha256').update(`vita-hash-migration:${row.id}:${row.old_hash}`).digest('hex');
      updateHash.run(temporaryHash, row.id);
    }
    for (const row of updates) updateHash.run(row.new_hash, row.id);
    db.prepare("INSERT INTO store_meta (key, value) VALUES ('logical_hash_version', '2')").run();
    db.exec('COMMIT');
  } catch (error) {
    try { db.exec('ROLLBACK'); } catch {}
    throw error;
  }
}

export function initSchema(db) {
  db.exec(`
    CREATE TABLE IF NOT EXISTS store_meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    ) STRICT;
  `);
  db.exec(`
    CREATE TABLE IF NOT EXISTS health_events (
      id TEXT PRIMARY KEY,
      schema_version INTEGER NOT NULL CHECK (schema_version = 1),
      event_type TEXT NOT NULL,
      occurred_at TEXT NOT NULL,
      recorded_at TEXT NOT NULL,
      source_kind TEXT NOT NULL,
      source_title TEXT NOT NULL,
      source_ref TEXT,
      source_sha256 TEXT,
      content_sha256 TEXT NOT NULL UNIQUE,
      visibility TEXT NOT NULL CHECK (visibility IN ('private', 'publishable')),
      public_title TEXT NOT NULL,
      public_summary TEXT NOT NULL,
      public_status TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      archive_path TEXT NOT NULL UNIQUE,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    ) STRICT;
  `);
  db.exec(`
    CREATE TABLE IF NOT EXISTS source_evidence (
      sha256 TEXT PRIMARY KEY CHECK (length(sha256) = 64),
      archive_path TEXT NOT NULL UNIQUE,
      size_bytes INTEGER NOT NULL CHECK (size_bytes >= 0),
      extension TEXT NOT NULL,
      captured_at TEXT NOT NULL
    ) STRICT;
  `);
  db.exec(`
    CREATE TABLE IF NOT EXISTS health_facts (
      id INTEGER PRIMARY KEY,
      event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
      domain TEXT NOT NULL,
      name TEXT NOT NULL,
      metric_id TEXT,
      value_number REAL,
      value_text TEXT,
      unit TEXT,
      reference_text TEXT,
      status TEXT NOT NULL,
      publish INTEGER NOT NULL CHECK (publish IN (0, 1)),
      CHECK ((value_number IS NULL) != (value_text IS NULL) OR (value_number IS NULL AND value_text IS NULL))
    ) STRICT;
  `);
  const factColumns = new Set(db.prepare('PRAGMA table_info(health_facts)').all().map((column) => column.name));
  if (!factColumns.has('reference_text')) db.exec('ALTER TABLE health_facts ADD COLUMN reference_text TEXT');
  if (!factColumns.has('metric_id')) db.exec('ALTER TABLE health_facts ADD COLUMN metric_id TEXT');
  db.exec(`
    CREATE TABLE IF NOT EXISTS action_feedback (
      id TEXT PRIMARY KEY,
      event_id TEXT NOT NULL UNIQUE REFERENCES health_events(id) ON DELETE CASCADE,
      target_care_plan_event_id TEXT REFERENCES health_events(id),
      action_id TEXT NOT NULL,
      result TEXT NOT NULL CHECK (result IN ('started', 'completed', 'skipped', 'adjusted', 'paused', 'resumed')),
      energy TEXT,
      action_version TEXT,
      difficulty INTEGER,
      autonomy INTEGER,
      note TEXT,
      occurred_at TEXT NOT NULL
    ) STRICT;
  `);
  const feedbackColumns = new Set(db.prepare('PRAGMA table_info(action_feedback)').all().map((column) => column.name));
  if (!feedbackColumns.has('target_care_plan_event_id')) {
    db.exec('ALTER TABLE action_feedback ADD COLUMN target_care_plan_event_id TEXT REFERENCES health_events(id)');
  }
  const feedbackTableSql = db.prepare("SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = 'action_feedback'").get()?.sql ?? '';
  if (!feedbackTableSql.includes("'started'")) {
    db.exec(`
      CREATE TABLE action_feedback_migrated (
        id TEXT PRIMARY KEY,
        event_id TEXT NOT NULL UNIQUE REFERENCES health_events(id) ON DELETE CASCADE,
        target_care_plan_event_id TEXT REFERENCES health_events(id),
        action_id TEXT NOT NULL,
        result TEXT NOT NULL CHECK (result IN ('started', 'completed', 'skipped', 'adjusted', 'paused', 'resumed')),
        energy TEXT,
        action_version TEXT,
        difficulty INTEGER,
        autonomy INTEGER,
        note TEXT,
        occurred_at TEXT NOT NULL
      ) STRICT;
      INSERT INTO action_feedback_migrated (
        id, event_id, target_care_plan_event_id, action_id, result, energy,
        action_version, difficulty, autonomy, note, occurred_at
      )
      SELECT id, event_id, target_care_plan_event_id, action_id, result, energy,
        action_version, difficulty, autonomy, note, occurred_at
      FROM action_feedback;
      DROP TABLE action_feedback;
      ALTER TABLE action_feedback_migrated RENAME TO action_feedback;
    `);
  }
  db.exec(`
    CREATE TABLE IF NOT EXISTS fact_annotations (
      id INTEGER PRIMARY KEY,
      annotation_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
      target_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
      domain TEXT NOT NULL,
      name TEXT NOT NULL,
      reference_text TEXT,
      metric_id TEXT,
      source_member TEXT,
      CHECK (reference_text IS NOT NULL OR metric_id IS NOT NULL OR source_member IS NOT NULL),
      UNIQUE (annotation_event_id, target_event_id, domain, name)
    ) STRICT;
  `);
  const annotationColumns = db.prepare('PRAGMA table_info(fact_annotations)').all();
  const annotationColumnNames = new Set(annotationColumns.map((column) => column.name));
  if (!annotationColumnNames.has('metric_id') || !annotationColumnNames.has('source_member') || annotationColumns.find((column) => column.name === 'reference_text')?.notnull === 1) {
    const metricProjection = annotationColumnNames.has('metric_id') ? 'metric_id' : 'NULL';
    const sourceMemberProjection = annotationColumnNames.has('source_member') ? 'source_member' : 'NULL';
    db.exec(`
      CREATE TABLE fact_annotations_migrated (
        id INTEGER PRIMARY KEY,
        annotation_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
        target_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
        domain TEXT NOT NULL,
        name TEXT NOT NULL,
        reference_text TEXT,
        metric_id TEXT,
        source_member TEXT,
        CHECK (reference_text IS NOT NULL OR metric_id IS NOT NULL OR source_member IS NOT NULL),
        UNIQUE (annotation_event_id, target_event_id, domain, name)
      ) STRICT;
      INSERT INTO fact_annotations_migrated (id, annotation_event_id, target_event_id, domain, name, reference_text, metric_id, source_member)
      SELECT id, annotation_event_id, target_event_id, domain, name, reference_text, ${metricProjection}, ${sourceMemberProjection} FROM fact_annotations;
      DROP TABLE fact_annotations;
      ALTER TABLE fact_annotations_migrated RENAME TO fact_annotations;
    `);
  }
  db.exec(`
    CREATE TABLE IF NOT EXISTS fact_additions (
      id INTEGER PRIMARY KEY,
      addition_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
      target_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
      domain TEXT NOT NULL,
      name TEXT NOT NULL,
      metric_id TEXT,
      value_number REAL,
      value_text TEXT,
      unit TEXT,
      reference_text TEXT,
      status TEXT NOT NULL,
      publish INTEGER NOT NULL CHECK (publish IN (0, 1)),
      CHECK ((value_number IS NULL) != (value_text IS NULL) OR (value_number IS NULL AND value_text IS NULL)),
      UNIQUE (target_event_id, domain, name)
    ) STRICT;
  `);
  db.exec(`
    CREATE TABLE IF NOT EXISTS fact_corrections (
      id INTEGER PRIMARY KEY,
      correction_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
      target_event_id TEXT NOT NULL REFERENCES health_events(id) ON DELETE CASCADE,
      domain TEXT NOT NULL,
      name TEXT NOT NULL,
      operation TEXT NOT NULL CHECK (operation IN ('replace', 'retract')),
      replacement_json TEXT,
      CHECK (
        (operation = 'replace' AND replacement_json IS NOT NULL)
        OR (operation = 'retract' AND replacement_json IS NULL)
      ),
      UNIQUE (correction_event_id, target_event_id, domain, name)
    ) STRICT;
  `);
  db.exec('CREATE INDEX IF NOT EXISTS idx_health_events_type_occurred ON health_events(event_type, occurred_at DESC)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_health_events_occurred ON health_events(occurred_at DESC)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_health_events_source_sha256 ON health_events(source_sha256)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_health_facts_domain_name ON health_facts(domain, name)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_health_facts_metric_id ON health_facts(metric_id) WHERE metric_id IS NOT NULL');
  db.exec('CREATE UNIQUE INDEX IF NOT EXISTS idx_health_facts_event_name_unique ON health_facts(event_id, domain, name)');
  db.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_health_facts_event_metric_unit_unique ON health_facts(event_id, metric_id, COALESCE(unit, '')) WHERE metric_id IS NOT NULL");
  db.exec("CREATE INDEX IF NOT EXISTS idx_health_events_publishable ON health_events(occurred_at DESC) WHERE visibility = 'publishable'");
  db.exec('CREATE INDEX IF NOT EXISTS idx_action_feedback_action_occurred ON action_feedback(action_id, occurred_at DESC)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_action_feedback_target ON action_feedback(target_care_plan_event_id, action_id, occurred_at DESC)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_fact_annotations_target ON fact_annotations(target_event_id, domain, name)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_fact_additions_target ON fact_additions(target_event_id, domain, name)');
  db.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_fact_additions_target_metric_unit_unique ON fact_additions(target_event_id, metric_id, COALESCE(unit, '')) WHERE metric_id IS NOT NULL");
  db.exec('CREATE INDEX IF NOT EXISTS idx_fact_corrections_target ON fact_corrections(target_event_id, domain, name)');
  migrateLogicalHashVersion(db);
  db.exec('PRAGMA optimize');
}

function archiveRelativePath(event) {
  const date = calendarDayKey(event.occurred_at);
  if (!date) throw new Error('event occurred_at cannot be converted to the archive timezone');
  const [year, month, day] = date.split('-');
  return path.join('events', year, month, day, `${event.id}.json`);
}

async function assertSourceInsidePrivateRoot({ sourcePath, privateRoot, sourcePathLabel }) {
  const resolvedSource = path.resolve(sourcePath);
  const resolvedPrivateRoot = path.resolve(privateRoot);
  if (!isPathInside(resolvedSource, resolvedPrivateRoot)) {
    throw new Error(`source evidence must be stored inside private-data: ${sourcePathLabel}`);
  }
  const canonicalSource = await realpath(resolvedSource);
  const canonicalPrivateRoot = await realpath(resolvedPrivateRoot);
  if (!isPathInside(canonicalSource, canonicalPrivateRoot)) {
    throw new Error(`source evidence escapes private-data through a linked path: ${sourcePathLabel}`);
  }
}

function assertPortableSourcePath({ sourcePath, sourcePathLabel, workspaceRoot }) {
  if (path.isAbsolute(sourcePathLabel) || path.win32.isAbsolute(sourcePathLabel)) {
    throw new Error(`source evidence path must be portable and workspace-relative: ${sourcePathLabel}`);
  }
  const canonicalRelativePath = workspaceRelativePath(path.resolve(sourcePath), path.resolve(workspaceRoot));
  if (sourcePathLabel !== canonicalRelativePath) {
    throw new Error(`source evidence path must use its canonical workspace-relative form: ${canonicalRelativePath}`);
  }
}

async function verifySourceEvidence(event, workspaceRoot, privateRoot) {
  if (!event.source.original_path) return;
  const sourcePath = path.isAbsolute(event.source.original_path)
    ? event.source.original_path
    : path.join(workspaceRoot, event.source.original_path);
  if (!isPathInside(path.resolve(sourcePath), path.resolve(privateRoot))) {
    throw new Error(`source evidence must be stored inside private-data: ${event.source.original_path}`);
  }
  assertPortableSourcePath({ sourcePath, sourcePathLabel: event.source.original_path, workspaceRoot });
  if (!existsSync(sourcePath)) throw new Error(`source evidence is missing: ${event.source.original_path}`);
  if (!(await lstat(sourcePath)).isFile()) throw new Error(`source evidence is not a regular file: ${event.source.original_path}`);
  await assertSourceInsidePrivateRoot({ sourcePath, privateRoot, sourcePathLabel: event.source.original_path });
  const bytes = await readFile(sourcePath);
  if (fileSha256(bytes) !== event.source.sha256) throw new Error(`source evidence hash mismatch: ${event.source.original_path}`);
  await verifySourceBundleForEvent({ event, sourcePath, bytes });
}

function validateSourceBundleEventCompatibility(event, intakeContext) {
  if (!intakeContext || !event?.event_type) return;
  const allowedEventTypes = SOURCE_BUNDLE_EVENT_TYPES_BY_MATERIAL[intakeContext.material_type];
  if (!allowedEventTypes?.has(event.event_type)) {
    throw new Error(`source bundle material_type ${intakeContext.material_type} is incompatible with event_type ${event.event_type}: ${event.source.original_path}`);
  }
  const allowedSourceKinds = SOURCE_BUNDLE_SOURCE_KINDS_BY_MATERIAL[intakeContext.material_type];
  if (!allowedSourceKinds?.has(event.source.kind)) {
    throw new Error(`source bundle material_type ${intakeContext.material_type} is incompatible with source.kind ${event.source.kind}: ${event.source.original_path}`);
  }
}

async function verifySourceBundleForEvent({ event, sourcePath, bytes }) {
  const verification = await verifySourceBundleManifest({ event, sourcePath, bytes });
  if (verification) validateSourceBundleEventCompatibility(event, verification.intake_context);
  return verification;
}

async function verifySourceBundleManifest({ event, sourcePath, bytes }) {
  if (!['medical_report', 'device', 'import'].includes(event.source.kind) || path.basename(sourcePath) !== 'manifest.json') return null;
  let manifest;
  try {
    manifest = JSON.parse(bytes.toString('utf8'));
  } catch {
    throw new Error(`source bundle manifest is invalid JSON: ${event.source.original_path}`);
  }
  if (!Object.hasOwn(manifest, 'files') && !Object.hasOwn(manifest, 'source_count')) return null;
  if (![1, 2].includes(manifest.schema_version)) throw new Error(`source bundle schema_version must be 1 or 2: ${event.source.original_path}`);
  if (!Array.isArray(manifest.files) || manifest.files.length < 1 || manifest.files.length > 500) {
    throw new Error(`source bundle files must contain between 1 and 500 items: ${event.source.original_path}`);
  }
  if (!Number.isInteger(manifest.source_count) || manifest.source_count !== manifest.files.length) {
    throw new Error(`source bundle count mismatch: ${event.source.original_path}`);
  }
  const intakeContext = validateSourceBundleIntakeContext(
    manifest.intake_context,
    manifest.source_count,
    { optional: manifest.schema_version === 1 },
  );
  const originalsRoot = path.join(path.dirname(sourcePath), 'originals');
  const listedNames = new Set();
  for (const [index, member] of manifest.files.entries()) {
    if (!isPlainObject(member)) throw new Error(`source bundle files[${index}] must be an object`);
    if (!isValidSourceMemberName(member.name)) {
      throw new Error(`source bundle files[${index}].name is invalid`);
    }
    if (listedNames.has(member.name)) throw new Error(`source bundle member names must be unique: ${member.name}`);
    listedNames.add(member.name);
    if (typeof member.sha256 !== 'string' || !SHA_PATTERN.test(member.sha256)) throw new Error(`source bundle files[${index}].sha256 is invalid`);
    if (member.role !== undefined) assertText(member.role, `source bundle files[${index}].role`, { max: 120 });
    if (member.size_bytes !== undefined && (!Number.isInteger(member.size_bytes) || member.size_bytes < 0)) {
      throw new Error(`source bundle files[${index}].size_bytes must be a non-negative integer`);
    }
    const memberPath = path.join(originalsRoot, member.name);
    let memberStat;
    try { memberStat = await lstat(memberPath); } catch (error) {
      if (error?.code === 'ENOENT') throw new Error(`source bundle member is missing: ${member.name}`);
      throw error;
    }
    if (!memberStat.isFile()) throw new Error(`source bundle member is not a regular file: ${member.name}`);
    if (member.size_bytes !== undefined && memberStat.size !== member.size_bytes) throw new Error(`source bundle member size mismatch: ${member.name}`);
    if (fileSha256(await readFile(memberPath)) !== member.sha256) throw new Error(`source bundle member hash mismatch: ${member.name}`);
  }
  let actualEntries;
  try { actualEntries = await readdir(originalsRoot, { withFileTypes: true }); } catch (error) {
    if (error?.code === 'ENOENT') throw new Error(`source bundle originals directory is missing: ${event.source.original_path}`);
    throw error;
  }
  for (const entry of actualEntries) {
    if (!entry.isFile()) throw new Error(`source bundle originals contains a non-file entry: ${entry.name}`);
    if (!listedNames.has(entry.name)) throw new Error(`source bundle contains an unlisted member: ${entry.name}`);
  }
  if (actualEntries.length !== manifest.files.length) throw new Error(`source bundle member count mismatch: ${event.source.original_path}`);
  return { member_count: manifest.files.length, member_names: [...listedNames], intake_context: intakeContext };
}

async function verifyFactAnnotationSources({ db, event, candidateEvents = [], workspaceRoot, privateRoot }) {
  const annotations = (event.fact_annotations ?? []).filter((annotation) => annotation.source_member !== undefined);
  if (!annotations.length) return;
  const candidatesById = new Map(candidateEvents.map((candidate) => [candidate.id, candidate]));
  const verifiedTargets = new Map();
  for (const annotation of annotations) {
    let verification = verifiedTargets.get(annotation.target_event_id);
    if (!verification) {
      const stored = db.prepare('SELECT payload_json FROM health_events WHERE id = ?').get(annotation.target_event_id);
      const target = candidatesById.get(annotation.target_event_id) ?? (stored ? JSON.parse(stored.payload_json) : null);
      if (!target) throw new Error(`fact annotation source target is missing: ${annotation.target_event_id}`);
      if (target.source?.kind !== 'medical_report' || !target.source.original_path || path.basename(target.source.original_path) !== 'manifest.json' || !target.source.sha256) {
        throw new Error(`fact annotation source target has no medical report manifest: ${annotation.target_event_id}`);
      }
      const sourcePath = path.isAbsolute(target.source.original_path)
        ? target.source.original_path
        : path.join(workspaceRoot, target.source.original_path);
      if (!isPathInside(path.resolve(sourcePath), path.resolve(privateRoot))) {
        throw new Error(`source evidence must be stored inside private-data: ${target.source.original_path}`);
      }
      assertPortableSourcePath({ sourcePath, sourcePathLabel: target.source.original_path, workspaceRoot });
      if (!existsSync(sourcePath)) throw new Error(`source evidence is missing: ${target.source.original_path}`);
      if (!(await lstat(sourcePath)).isFile()) throw new Error(`source evidence is not a regular file: ${target.source.original_path}`);
      await assertSourceInsidePrivateRoot({ sourcePath, privateRoot, sourcePathLabel: target.source.original_path });
      const bytes = await readFile(sourcePath);
      if (fileSha256(bytes) !== target.source.sha256) throw new Error(`source evidence hash mismatch: ${target.source.original_path}`);
      verification = await verifySourceBundleForEvent({ event: target, sourcePath, bytes });
      if (!verification) throw new Error(`fact annotation source target has no source bundle: ${annotation.target_event_id}`);
      verifiedTargets.set(annotation.target_event_id, verification);
    }
    if (!verification.member_names.includes(annotation.source_member)) {
      throw new Error(`fact annotation source member is missing: ${annotation.target_event_id}/${annotation.source_member}`);
    }
  }
}

function verifyCareReviewEvidence({ db, event, candidateEvents = [] }) {
  if (event.event_type !== 'care_plan' || !event.care_review_basis) return;
  const existing = db.prepare("SELECT id, event_type, occurred_at, recorded_at FROM health_events WHERE event_type != 'care_plan'").all();
  const candidates = candidateEvents
    .filter((candidate) => candidate.id !== event.id && candidate.event_type !== 'care_plan')
    .map((candidate) => ({ id: candidate.id, event_type: candidate.event_type, occurred_at: candidate.occurred_at, recorded_at: candidate.recorded_at }));
  const evidenceById = new Map([...existing, ...candidates].map((row) => [row.id, row]));
  const reviewedIds = new Set(event.care_review_basis.reviewed_event_ids);
  for (const id of reviewedIds) {
    const reviewed = evidenceById.get(id);
    if (!reviewed) throw new Error(`care review basis references a missing event: ${id}`);
    if (Date.parse(reviewed.occurred_at) > Date.parse(event.occurred_at)) throw new Error(`care review basis references evidence after the plan: ${id}`);
    if (Date.parse(reviewed.recorded_at) > Date.parse(event.care_review_basis.reviewed_at)) throw new Error(`care review basis references evidence recorded after the review: ${id}`);
  }
  const required = [...evidenceById.values()].filter((row) => Date.parse(row.occurred_at) <= Date.parse(event.occurred_at));
  const omitted = required.filter((row) => !reviewedIds.has(row.id));
  if (omitted.length) throw new Error(`care review basis omits existing evidence: ${omitted.map((row) => row.id).join(', ')}`);
  const latestReviewedAt = Math.max(...[...reviewedIds].map((id) => Date.parse(evidenceById.get(id).occurred_at)));
  if (Date.parse(event.care_review_basis.evidence_through) !== latestReviewedAt) {
    throw new Error('care_review_basis.evidence_through must equal the latest reviewed event time');
  }
}

function verifyLifestyleReviewEvidence({ db, event, candidateEvents = [] }) {
  if (event.event_type !== 'lifestyle_review') return;
  const review = event.lifestyle_review;
  const correctionsAtReview = buildFactCorrectionsAt({ db, candidateEvents, cutoff: review.reviewed_at });
  const existing = db.prepare(`
    SELECT id, event_type, occurred_at, recorded_at, payload_json
    FROM health_events
    WHERE event_type IN ('diet', 'sleep', 'exercise', 'measurement')
  `).all().map((row) => ({ ...row, facts: JSON.parse(row.payload_json).facts ?? [] }));
  const candidates = candidateEvents
    .filter((candidate) => candidate.id !== event.id && Object.values(LIFESTYLE_EVENT_BY_DOMAIN).includes(candidate.event_type))
    .map((candidate) => ({
      id: candidate.id,
      event_type: candidate.event_type,
      occurred_at: candidate.occurred_at,
      recorded_at: candidate.recorded_at,
      facts: candidate.facts,
    }));
  const evidenceById = new Map([...existing, ...candidates].map((row) => [row.id, row]));
  const reviewedIds = new Set(review.reviewed_event_ids);
  const selectedEventTypes = new Set(review.domains.map((domain) => LIFESTYLE_EVENT_BY_DOMAIN[domain]));
  const reviewedRows = [];
  for (const id of reviewedIds) {
    const row = evidenceById.get(id);
    if (!row) throw new Error(`lifestyle review references a missing daily event: ${id}`);
    if (!selectedEventTypes.has(row.event_type)) throw new Error(`lifestyle review evidence is outside the selected domains: ${id}`);
    if (!dailyEventHasMeaningfulFactsAt(row, correctionsAtReview)) throw new Error(`lifestyle review evidence contains no meaningful recorded facts at the review time: ${id}`);
    if (Date.parse(row.recorded_at) > Date.parse(review.reviewed_at)) throw new Error(`lifestyle review references evidence recorded after the review: ${id}`);
    if (Date.parse(row.occurred_at) < Date.parse(review.evidence_start) || Date.parse(row.occurred_at) > Date.parse(review.evidence_end)) {
      throw new Error(`lifestyle review evidence falls outside its declared window: ${id}`);
    }
    reviewedRows.push(row);
  }
  const requiredRows = [...evidenceById.values()].filter((row) => selectedEventTypes.has(row.event_type)
    && dailyEventHasMeaningfulFactsAt(row, correctionsAtReview)
    && Date.parse(row.recorded_at) <= Date.parse(review.reviewed_at)
    && Date.parse(row.occurred_at) >= Date.parse(review.evidence_start)
    && Date.parse(row.occurred_at) <= Date.parse(review.evidence_end));
  const omitted = requiredRows.filter((row) => !reviewedIds.has(row.id));
  if (omitted.length) throw new Error(`lifestyle review omits eligible evidence in its declared window: ${omitted.map((row) => row.id).join(', ')}`);
  const earliest = Math.min(...reviewedRows.map((row) => Date.parse(row.occurred_at)));
  const latest = Math.max(...reviewedRows.map((row) => Date.parse(row.occurred_at)));
  if (Date.parse(review.evidence_start) !== earliest || Date.parse(review.evidence_end) !== latest) {
    throw new Error('lifestyle review evidence bounds must equal the earliest and latest reviewed event times');
  }
  for (const domain of review.domains) {
    const eventType = LIFESTYLE_EVENT_BY_DOMAIN[domain];
    const eligibleDomainRows = reviewedRows.filter((row) => row.event_type === eventType
      && (domain !== 'measurement' || measurementEventHasMetricAt(row, correctionsAtReview, review.measurement_metric)));
    const distinctDays = new Set(eligibleDomainRows.map((row) => calendarDayKey(row.occurred_at))).size;
    if (distinctDays < LIFESTYLE_REVIEW_MINIMUM_DAYS) {
      if (domain === 'measurement') {
        throw new Error(`lifestyle review measurement metric ${review.measurement_metric.metric_id}/${review.measurement_metric.unit} has only ${distinctDays} distinct days; ${LIFESTYLE_REVIEW_MINIMUM_DAYS} required`);
      }
      throw new Error(`lifestyle review domain ${domain} has only ${distinctDays} distinct days; ${LIFESTYLE_REVIEW_MINIMUM_DAYS} required`);
    }
  }
}

function verifyActionFeedbackTarget({ db, event, candidateEvents = [] }) {
  if (event.event_type !== 'action_feedback') return;
  const feedback = event.action_feedback;
  const targetId = feedback.target_care_plan_event_id;
  const candidatePlan = candidateEvents.find((candidate) => candidate.id === targetId);
  const storedPlan = candidatePlan ? null : db.prepare('SELECT event_type, occurred_at, payload_json FROM health_events WHERE id = ?').get(targetId);
  const plan = candidatePlan ?? (storedPlan ? { ...JSON.parse(storedPlan.payload_json), event_type: storedPlan.event_type, occurred_at: storedPlan.occurred_at } : null);
  if (!plan) throw new Error(`action feedback target care plan is missing: ${targetId}`);
  if (plan.event_type !== 'care_plan' || !Array.isArray(plan.care_actions)) {
    throw new Error(`action feedback target is not a structured care plan: ${targetId}`);
  }
  if (Date.parse(plan.occurred_at) > Date.parse(event.occurred_at)) {
    throw new Error(`action feedback cannot occur before its target care plan: ${targetId}`);
  }
  if (!plan.care_actions.some((action) => action.action_id === feedback.action_id)) {
    throw new Error(`action feedback target action is missing: ${targetId}/${feedback.action_id}`);
  }
}

async function verifySourceArchiveAnnotationTarget({ db, event, candidateEvents = [], workspaceRoot, privateRoot }) {
  const annotation = event.source_archive_annotation;
  if (!annotation) return;
  const candidate = candidateEvents.find((item) => item.id === annotation.target_event_id);
  const stored = candidate ? null : db.prepare('SELECT event_type, occurred_at, recorded_at, visibility, payload_json FROM health_events WHERE id = ?').get(annotation.target_event_id);
  const target = candidate ?? (stored ? {
    ...JSON.parse(stored.payload_json),
    event_type: stored.event_type,
    occurred_at: stored.occurred_at,
    recorded_at: stored.recorded_at,
    visibility: stored.visibility,
  } : null);
  if (!target) throw new Error(`source archive annotation target is missing: ${annotation.target_event_id}`);
  if (!MEDICAL_REPORT_EVENT_TYPE_SET.has(target.event_type)) {
    throw new Error(`source archive annotation target is not a medical report event: ${annotation.target_event_id}`);
  }
  if (target.source?.kind !== 'medical_report' || typeof target.source.original_path !== 'string' || typeof target.source.sha256 !== 'string') {
    throw new Error(`source archive annotation target has no verified medical report source: ${annotation.target_event_id}`);
  }
  if (Date.parse(target.recorded_at) > Date.parse(event.recorded_at)) {
    throw new Error(`source archive annotation cannot precede its target report: ${annotation.target_event_id}`);
  }
  if (event.visibility === 'publishable' && target.visibility === 'private') {
    throw new Error(`publishable source archive annotation cannot target a private report: ${annotation.target_event_id}`);
  }
  if (privateRoot) await verifySourceEvidence(target, workspaceRoot, privateRoot);
  const sourceArchive = await readSourceArchiveMetadata(target.source.original_path, workspaceRoot);
  if (!sourceArchive || sourceArchive.original_file_count < 1) {
    throw new Error(`source archive annotation target evidence is unavailable: ${annotation.target_event_id}`);
  }
  if (sourceArchive.intake_status !== 'legacy_unrecorded') {
    throw new Error(`source archive annotation may only target a legacy report without an intake declaration: ${annotation.target_event_id}`);
  }
  if (sourceArchive.original_file_count === 1 && ['ordered_files', 'unordered_files'].includes(annotation.file_structure)) {
    throw new Error('single-file report cannot be annotated as a multi-file structure');
  }
  if (sourceArchive.original_file_count > 1 && annotation.file_structure === 'single_file') {
    throw new Error('multi-file report cannot be annotated as a single-file structure');
  }
  if (target.event_type === 'physical_exam') {
    if (annotation.conclusion_state === 'not_applicable') throw new Error('physical_exam source archive annotation requires a conclusion-page state');
  } else if (annotation.conclusion_state !== 'not_applicable') {
    throw new Error('source archive annotation conclusion_state must be not_applicable outside physical_exam');
  }
}

function insertEventRows(db, event, contentSha256, canonical, relativeArchive) {
  db.prepare(`
    INSERT INTO health_events (
      id, schema_version, event_type, occurred_at, recorded_at, source_kind,
      source_title, source_ref, source_sha256, content_sha256, visibility,
      public_title, public_summary, public_status, payload_json, archive_path
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `).run(
    event.id, event.schema_version, event.event_type, event.occurred_at, event.recorded_at,
    event.source.kind, event.source.title, event.source.source_ref ?? null,
    event.source.sha256 ?? null, contentSha256, event.visibility,
    event.public_summary.title, event.public_summary.summary,
    event.public_summary.status ?? 'recorded', canonical, relativeArchive,
  );

  const insertFact = db.prepare(`
    INSERT INTO health_facts (event_id, domain, name, metric_id, value_number, value_text, unit, reference_text, status, publish)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  `);
  for (const fact of event.facts) {
    const numeric = typeof fact.value === 'number' ? fact.value : null;
    const textual = fact.value === undefined || fact.value === null || typeof fact.value === 'number' ? null : String(fact.value);
    insertFact.run(event.id, fact.domain, fact.name, fact.metric_id ?? null, numeric, textual, fact.unit ?? null, fact.reference ?? null, fact.status ?? 'unknown', fact.publish ? 1 : 0);
  }

  if (event.fact_additions) {
    const targetEvent = db.prepare('SELECT event_type FROM health_events WHERE id = ?');
    const targetName = db.prepare(`
      SELECT 1 FROM health_facts WHERE event_id = ? AND domain = ? AND name = ?
      UNION ALL
      SELECT 1 FROM fact_additions WHERE target_event_id = ? AND domain = ? AND name = ?
      LIMIT 1
    `);
    const targetMetric = db.prepare(`
      SELECT 1 FROM health_facts WHERE event_id = ? AND metric_id = ? AND COALESCE(unit, '') = ?
      UNION ALL
      SELECT 1 FROM fact_additions WHERE target_event_id = ? AND metric_id = ? AND COALESCE(unit, '') = ?
      LIMIT 1
    `);
    const insertAddition = db.prepare(`
      INSERT INTO fact_additions (
        addition_event_id, target_event_id, domain, name, metric_id,
        value_number, value_text, unit, reference_text, status, publish
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `);
    for (const addition of event.fact_additions) {
      const target = targetEvent.get(addition.target_event_id);
      if (!target) throw new Error(`fact addition target event is missing: ${addition.target_event_id}`);
      if (!MEDICAL_REPORT_EVENT_TYPE_SET.has(target.event_type)) {
        throw new Error(`fact additions may only target medical report events: ${addition.target_event_id}`);
      }
      if (targetName.get(addition.target_event_id, addition.domain, addition.name, addition.target_event_id, addition.domain, addition.name)) {
        throw new Error(`fact addition conflicts with an existing fact: ${addition.target_event_id}/${addition.domain}/${addition.name}`);
      }
      if (addition.metric_id !== undefined && targetMetric.get(
        addition.target_event_id, addition.metric_id, addition.unit ?? '',
        addition.target_event_id, addition.metric_id, addition.unit ?? '',
      )) {
        throw new Error(`fact addition conflicts with an existing metric identity: ${addition.target_event_id}/${addition.metric_id}/${addition.unit ?? ''}`);
      }
      const numeric = typeof addition.value === 'number' ? addition.value : null;
      const textual = addition.value === undefined || addition.value === null || typeof addition.value === 'number' ? null : String(addition.value);
      insertAddition.run(
        event.id, addition.target_event_id, addition.domain, addition.name, addition.metric_id ?? null,
        numeric, textual, addition.unit ?? null, addition.reference ?? null, addition.status, addition.publish ? 1 : 0,
      );
    }
  }

  if (event.fact_annotations) {
    const targetFact = db.prepare(`
      SELECT 1 FROM health_facts WHERE event_id = ? AND domain = ? AND name = ?
      UNION ALL
      SELECT 1 FROM fact_additions WHERE target_event_id = ? AND domain = ? AND name = ?
      LIMIT 1
    `);
    const insertAnnotation = db.prepare(`
      INSERT INTO fact_annotations (annotation_event_id, target_event_id, domain, name, reference_text, metric_id, source_member)
      VALUES (?, ?, ?, ?, ?, ?, ?)
    `);
    for (const annotation of event.fact_annotations) {
      if (!targetFact.get(
        annotation.target_event_id, annotation.domain, annotation.name,
        annotation.target_event_id, annotation.domain, annotation.name,
      )) {
        throw new Error(`fact annotation target is missing: ${annotation.target_event_id}/${annotation.domain}/${annotation.name}`);
      }
      insertAnnotation.run(event.id, annotation.target_event_id, annotation.domain, annotation.name, annotation.reference ?? null, annotation.metric_id ?? null, annotation.source_member ?? null);
    }
  }

  if (event.fact_corrections) {
    const targetFact = db.prepare(`
      SELECT 1 FROM health_facts WHERE event_id = ? AND domain = ? AND name = ?
      UNION ALL
      SELECT 1 FROM fact_additions WHERE target_event_id = ? AND domain = ? AND name = ?
      LIMIT 1
    `);
    const insertCorrection = db.prepare(`
      INSERT INTO fact_corrections (correction_event_id, target_event_id, domain, name, operation, replacement_json)
      VALUES (?, ?, ?, ?, ?, ?)
    `);
    for (const correction of event.fact_corrections) {
      if (!targetFact.get(
        correction.target_event_id, correction.domain, correction.name,
        correction.target_event_id, correction.domain, correction.name,
      )) {
        throw new Error(`fact correction target is missing: ${correction.target_event_id}/${correction.domain}/${correction.name}`);
      }
      insertCorrection.run(
        event.id,
        correction.target_event_id,
        correction.domain,
        correction.name,
        correction.operation,
        correction.replacement ? stableStringify(correction.replacement) : null,
      );
    }
  }

  if (event.action_feedback) {
    const feedback = event.action_feedback;
    db.prepare(`
      INSERT INTO action_feedback (id, event_id, target_care_plan_event_id, action_id, result, energy, action_version, difficulty, autonomy, note, occurred_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    `).run(
      `feedback-${event.id}`, event.id, feedback.target_care_plan_event_id, feedback.action_id, feedback.result,
      feedback.energy ?? null, feedback.version ?? null, feedback.difficulty ?? null,
      feedback.autonomy ?? null, feedback.note ?? null, event.occurred_at,
    );
  }
}

export async function ingestEvent({ db, event, privateRoot, workspaceRoot = path.dirname(privateRoot), inputPath = null, allowLegacyCarePlan = false }) {
  validateEvent(event, { allowLegacyCarePlan, allowLegacyCareActionsWithoutEvaluation: allowLegacyCarePlan });
  verifyCareReviewEvidence({ db, event });
  verifyLifestyleReviewEvidence({ db, event });
  verifyActionFeedbackTarget({ db, event });
  await verifySourceArchiveAnnotationTarget({ db, event, workspaceRoot, privateRoot });
  await verifySourceEvidence(event, workspaceRoot, privateRoot);
  await verifyFactAnnotationSources({ db, event, workspaceRoot, privateRoot });
  const contentSha256 = logicalEventHash(event);
  const duplicate = db.prepare('SELECT id, archive_path FROM health_events WHERE content_sha256 = ?').get(contentSha256);
  if (duplicate) return { status: 'duplicate', id: duplicate.id, archive_path: duplicate.archive_path, content_sha256: contentSha256 };
  const conflictingId = db.prepare('SELECT content_sha256 FROM health_events WHERE id = ?').get(event.id);
  if (conflictingId) throw new Error(`event id already exists with different content: ${event.id}`);

  const relativeArchive = archiveRelativePath(event);
  const absoluteArchive = path.join(privateRoot, relativeArchive);
  await mkdir(path.dirname(absoluteArchive), { recursive: true });
  const archiveExisted = existsSync(absoluteArchive);
  if (archiveExisted) {
    const existing = JSON.parse(await readFile(absoluteArchive, 'utf8'));
    if (logicalEventHash(existing) !== contentSha256) throw new Error(`archive path already contains different content: ${relativeArchive}`);
  }

  const canonical = `${JSON.stringify(event, null, 2)}\n`;
  const tempArchive = `${absoluteArchive}.tmp-${process.pid}`;
  if (!archiveExisted) await writeFile(tempArchive, canonical, { encoding: 'utf8', mode: 0o600 });
  let archiveCreated = false;

  try {
    db.exec('BEGIN IMMEDIATE');
    insertEventRows(db, event, contentSha256, canonical, relativeArchive);
    if (!archiveExisted) {
      await rename(tempArchive, absoluteArchive);
      archiveCreated = true;
    }
    db.exec('COMMIT');
    return { status: 'inserted', id: event.id, archive_path: relativeArchive, content_sha256: contentSha256, input_path: inputPath };
  } catch (error) {
    try { db.exec('ROLLBACK'); } catch {}
    await rm(tempArchive, { force: true });
    if (archiveCreated) await rm(absoluteArchive, { force: true });
    throw error;
  }
}

function receiptRelativePath(bundle) {
  const date = calendarDayKey(bundle.received_at);
  if (!date) throw new Error('bundle received_at cannot be converted to the archive timezone');
  const [year, month, day] = date.split('-');
  return path.join('receipts', year, month, day, `${bundle.batch_id}.json`);
}

async function findBatchReceipt({ privateRoot, batchId }) {
  const receiptsRoot = path.join(privateRoot, 'receipts');
  if (!existsSync(receiptsRoot)) return null;
  const entries = await readdir(receiptsRoot, { recursive: true });
  const matches = entries.filter((entry) => typeof entry === 'string' && path.basename(entry) === `${batchId}.json`);
  if (matches.length > 1) throw new Error(`batch id has multiple receipts: ${batchId}`);
  if (!matches.length) return null;
  const relativePath = path.join('receipts', matches[0]);
  const receipt = JSON.parse(await readFile(path.join(receiptsRoot, matches[0]), 'utf8'));
  const { receipt_sha256: storedReceiptHash, ...receiptCore } = receipt;
  const actualReceiptHash = createHash('sha256').update(stableStringify(receiptCore)).digest('hex');
  if (storedReceiptHash !== actualReceiptHash) throw new Error(`existing batch receipt failed integrity check: ${batchId}`);
  if (receipt.batch_id !== batchId || receipt.receipt_path !== relativePath) throw new Error(`existing batch receipt identity mismatch: ${batchId}`);
  return receipt;
}

export async function ingestBatch({ db, bundle, privateRoot, evidencePrivateRoot = privateRoot, receiptLookupRoot = privateRoot, workspaceRoot = path.dirname(privateRoot), inputPath = null }) {
  validateIntakeBundle(bundle);
  for (const event of bundle.events) verifyCareReviewEvidence({ db, event, candidateEvents: bundle.events });
  for (const event of bundle.events) verifyLifestyleReviewEvidence({ db, event, candidateEvents: bundle.events });
  for (const event of bundle.events) verifyActionFeedbackTarget({ db, event, candidateEvents: bundle.events });
  for (const event of bundle.events) await verifySourceArchiveAnnotationTarget({ db, event, candidateEvents: bundle.events, workspaceRoot, privateRoot: evidencePrivateRoot });
  for (const event of bundle.events) await verifyFactAnnotationSources({ db, event, candidateEvents: bundle.events, workspaceRoot, privateRoot: evidencePrivateRoot });
  const bundleSha256 = createHash('sha256').update(stableStringify(bundle)).digest('hex');
  const globallyExisting = await findBatchReceipt({ privateRoot: receiptLookupRoot, batchId: bundle.batch_id });
  if (globallyExisting) {
    if (globallyExisting.bundle_sha256 !== bundleSha256) throw new Error(`batch id already exists with different content: ${bundle.batch_id}`);
    return { ...globallyExisting, status: 'duplicate_batch' };
  }
  const relativeReceipt = receiptRelativePath(bundle);
  const absoluteReceipt = path.join(privateRoot, relativeReceipt);
  if (existsSync(absoluteReceipt)) {
    const existing = JSON.parse(await readFile(absoluteReceipt, 'utf8'));
    if (existing.bundle_sha256 !== bundleSha256) throw new Error(`batch id already exists with different content: ${bundle.batch_id}`);
    return { ...existing, status: 'duplicate_batch' };
  }

  const prepared = [];
  const outcomes = [];
  for (const [index, event] of bundle.events.entries()) {
    await verifySourceEvidence(event, workspaceRoot, evidencePrivateRoot);
    const contentSha256 = logicalEventHash(event);
    const duplicate = db.prepare('SELECT id, archive_path FROM health_events WHERE content_sha256 = ?').get(contentSha256);
    if (duplicate) {
      outcomes.push({
        input_event_id: event.id,
        event_type: event.event_type,
        occurred_at: event.occurred_at,
        recorded_at: event.recorded_at,
        status: 'duplicate',
        stored_event_id: duplicate.id,
        content_sha256: contentSha256,
        archive_path: duplicate.archive_path,
      });
      continue;
    }
    const conflictingId = db.prepare('SELECT content_sha256 FROM health_events WHERE id = ?').get(event.id);
    if (conflictingId) throw new Error(`event id already exists with different content: ${event.id}`);

    const relativeArchive = archiveRelativePath(event);
    const absoluteArchive = path.join(privateRoot, relativeArchive);
    const archiveExisted = existsSync(absoluteArchive);
    if (archiveExisted) {
      const existing = JSON.parse(await readFile(absoluteArchive, 'utf8'));
      if (logicalEventHash(existing) !== contentSha256) throw new Error(`archive path already contains different content: ${relativeArchive}`);
    }
    const canonical = `${JSON.stringify(event, null, 2)}\n`;
    prepared.push({
      event,
      contentSha256,
      relativeArchive,
      absoluteArchive,
      archiveExisted,
      canonical,
      tempArchive: `${absoluteArchive}.tmp-${process.pid}-${index}`,
    });
    outcomes.push({
      input_event_id: event.id,
      event_type: event.event_type,
      occurred_at: event.occurred_at,
      recorded_at: event.recorded_at,
      status: 'inserted',
      stored_event_id: event.id,
      content_sha256: contentSha256,
      archive_path: relativeArchive,
    });
  }

  const receiptCore = {
    schema_version: 1,
    batch_id: bundle.batch_id,
    received_at: bundle.received_at,
    source_title: bundle.source_title,
    bundle_sha256: bundleSha256,
    status: 'ingested',
    event_count: bundle.events.length,
    inserted_count: outcomes.filter((outcome) => outcome.status === 'inserted').length,
    duplicate_count: outcomes.filter((outcome) => outcome.status === 'duplicate').length,
    outcomes,
    receipt_path: relativeReceipt,
    input_file: inputPath ? path.basename(inputPath) : null,
  };
  const receipt = {
    ...receiptCore,
    receipt_sha256: createHash('sha256').update(stableStringify(receiptCore)).digest('hex'),
  };
  const receiptCanonical = `${JSON.stringify(receipt, null, 2)}\n`;
  const tempReceipt = `${absoluteReceipt}.tmp-${process.pid}`;
  const createdArchives = [];
  let receiptCreated = false;

  try {
    for (const item of prepared) {
      await mkdir(path.dirname(item.absoluteArchive), { recursive: true });
      if (!item.archiveExisted) await writeFile(item.tempArchive, item.canonical, { encoding: 'utf8', mode: 0o600 });
    }
    await mkdir(path.dirname(absoluteReceipt), { recursive: true });
    await writeFile(tempReceipt, receiptCanonical, { encoding: 'utf8', mode: 0o600 });

    db.exec('BEGIN IMMEDIATE');
    for (const item of prepared.filter((candidate) => !['record_annotation', 'user_correction', 'action_feedback', 'lifestyle_review'].includes(candidate.event.event_type))) {
      insertEventRows(db, item.event, item.contentSha256, item.canonical, item.relativeArchive);
    }
    for (const item of prepared.filter((candidate) => candidate.event.event_type === 'lifestyle_review')) {
      insertEventRows(db, item.event, item.contentSha256, item.canonical, item.relativeArchive);
    }
    for (const item of prepared.filter((candidate) => candidate.event.event_type === 'action_feedback')) {
      insertEventRows(db, item.event, item.contentSha256, item.canonical, item.relativeArchive);
    }
    for (const item of prepared.filter((candidate) => candidate.event.event_type === 'record_annotation' && candidate.event.fact_additions)) {
      insertEventRows(db, item.event, item.contentSha256, item.canonical, item.relativeArchive);
    }
    for (const item of prepared.filter((candidate) => candidate.event.event_type === 'record_annotation' && !candidate.event.fact_additions)) {
      insertEventRows(db, item.event, item.contentSha256, item.canonical, item.relativeArchive);
    }
    for (const item of prepared.filter((candidate) => candidate.event.event_type === 'user_correction')) {
      insertEventRows(db, item.event, item.contentSha256, item.canonical, item.relativeArchive);
    }
    for (const item of prepared) {
      if (!item.archiveExisted) {
        await rename(item.tempArchive, item.absoluteArchive);
        createdArchives.push(item.absoluteArchive);
      }
    }
    await rename(tempReceipt, absoluteReceipt);
    receiptCreated = true;
    db.exec('COMMIT');
    return receipt;
  } catch (error) {
    try { db.exec('ROLLBACK'); } catch {}
    for (const item of prepared) await rm(item.tempArchive, { force: true });
    for (const archive of createdArchives) await rm(archive, { force: true });
    await rm(tempReceipt, { force: true });
    if (receiptCreated) await rm(absoluteReceipt, { force: true });
    throw error;
  }
}

async function verifyBatchReceipts({ db, privateRoot }) {
  const receiptsRoot = path.join(privateRoot, 'receipts');
  if (!existsSync(receiptsRoot)) return { count: 0, issues: [], summaries: [], covered_event_count: 0 };
  const entries = await readdir(receiptsRoot, { recursive: true });
  const files = entries.filter((entry) => typeof entry === 'string' && entry.endsWith('.json'));
  const issues = [];
  const receiptPathByBatchId = new Map();
  const summaries = [];
  const coveredEventIds = new Set();
  for (const entry of files) {
    const absolutePath = path.join(receiptsRoot, entry);
    const relativePath = path.join('receipts', entry);
    try {
      const receipt = JSON.parse(await readFile(absolutePath, 'utf8'));
      const { receipt_sha256: storedReceiptHash, ...receiptCore } = receipt;
      const actualReceiptHash = createHash('sha256').update(stableStringify(receiptCore)).digest('hex');
      if (storedReceiptHash !== actualReceiptHash) issues.push({ issue: 'receipt_hash_mismatch', path: relativePath });
      if (receipt.receipt_path !== relativePath) issues.push({ issue: 'receipt_path_mismatch', path: relativePath });
      if (!BATCH_ID_PATTERN.test(receipt.batch_id ?? '')) issues.push({ issue: 'invalid_batch_id', path: relativePath });
      else if (receiptPathByBatchId.has(receipt.batch_id)) issues.push({ issue: 'duplicate_batch_id', path: relativePath, first_path: receiptPathByBatchId.get(receipt.batch_id) });
      else receiptPathByBatchId.set(receipt.batch_id, relativePath);
      assertDateTime(receipt.received_at, 'receipt.received_at');
      if (receiptRelativePath(receipt) !== relativePath) issues.push({ issue: 'receipt_date_path_mismatch', path: relativePath });
      if (!Array.isArray(receipt.outcomes) || receipt.event_count !== receipt.outcomes?.length) {
        issues.push({ issue: 'receipt_count_mismatch', path: relativePath });
        continue;
      }
      const insertedCount = receipt.outcomes.filter((outcome) => outcome.status === 'inserted').length;
      const duplicateCount = receipt.outcomes.filter((outcome) => outcome.status === 'duplicate').length;
      if (insertedCount !== receipt.inserted_count || duplicateCount !== receipt.duplicate_count) issues.push({ issue: 'receipt_outcome_count_mismatch', path: relativePath });
      for (const outcome of receipt.outcomes) {
        if (outcome.recorded_at !== undefined) {
          try {
            assertDateTime(outcome.occurred_at, 'receipt outcome occurred_at');
            assertDateTime(outcome.recorded_at, 'receipt outcome recorded_at');
            if (Date.parse(outcome.occurred_at) > Date.parse(outcome.recorded_at)) issues.push({ issue: 'receipt_outcome_time_mismatch', path: relativePath, id: outcome.input_event_id });
            if (Date.parse(outcome.recorded_at) > Date.parse(receipt.received_at)) issues.push({ issue: 'receipt_precedes_event_recording', path: relativePath, id: outcome.input_event_id });
          } catch (error) {
            issues.push({ issue: 'invalid_receipt_outcome_time', path: relativePath, id: outcome.input_event_id, detail: error.message });
          }
        }
        const stored = db.prepare('SELECT event_type, content_sha256, archive_path FROM health_events WHERE id = ?').get(outcome.stored_event_id);
        if (!stored) issues.push({ issue: 'receipt_event_missing', path: relativePath, id: outcome.stored_event_id });
        else if (stored.event_type !== outcome.event_type || stored.content_sha256 !== outcome.content_sha256 || stored.archive_path !== outcome.archive_path) {
          issues.push({ issue: 'receipt_event_mismatch', path: relativePath, id: outcome.stored_event_id });
        } else coveredEventIds.add(outcome.stored_event_id);
      }
      const eventTypeCounts = Object.fromEntries([...new Set(receipt.outcomes.map((outcome) => outcome.event_type))]
        .sort()
        .map((eventType) => [eventType, receipt.outcomes.filter((outcome) => outcome.event_type === eventType).length]));
      summaries.push({
        received_at: receipt.received_at,
        event_count: receipt.event_count,
        inserted_count: receipt.inserted_count,
        duplicate_count: receipt.duplicate_count,
        event_type_counts: eventTypeCounts,
        disposition: receipt.inserted_count === 0 ? 'all_duplicate' : receipt.duplicate_count === 0 ? 'new' : 'mixed',
      });
    } catch (error) {
      issues.push({ issue: 'invalid_receipt', path: relativePath, detail: error.message });
    }
  }
  return { count: files.length, issues, summaries, covered_event_count: coveredEventIds.size };
}

export async function readSafeReceiptSummary({ db, privateRoot }) {
  const result = await verifyBatchReceipts({ db, privateRoot });
  if (result.issues.length) throw new Error(`cannot project invalid batch receipts: ${JSON.stringify(result.issues)}`);
  const ordered = result.summaries
    .sort((a, b) => validTimestamp(a.received_at) - validTimestamp(b.received_at))
    .map((receipt, index) => ({ ...receipt, sequence: index + 1 }));
  return {
    total_batches: result.count,
    covered_event_count: result.covered_event_count,
    total_outcomes: ordered.reduce((sum, receipt) => sum + receipt.event_count, 0),
    inserted_outcomes: ordered.reduce((sum, receipt) => sum + receipt.inserted_count, 0),
    duplicate_outcomes: ordered.reduce((sum, receipt) => sum + receipt.duplicate_count, 0),
    latest_received_at: ordered.at(-1)?.received_at ?? null,
    receipts: ordered,
  };
}

async function verifyArchiveCoverage({ db, privateRoot }) {
  const eventsRoot = path.join(privateRoot, 'events');
  if (!existsSync(eventsRoot)) return [];
  const entries = await readdir(eventsRoot, { recursive: true });
  const archivedPaths = entries
    .filter((entry) => typeof entry === 'string' && entry.endsWith('.json'))
    .map((entry) => path.join('events', entry));
  const indexedPaths = new Set(db.prepare('SELECT archive_path FROM health_events').all().map((row) => row.archive_path));
  return archivedPaths
    .filter((archivePath) => !indexedPaths.has(archivePath))
    .map((archivePath) => ({ issue: 'orphan_archive', path: archivePath }));
}

async function verifyCapturedSources({ db, privateRoot }) {
  const sourcesRoot = path.join(privateRoot, 'sources', 'sha256');
  const sourceBundlesRoot = path.join(privateRoot, 'source-bundles', 'sha256');
  const issues = [];
  const sourceEvidenceTable = db.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'source_evidence'").get();
  const registeredRows = sourceEvidenceTable
    ? db.prepare('SELECT sha256, archive_path, size_bytes, extension, captured_at FROM source_evidence ORDER BY sha256').all()
    : [];
  const registeredPaths = new Set(registeredRows.map((row) => row.archive_path));
  for (const row of registeredRows) {
    const expectedPath = `sources/sha256/${row.sha256.slice(0, 2)}/${row.sha256}${row.extension}`;
    const bundleMatch = row.archive_path.match(/^source-bundles\/sha256\/([a-f0-9]{2})\/([a-f0-9]{64})\/manifest\.json$/);
    const isBundle = Boolean(bundleMatch);
    const validBundlePath = isBundle && bundleMatch[1] === row.sha256.slice(0, 2) && bundleMatch[2] === row.sha256 && row.extension === '.json';
    if ((!isBundle && row.archive_path !== expectedPath) || (isBundle && !validBundlePath) || !/^\.[a-z0-9]{1,10}$/.test(row.extension)) {
      issues.push({ issue: 'invalid_captured_source_registry', path: row.archive_path });
      continue;
    }
    try {
      assertDateTime(row.captured_at, 'source_evidence.captured_at');
      const absolutePath = path.resolve(privateRoot, row.archive_path);
      if (!isPathInside(absolutePath, privateRoot)) throw new Error('source evidence path escapes private-data');
      const sourceStat = await lstat(absolutePath);
      if (!sourceStat.isFile()) throw new Error('source evidence is not a regular file');
      if (sourceStat.size !== row.size_bytes) issues.push({ issue: 'captured_source_size_mismatch', path: row.archive_path });
      const bytes = await readFile(absolutePath);
      if (fileSha256(bytes) !== row.sha256) issues.push({ issue: 'captured_source_hash_mismatch', path: row.archive_path });
      else if (isBundle) {
        try {
          await verifySourceBundleManifest({
            event: { source: { kind: 'medical_report', original_path: row.archive_path } },
            sourcePath: absolutePath,
            bytes,
          });
        } catch (error) {
          issues.push({ issue: 'captured_source_bundle_mismatch', path: row.archive_path, detail: error.message });
        }
      }
    } catch (error) {
      issues.push({ issue: error?.code === 'ENOENT' ? 'missing_captured_source' : 'invalid_captured_source', path: row.archive_path, detail: error.message });
    }
  }
  if (existsSync(sourcesRoot)) {
    const entries = await readdir(sourcesRoot, { recursive: true });
    for (const entry of entries) {
      if (typeof entry !== 'string') continue;
      const absolutePath = path.join(sourcesRoot, entry);
      const sourceStat = await lstat(absolutePath);
      if (sourceStat.isDirectory()) continue;
      const relativePath = path.relative(privateRoot, absolutePath).split(path.sep).join('/');
      if (!sourceStat.isFile()) {
        issues.push({ issue: 'invalid_captured_source_type', path: relativePath });
        continue;
      }
      const parts = entry.split(path.sep);
      const match = parts.at(-1)?.match(/^([a-f0-9]{64})\.[a-z0-9]{1,10}$/);
      if (!match || parts.length !== 2 || parts[0] !== match[1].slice(0, 2)) {
        issues.push({ issue: 'invalid_captured_source_path', path: relativePath });
        continue;
      }
      if (!registeredPaths.has(relativePath)) issues.push({ issue: 'orphan_captured_source', path: relativePath });
    }
  }
  if (existsSync(sourceBundlesRoot)) {
    const entries = await readdir(sourceBundlesRoot, { recursive: true });
    for (const entry of entries) {
      if (typeof entry !== 'string') continue;
      const absolutePath = path.join(sourceBundlesRoot, entry);
      const sourceStat = await lstat(absolutePath);
      if (sourceStat.isDirectory()) continue;
      const parts = entry.split(path.sep);
      const prefix = parts[0];
      const sha256 = parts[1];
      const validRoot = /^[a-f0-9]{2}$/.test(prefix ?? '') && /^[a-f0-9]{64}$/.test(sha256 ?? '') && prefix === sha256?.slice(0, 2);
      const isManifest = parts.length === 3 && parts[2] === 'manifest.json';
      const isMember = parts.length === 4 && parts[2] === 'originals' && typeof parts[3] === 'string';
      const relativePath = path.relative(privateRoot, absolutePath).split(path.sep).join('/');
      if (!sourceStat.isFile()) {
        issues.push({ issue: 'invalid_captured_source_bundle_type', path: relativePath });
        continue;
      }
      if (!validRoot || (!isManifest && !isMember)) {
        issues.push({ issue: 'invalid_captured_source_bundle_path', path: relativePath });
        continue;
      }
      const manifestPath = `source-bundles/sha256/${prefix}/${sha256}/manifest.json`;
      if (!registeredPaths.has(manifestPath)) issues.push({ issue: 'orphan_captured_source_bundle', path: relativePath });
    }
  }
  return { count: registeredRows.length, issues };
}

export async function verifyStore({ db, privateRoot, workspaceRoot }) {
  const issues = [];
  const rows = db.prepare('SELECT id, content_sha256, archive_path, source_sha256, payload_json FROM health_events ORDER BY julianday(occurred_at), id').all();
  const factColumnNames = new Set(db.prepare('PRAGMA table_info(health_facts)').all().map((column) => column.name));
  const annotationColumnNames = new Set(db.prepare('PRAGMA table_info(fact_annotations)').all().map((column) => column.name));
  const feedbackColumnNames = new Set(db.prepare('PRAGMA table_info(action_feedback)').all().map((column) => column.name));
  const additionTableExists = Boolean(db.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'fact_additions'").get());
  const correctionTableExists = Boolean(db.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'fact_corrections'").get());
  const factMetricProjection = factColumnNames.has('metric_id') ? 'metric_id' : 'NULL AS metric_id';
  const annotationMetricProjection = annotationColumnNames.has('metric_id') ? 'metric_id' : 'NULL AS metric_id';
  const annotationSourceProjection = annotationColumnNames.has('source_member') ? 'source_member' : 'NULL AS source_member';
  const feedbackTargetProjection = feedbackColumnNames.has('target_care_plan_event_id') ? 'target_care_plan_event_id' : 'NULL AS target_care_plan_event_id';
  const factsForVerification = db.prepare(`SELECT domain, name, ${factMetricProjection}, value_number, value_text, unit, reference_text, status, publish FROM health_facts WHERE event_id = ? ORDER BY id`);
  const feedbackForVerification = db.prepare(`SELECT ${feedbackTargetProjection}, action_id, result, energy, action_version, difficulty, autonomy, note FROM action_feedback WHERE event_id = ?`);
  const annotationsForVerification = db.prepare(`SELECT target_event_id, domain, name, reference_text, ${annotationMetricProjection}, ${annotationSourceProjection} FROM fact_annotations WHERE annotation_event_id = ? ORDER BY id`);
  const additionsForVerification = additionTableExists
    ? db.prepare('SELECT target_event_id, domain, name, metric_id, value_number, value_text, unit, reference_text, status, publish FROM fact_additions WHERE addition_event_id = ? ORDER BY id')
    : { all: () => [] };
  const correctionsForVerification = correctionTableExists
    ? db.prepare('SELECT target_event_id, domain, name, operation, replacement_json FROM fact_corrections WHERE correction_event_id = ? ORDER BY id')
    : { all: () => [] };
  for (const row of rows) {
    const archivePath = path.join(privateRoot, row.archive_path);
    if (!existsSync(archivePath)) {
      issues.push({ id: row.id, issue: 'missing_archive', path: row.archive_path });
      continue;
    }
    try {
      const archived = JSON.parse(await readFile(archivePath, 'utf8'));
      validateEvent(archived, { allowLegacyUnscopedFeedback: true, allowLegacyCareActionsWithoutEvaluation: true, allowLegacyCarePlan: true, allowLegacyOccurredAtPrecision: true, allowLegacySleepDateBasis: true, allowLegacyDailyEventGrain: true, allowLegacyFactValueQuality: true, allowLegacySourceWithoutEvidence: true, allowLegacyNonPortableSourcePath: true });
      verifyLifestyleReviewEvidence({ db, event: archived });
      await verifySourceArchiveAnnotationTarget({ db, event: archived, workspaceRoot, privateRoot });
      await verifyFactAnnotationSources({ db, event: archived, workspaceRoot, privateRoot });
      if (logicalEventHash(archived) !== row.content_sha256) issues.push({ id: row.id, issue: 'logical_hash_mismatch' });
      if (stableStringify(archived) !== stableStringify(JSON.parse(row.payload_json))) issues.push({ id: row.id, issue: 'db_payload_mismatch' });
      const expectedFacts = archived.facts.map((fact) => ({
        domain: fact.domain,
        name: fact.name,
        metric_id: fact.metric_id ?? null,
        value_number: typeof fact.value === 'number' ? fact.value : null,
        value_text: fact.value === undefined || fact.value === null || typeof fact.value === 'number' ? null : String(fact.value),
        unit: fact.unit ?? null,
        reference_text: fact.reference ?? null,
        status: fact.status ?? 'unknown',
        publish: fact.publish ? 1 : 0,
      }));
      if (stableStringify(factsForVerification.all(row.id)) !== stableStringify(expectedFacts)) issues.push({ id: row.id, issue: 'facts_projection_mismatch' });
      const expectedFeedback = archived.action_feedback ? {
        target_care_plan_event_id: archived.action_feedback.target_care_plan_event_id ?? null,
        action_id: archived.action_feedback.action_id,
        result: archived.action_feedback.result,
        energy: archived.action_feedback.energy ?? null,
        action_version: archived.action_feedback.version ?? null,
        difficulty: archived.action_feedback.difficulty ?? null,
        autonomy: archived.action_feedback.autonomy ?? null,
        note: archived.action_feedback.note ?? null,
      } : null;
      if (stableStringify(feedbackForVerification.get(row.id) ?? null) !== stableStringify(expectedFeedback)) issues.push({ id: row.id, issue: 'feedback_projection_mismatch' });
      const expectedAnnotations = (archived.fact_annotations ?? []).map((annotation) => ({
        target_event_id: annotation.target_event_id,
        domain: annotation.domain,
        name: annotation.name,
        reference_text: annotation.reference ?? null,
        metric_id: annotation.metric_id ?? null,
        source_member: annotation.source_member ?? null,
      }));
      if (stableStringify(annotationsForVerification.all(row.id)) !== stableStringify(expectedAnnotations)) issues.push({ id: row.id, issue: 'annotation_projection_mismatch' });
      const expectedAdditions = (archived.fact_additions ?? []).map((addition) => ({
        target_event_id: addition.target_event_id,
        domain: addition.domain,
        name: addition.name,
        metric_id: addition.metric_id ?? null,
        value_number: typeof addition.value === 'number' ? addition.value : null,
        value_text: addition.value === undefined || addition.value === null || typeof addition.value === 'number' ? null : String(addition.value),
        unit: addition.unit ?? null,
        reference_text: addition.reference ?? null,
        status: addition.status,
        publish: addition.publish ? 1 : 0,
      }));
      if (stableStringify(additionsForVerification.all(row.id)) !== stableStringify(expectedAdditions)) issues.push({ id: row.id, issue: 'addition_projection_mismatch' });
      const expectedCorrections = (archived.fact_corrections ?? []).map((correction) => ({
        target_event_id: correction.target_event_id,
        domain: correction.domain,
        name: correction.name,
        operation: correction.operation,
        replacement_json: correction.replacement ? stableStringify(correction.replacement) : null,
      }));
      if (stableStringify(correctionsForVerification.all(row.id)) !== stableStringify(expectedCorrections)) issues.push({ id: row.id, issue: 'correction_projection_mismatch' });
      if (archived.source.original_path && archived.source.sha256) {
        const sourcePath = path.isAbsolute(archived.source.original_path)
          ? archived.source.original_path
          : path.join(workspaceRoot, archived.source.original_path);
        if (!isPathInside(path.resolve(sourcePath), path.resolve(privateRoot))) issues.push({ id: row.id, issue: 'source_outside_private_root', path: archived.source.original_path });
        else if (!existsSync(sourcePath)) issues.push({ id: row.id, issue: 'missing_source', path: archived.source.original_path });
        else {
          const sourceStat = await lstat(sourcePath);
          if (!sourceStat.isFile()) issues.push({ id: row.id, issue: 'invalid_source_type', path: archived.source.original_path });
          else {
            try {
              assertPortableSourcePath({ sourcePath, sourcePathLabel: archived.source.original_path, workspaceRoot });
              await assertSourceInsidePrivateRoot({ sourcePath, privateRoot, sourcePathLabel: archived.source.original_path });
              const bytes = await readFile(sourcePath);
              if (fileSha256(bytes) !== archived.source.sha256) issues.push({ id: row.id, issue: 'source_hash_mismatch', path: archived.source.original_path });
              else {
                await verifySourceBundleForEvent({ event: archived, sourcePath, bytes });
              }
            } catch (error) {
              const issue = error.message.includes('portable') || error.message.includes('canonical workspace-relative')
                ? 'nonportable_source_path'
                : error.message.includes('private-data')
                  ? 'source_outside_private_root'
                  : 'source_bundle_mismatch';
              issues.push({ id: row.id, issue, path: archived.source.original_path, detail: error.message });
            }
          }
        }
      }
    } catch (error) {
      issues.push({ id: row.id, issue: 'invalid_archive', detail: error.message });
    }
  }
  if (feedbackColumnNames.has('target_care_plan_event_id')) {
    const scopedFeedback = db.prepare(`
      SELECT af.event_id, af.target_care_plan_event_id, af.action_id, af.occurred_at, he.event_type, he.occurred_at AS plan_occurred_at, he.payload_json
      FROM action_feedback af
      LEFT JOIN health_events he ON he.id = af.target_care_plan_event_id
      WHERE af.target_care_plan_event_id IS NOT NULL
    `).all();
    for (const feedback of scopedFeedback) {
      const plan = feedback.payload_json ? JSON.parse(feedback.payload_json) : null;
      if (feedback.event_type !== 'care_plan' || !Array.isArray(plan?.care_actions)) {
        issues.push({ id: feedback.event_id, issue: 'feedback_target_plan_mismatch' });
      } else if (!plan.care_actions.some((action) => action.action_id === feedback.action_id)) {
        issues.push({ id: feedback.event_id, issue: 'feedback_target_action_mismatch' });
      } else if (Date.parse(feedback.occurred_at) < Date.parse(feedback.plan_occurred_at)) {
        issues.push({ id: feedback.event_id, issue: 'feedback_precedes_target_plan' });
      }
    }
  }
  const integrity = db.prepare('PRAGMA integrity_check').get();
  if (integrity.integrity_check !== 'ok') issues.push({ issue: 'sqlite_integrity', detail: integrity.integrity_check });
  const foreignKeys = db.prepare('PRAGMA foreign_key_check').all();
  if (foreignKeys.length) issues.push({ issue: 'foreign_key_check', detail: foreignKeys });
  issues.push(...await verifyArchiveCoverage({ db, privateRoot }));
  const receipts = await verifyBatchReceipts({ db, privateRoot });
  issues.push(...receipts.issues);
  const capturedSources = await verifyCapturedSources({ db, privateRoot });
  issues.push(...capturedSources.issues);
  const logicalHashVersion = db.prepare("SELECT value FROM store_meta WHERE key = 'logical_hash_version'").get()?.value ?? null;
  return { ok: issues.length === 0, event_count: rows.length, receipt_count: receipts.count, captured_source_count: capturedSources.count, logical_hash_version: logicalHashVersion, issues };
}

async function readSourceArchiveMetadata(sourcePath, workspaceRoot) {
  if (typeof sourcePath !== 'string' || !sourcePath.trim()) return null;
  const absolutePath = path.isAbsolute(sourcePath) ? sourcePath : path.resolve(workspaceRoot, sourcePath);
  try {
    const sourceStat = await stat(absolutePath);
    if (!sourceStat.isFile()) return null;
    if (path.basename(absolutePath) !== 'manifest.json') {
      return {
        intake_status: 'legacy_unrecorded',
        original_file_count: 1,
        file_structure: 'unknown',
        completeness: 'unknown',
        conclusion_state: 'unknown',
      };
    }
    const manifest = JSON.parse(await readFile(absolutePath, 'utf8'));
    if (!Array.isArray(manifest.files) || manifest.files.length < 1) return null;
    if (manifest.schema_version === 2 && isPlainObject(manifest.intake_context)) {
      return {
        intake_status: 'declared',
        original_file_count: manifest.files.length,
        file_structure: manifest.intake_context.file_structure,
        completeness: manifest.intake_context.completeness,
        conclusion_state: manifest.intake_context.conclusion_state,
      };
    }
    return {
      intake_status: 'legacy_unrecorded',
      original_file_count: manifest.files.length,
      file_structure: 'unknown',
      completeness: 'unknown',
      conclusion_state: 'unknown',
    };
  } catch {
    return null;
  }
}

export function buildBackupProjection(backupStatus, totalEvents, currentReceiptCount, currentCapturedSourceCount) {
  const status = ['verified', 'missing', 'invalid'].includes(backupStatus?.status) ? backupStatus.status : 'missing';
  const eventCount = Number.isInteger(backupStatus?.event_count) ? backupStatus.event_count : null;
  const receiptCount = Number.isInteger(backupStatus?.receipt_count) ? backupStatus.receipt_count : null;
  const capturedSourceCount = Number.isInteger(backupStatus?.captured_source_count) ? backupStatus.captured_source_count : null;
  const effectiveCapturedSourceCount = capturedSourceCount ?? (currentCapturedSourceCount === 0 ? 0 : null);
  const receiptCoverageKnown = Number.isInteger(currentReceiptCount) && receiptCount !== null;
  const sourceCoverageKnown = Number.isInteger(currentCapturedSourceCount) && effectiveCapturedSourceCount !== null;
  let coverage = status;
  if (status === 'verified') {
    if (eventCount === null || (Number.isInteger(currentReceiptCount) && receiptCount === null) || (Number.isInteger(currentCapturedSourceCount) && effectiveCapturedSourceCount === null)) coverage = 'unknown';
    else if (eventCount === totalEvents && (!receiptCoverageKnown || receiptCount === currentReceiptCount) && (!sourceCoverageKnown || effectiveCapturedSourceCount === currentCapturedSourceCount)) coverage = 'current';
    else if (eventCount <= totalEvents && (!receiptCoverageKnown || receiptCount <= currentReceiptCount) && (!sourceCoverageKnown || effectiveCapturedSourceCount <= currentCapturedSourceCount)) coverage = 'stale';
    else coverage = 'mismatch';
  }
  return {
    status,
    created_at: backupStatus?.created_at ?? null,
    file_count: Number.isInteger(backupStatus?.file_count) ? backupStatus.file_count : null,
    total_bytes: Number.isInteger(backupStatus?.total_bytes) ? backupStatus.total_bytes : null,
    event_count: eventCount,
    receipt_count: receiptCount,
    captured_source_count: effectiveCapturedSourceCount,
    coverage,
    unbacked_events: eventCount === null ? null : Math.max(0, totalEvents - eventCount),
    unbacked_receipts: !receiptCoverageKnown ? null : Math.max(0, currentReceiptCount - receiptCount),
    unbacked_sources: !sourceCoverageKnown ? null : Math.max(0, currentCapturedSourceCount - effectiveCapturedSourceCount),
  };
}

const TRACKING_RECENCY_TIMEZONE = 'Asia/Shanghai';
const TRACKING_RECENCY_FORMATTER = new Intl.DateTimeFormat('en-CA', {
  timeZone: TRACKING_RECENCY_TIMEZONE,
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
});

function validTimestamp(value) {
  const parsed = Date.parse(value);
  return Number.isNaN(parsed) ? null : parsed;
}

function calendarDayNumber(value) {
  const date = calendarDayKey(value);
  if (!date) return null;
  const [year, month, day] = date.split('-').map(Number);
  return Math.floor(Date.UTC(year, month - 1, day) / (24 * 60 * 60 * 1000));
}

function calendarDayKey(value) {
  const timestamp = validTimestamp(value);
  if (timestamp === null) return null;
  const parts = Object.fromEntries(TRACKING_RECENCY_FORMATTER
    .formatToParts(new Date(timestamp))
    .filter((part) => part.type !== 'literal')
    .map((part) => [part.type, part.value]));
  return `${parts.year}-${parts.month}-${parts.day}`;
}

export async function ensurePrivateRoot(privateRoot) {
  await mkdir(privateRoot, { recursive: true, mode: 0o700 });
  const info = await stat(privateRoot);
  if (!info.isDirectory()) throw new Error(`${privateRoot} is not a directory`);
}
