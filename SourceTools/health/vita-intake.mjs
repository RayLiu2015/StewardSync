import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';

import { createBackupSnapshot, getLatestBackupStatus } from './vita-backup.mjs';
import { buildBackupProjection, ingestBatch, openStore, verifyStore } from './vita-store.mjs';
import { writeArchiveCatalog } from './vita-catalog.mjs';

const IMPORTANT_BACKUP_EVENT_TYPES = new Set(['physical_exam', 'lab_result', 'imaging_result', 'medical_visit', 'prescription']);
const MAX_BACKUP_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const MAX_UNBACKED_EVENTS = 20;

function timestamp(value) {
  const parsed = Date.parse(value ?? '');
  return Number.isFinite(parsed) ? parsed : null;
}

export function decideIntakeBackup({ bundle, ingestResult, latestBackupStatus, totalEvents, currentReceiptCount, currentCapturedSourceCount = 0, now, forceBackup = false }) {
  if (forceBackup) return { create: true, reason: 'forced' };
  if (latestBackupStatus?.status !== 'verified') return { create: true, reason: 'missing_or_invalid' };

  const isReplay = ingestResult.status === 'duplicate_batch';
  const insertedIds = new Set(isReplay ? [] : ingestResult.outcomes.filter((outcome) => outcome.status === 'inserted').map((outcome) => outcome.input_event_id));
  if (bundle.events.some((event) => insertedIds.has(event.id) && IMPORTANT_BACKUP_EVENT_TYPES.has(event.event_type))) {
    return { create: true, reason: 'medical_evidence' };
  }

  const coveredEvents = Number.isInteger(latestBackupStatus.event_count) ? latestBackupStatus.event_count : -1;
  const coveredReceipts = Number.isInteger(latestBackupStatus.receipt_count) ? latestBackupStatus.receipt_count : -1;
  const coveredSources = Number.isInteger(latestBackupStatus.captured_source_count)
    ? latestBackupStatus.captured_source_count
    : currentCapturedSourceCount === 0 ? 0 : -1;
  const unbackedEvents = totalEvents - coveredEvents;
  const unbackedReceipts = currentReceiptCount - coveredReceipts;
  const unbackedSources = currentCapturedSourceCount - coveredSources;
  if (unbackedEvents < 0 || coveredEvents < 0 || unbackedReceipts < 0 || coveredReceipts < 0 || unbackedSources < 0 || coveredSources < 0) return { create: true, reason: 'coverage_unknown' };
  if (unbackedEvents >= MAX_UNBACKED_EVENTS || unbackedReceipts >= MAX_UNBACKED_EVENTS || unbackedSources >= MAX_UNBACKED_EVENTS) return { create: true, reason: 'event_threshold' };

  const backupAt = timestamp(latestBackupStatus.created_at);
  const currentAt = timestamp(now);
  if (backupAt === null || currentAt === null || currentAt - backupAt >= MAX_BACKUP_AGE_MS) {
    return { create: true, reason: 'age_threshold' };
  }
  return { create: false, reason: unbackedEvents > 0 || unbackedReceipts > 0 || unbackedSources > 0 ? 'recent_backup_with_gap' : 'current_backup' };
}

function publicBackupResult(action, reason, projected) {
  return {
    action,
    reason,
    status: projected.status,
    created_at: projected.created_at,
    event_count: projected.event_count,
    coverage: projected.coverage,
    unbacked_events: projected.unbacked_events,
    unbacked_receipts: projected.unbacked_receipts,
    unbacked_sources: projected.unbacked_sources,
  };
}

function unchangedDatabase(db, beforeBytes) {
  return Buffer.from(beforeBytes).equals(Buffer.from(db.serialize()));
}

export async function previewIntakeBundle({
  db,
  bundle,
  inputPath = null,
  privateRoot,
  workspaceRoot,
  previewedAt = new Date().toISOString(),
  verifyExistingArchive = true,
}) {
  // A locked multi-file sync has already verified the archive at its previous
  // close. Candidate schema, references and sources are still checked below.
  const verification = verifyExistingArchive ? await verifyStore({ db, privateRoot, workspaceRoot }) : null;
  if (verification && !verification.ok) throw new Error(`refusing to preview against an invalid store: ${JSON.stringify(verification.issues)}`);

  const authoritativeBytes = db.serialize();
  const previewRoot = await mkdtemp(path.join(os.tmpdir(), 'vita-intake-preview-'));
  const previewPrivateRoot = path.join(previewRoot, 'private-data');
  const previewDbPath = path.join(previewRoot, 'preview.sqlite');
  await writeFile(previewDbPath, authoritativeBytes, { mode: 0o600 });
  const previewDb = openStore(previewDbPath);

  try {
    let ingestResult;
    try {
      ingestResult = await ingestBatch({
        db: previewDb,
        bundle,
        privateRoot: previewPrivateRoot,
        evidencePrivateRoot: privateRoot,
        receiptLookupRoot: privateRoot,
        workspaceRoot,
        inputPath,
      });
    } catch (error) {
      if (!unchangedDatabase(db, authoritativeBytes)) throw new Error('authoritative database changed during rejected preview');
      return {
        status: 'rejected',
        batch_id: bundle?.batch_id ?? null,
        previewed_at: previewedAt,
        authoritative_store_unchanged: true,
        error: error.message,
      };
    }

    {
      if (!unchangedDatabase(db, authoritativeBytes)) throw new Error('authoritative database changed during preview');
      const replay = ingestResult.status === 'duplicate_batch';
      return {
        status: 'preview', batch_id: bundle.batch_id, previewed_at: previewedAt,
        authoritative_store_unchanged: true,
        inserted_count: replay ? 0 : ingestResult.inserted_count,
        duplicate_count: replay ? bundle.events.length : ingestResult.duplicate_count,
        application_impact: { status: 'not_requested' },
      };
    }

  } finally {
    previewDb.close();
    await rm(previewRoot, { recursive: true, force: true });
  }
}

export async function closeIntakeBundle({
  db,
  bundle,
  inputPath = null,
  privateRoot,
  workspaceRoot,
  backupRoot,
  backupCreatedAt = new Date().toISOString(),
  forceBackup = false,
  refreshCatalog = true,
  backupSession = null,
}) {
  const ingestResult = await ingestBatch({ db, bundle, privateRoot, workspaceRoot, inputPath });
  const verification = await verifyStore({ db, privateRoot, workspaceRoot });
  if (!verification.ok) throw new Error(`intake verification failed: ${JSON.stringify(verification.issues)}`);

  const totalEvents = db.prepare('SELECT COUNT(*) AS count FROM health_events').get().count;
  // Reuse a verified immutable snapshot only within one locked sync run.
  // A newly created snapshot replaces this cache after its full verification.
  const latestBackupStatus = backupSession?.latest ?? await getLatestBackupStatus({ backupRoot });
  const decision = decideIntakeBackup({
    bundle,
    ingestResult,
    latestBackupStatus,
    totalEvents,
    currentReceiptCount: verification.receipt_count,
    currentCapturedSourceCount: verification.captured_source_count,
    now: backupCreatedAt,
    forceBackup,
  });
  const backupStatus = decision.create
    ? await createBackupSnapshot({ db, privateRoot, workspaceRoot, backupRoot, createdAt: backupCreatedAt })
    : latestBackupStatus;
  if (backupSession) backupSession.latest = backupStatus;
  let catalog = { status: 'deferred' };
  try {
    if (refreshCatalog) catalog = await writeArchiveCatalog({ db, privateRoot, workspaceRoot, generatedAt: backupCreatedAt });
  } catch (error) {
    // A readable view is regenerable; a view failure must not prevent the
    // authoritative archive and its backup from completing successfully.
    catalog = { status: 'attention', message: error.message, retry: '核对本机目录权限后再从归集同步' };
  }

  return {
    status: 'closed',
    batch_id: bundle.batch_id,
    intake_status: ingestResult.status,
    newly_inserted_count: ingestResult.status === 'duplicate_batch' ? 0 : ingestResult.inserted_count,
    duplicate_count: ingestResult.status === 'duplicate_batch' ? bundle.events.length : ingestResult.duplicate_count,
    catalog,
    verification: {
      status: 'verified',
      event_count: verification.event_count,
      receipt_count: verification.receipt_count,
      captured_source_count: verification.captured_source_count,
    },
    backup: publicBackupResult(decision.create ? 'created' : 'reused', decision.reason, buildBackupProjection(backupStatus, totalEvents, verification.receipt_count, verification.captured_source_count)),
  };
}
