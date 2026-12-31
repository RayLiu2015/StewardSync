import { lstat, mkdtemp, readdir, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';

import { readHealthExport } from './apple-health-export-reader.mjs';
import { reconcileHealthExport } from './apple-health-reconcile.mjs';
import { writeArchiveCatalog } from './vita-catalog.mjs';
import { createBackupSnapshot, getLatestBackupStatus, getRestoreDrillStatus } from './vita-backup.mjs';
import { closeIntakeBundle, decideIntakeBackup, previewIntakeBundle } from './vita-intake.mjs';
import {
  captureSourceBundle,
  verifyStore,
} from './vita-store.mjs';
import {
  readAppleHealthState,
  sha256,
  writeAppleHealthState,
} from './apple-health-sync-status.mjs';

const EXPORT_NAME = /^vita-health-\d{8}-\d{6}-\d{3}-[a-f0-9]{8}\.json$/;

function publicResult(state, extras = {}) {
  return {
    status: state.status,
    last_attempt_at: state.last_attempt_at,
    last_successful_import_at: state.last_successful_import_at,
    imported_file_count: state.imported_file_count,
    imported_event_count: state.imported_event_count,
    pending_file_count: state.pending_file_count,
    failed_file_count: state.failed_file_count,
    ...extras,
  };
}

function attachEvidence(bundle, captured) {
  return {
    ...bundle,
    events: bundle.events.map((event) => ({
      ...event,
      source: {
        ...event.source,
        original_path: captured.original_path,
        sha256: captured.sha256,
      },
    })),
  };
}

function validateHealthKitEnvelope(bundle) {
  if (bundle?.source_title !== 'Vita 健康桥 HealthKit 增量导出') {
    throw new Error('不是 Vita 健康桥导出文件');
  }
  if (!Array.isArray(bundle.events) || bundle.events.length < 1 || bundle.events.length > 50) {
    throw new Error('HealthKit 导出应包含 1–50 条事件');
  }
  for (const event of bundle.events) {
    if (event?.source?.kind !== 'device') throw new Error('HealthKit 导出只允许 device 来源');
  }
}

// Independent phone exports within a second can both be chunk 001. The
// random filename suffix is not a clock. Keep the existing file order across
// seconds, and never move an export past an unreadable/invalid envelope.
function orderPendingExports(candidates) {
  const ordered = [];
  let group = [];
  function flush() {
    group.sort((a, b) => Date.parse(a.bundle.received_at) - Date.parse(b.bundle.received_at));
    const producer = new Map();
    for (const item of group) {
      for (const event of item.bundle.events) {
        if (!producer.has(event.id)) producer.set(event.id, item);
      }
    }
    // Resolve ties by following the actual correction references. Missing
    // targets are still rejected by intake, including on a partial download.
    const waiting = new Set(group);
    while (waiting.size) {
      const next = group.find(item => waiting.has(item) && item.bundle.events.every(event =>
        !Array.isArray(event.fact_corrections) || event.fact_corrections.every(correction => {
          const source = producer.get(correction?.target_event_id);
          return source === item || !waiting.has(source);
        })));
      if (!next) {
        ordered.push({ ...waiting.values().next().value, error: new Error('同秒健康导出存在循环更正引用') });
        break;
      }
      ordered.push(next);
      waiting.delete(next);
    }
    group = [];
  }
  for (const candidate of candidates) {
    try {
      const bundle = JSON.parse(candidate.bytes.toString('utf8'));
      validateHealthKitEnvelope(bundle);
      const second = Math.floor(Date.parse(bundle.received_at) / 1000);
      if (!Number.isFinite(second)) throw new Error('健康导出时间无效');
      if (group.length && second !== group[0].second) flush();
      group.push({ ...candidate, bundle, second });
    } catch (error) {
      flush();
      ordered.push({ ...candidate, error });
      break;
    }
  }
  flush();
  return ordered;
}

async function verifyArchive({ db, privateRoot, workspaceRoot }) {
  const verification = await verifyStore({ db, privateRoot, workspaceRoot });
  if (!verification.ok) throw new Error(`Apple Health 入库后校验失败: ${JSON.stringify(verification.issues)}`);
  return verification;
}

async function exportFiles(inboxPaths) {
  const files = [];
  let existingInboxCount = 0;
  for (const inboxPath of inboxPaths) {
    let folder;
    try {
      folder = await lstat(inboxPath);
    } catch (error) {
      if (error?.code === 'ENOENT') continue;
      throw error;
    }
    if (!folder.isDirectory()) throw new Error('Apple Health 收件箱不是文件夹');
    existingInboxCount += 1;
    const entries = await readdir(inboxPath, { withFileTypes: true });
    files.push(...entries
      .filter((entry) => entry.isFile() && EXPORT_NAME.test(entry.name))
      .map((entry) => path.join(inboxPath, entry.name)));
  }
  if (existingInboxCount === 0) {
    const error = new Error('Apple Health 收件箱尚未建立');
    error.code = 'ENOENT';
    throw error;
  }
  return files.sort((left, right) => {
    const byName = path.basename(left).localeCompare(path.basename(right), 'en');
    return byName || left.localeCompare(right, 'en');
  });
}

function failureEntry({ fileHash, now, message }) {
  return {
    sha256: fileHash,
    first_seen_at: now,
    last_attempt_at: now,
    error_code: 'invalid_or_unimportable_export',
    error_summary: String(message).slice(0, 500),
  };
}

function sourceBundleShaForDeviceExport(fileHash, sizeBytes) {
  const manifest = {
    schema_version: 2,
    source_count: 1,
    intake_context: {
      material_type: 'device_export',
      expected_file_count: 1,
      file_structure: 'single_file',
      completeness: 'complete',
      conclusion_state: 'not_applicable',
    },
    files: [{ name: '001.json', sha256: fileHash, size_bytes: sizeBytes }],
  };
  return sha256(Buffer.from(`${JSON.stringify(manifest, null, 2)}\n`));
}

function reconcileProcessedEventCounts(db, state, fileMetadataByHash) {
  const countBySource = db.prepare('SELECT COUNT(*) AS count FROM health_events WHERE source_sha256 = ?');
  const processedFiles = state.processed_files.map((entry) => {
    const sizeBytes = fileMetadataByHash.get(entry.sha256);
    if (!Number.isInteger(sizeBytes)) return entry;
    const sourceBundleSha = sourceBundleShaForDeviceExport(entry.sha256, sizeBytes);
    const archivedCount = countBySource.get(sourceBundleSha)?.count ?? 0;
    return archivedCount > entry.newly_inserted_count
      ? { ...entry, newly_inserted_count: archivedCount }
      : entry;
  });
  return {
    ...state,
    processed_files: processedFiles,
    imported_event_count: processedFiles.reduce((sum, entry) => sum + entry.newly_inserted_count, 0),
  };
}

export async function syncAppleHealth({
  db,
  privateRoot,
  workspaceRoot,
  backupRoot,
  inboxPath,
  inboxPaths,
  now = new Date().toISOString(),
  readExport = readHealthExport,
  onProgress = () => {},
}) {
  const resolvedInboxPaths = (inboxPaths ?? (inboxPath ? [inboxPath] : [])).map((candidate) => path.resolve(candidate));
  if (!resolvedInboxPaths.length) throw new Error("An explicit local inbox is required");
  const primaryInboxPath = resolvedInboxPaths[0];
  let state = await readAppleHealthState({ privateRoot, inboxPath: primaryInboxPath });
  state = { ...state, inbox_path: primaryInboxPath, last_attempt_at: now, read_error: null, unscanned_file_count: 0, maintenance_error: null };
  let files;
  try {
    files = await exportFiles(resolvedInboxPaths);
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
    state = { ...state, status: 'awaiting_setup', pending_file_count: 0, failed_file_count: state.failures.length };
    await writeAppleHealthState({ privateRoot, state });
    await verifyArchive({ db, privateRoot, workspaceRoot });
    return publicResult(state, { imported_now: 0, events_imported_now: 0 });
  }

  const processedHashes = new Set(state.processed_files.map((entry) => entry.sha256));
  const candidates = [];
  const availableHashes = new Set();
  const fileMetadataByHash = new Map();
  state.status = 'syncing';
  await writeAppleHealthState({ privateRoot, state });
  for (const [index, filePath] of files.entries()) {
    let bytes;
    try {
      bytes = await readExport(filePath);
    } catch (error) {
      // Stop before later exports: corrections can depend on earlier events.
      state.read_error = { file_name: path.basename(filePath), error_code: error.code ?? 'ICLOUD_READ_FAILED', last_attempt_at: now };
      state.unscanned_file_count = files.length - index;
      break;
    }
    const fileHash = sha256(bytes);
    const alreadySeen = availableHashes.has(fileHash);
    availableHashes.add(fileHash);
    fileMetadataByHash.set(fileHash, bytes.length);
    if (!processedHashes.has(fileHash) && !alreadySeen) candidates.push({ filePath, bytes, fileHash });
    if ((index + 1) % 50 === 0 || index + 1 === files.length) onProgress({ phase: 'scan', scanned: index + 1, total: files.length, pending: candidates.length });
  }
  state = reconcileProcessedEventCounts(db, state, fileMetadataByHash);
  if (!state.read_error) state.failures = state.failures.filter((entry) => availableHashes.has(entry.sha256));
  state = {
    ...state,
    status: candidates.length ? 'syncing' : state.failures.length || state.read_error ? 'attention' : 'current',
    pending_file_count: candidates.length + state.unscanned_file_count,
    failed_file_count: state.failures.length + Number(Boolean(state.read_error)),
  };
  await writeAppleHealthState({ privateRoot, state });

  let importedNow = 0;
  let eventsImportedNow = 0;
  let archiveVerified = false;
  const backupSession = {};
  let intakeSequence = 0;
  for (const [candidateIndex, candidate] of orderPendingExports(candidates).entries()) {
    const parsedNow = Date.parse(now);
    const candidateNow = Number.isFinite(parsedNow)
      ? new Date(parsedNow + candidateIndex).toISOString()
      : now;
    let stagingRoot;
    try {
      if (candidate.error) throw candidate.error;
      const exportedBundle = candidate.bundle;
      if (!archiveVerified) {
        const verification = await verifyStore({ db, privateRoot, workspaceRoot });
        if (!verification.ok) throw new Error(`Apple Health 入库前校验失败: ${JSON.stringify(verification.issues)}`);
        archiveVerified = true;
      }
      const bundles = await reconcileHealthExport({ db, bundle: exportedBundle, workspaceRoot, now });
      const sourceHash = sourceBundleShaForDeviceExport(candidate.fileHash, candidate.bytes.length);
      const archivedFromFile = () => db.prepare('SELECT COUNT(*) AS count FROM health_events WHERE source_sha256 = ?').get(sourceHash).count;

      if (bundles.length === 0) {
        importedNow += 1;
        state.processed_files.push({
          sha256: candidate.fileHash,
          batch_id: exportedBundle.batch_id,
          imported_at: now,
          event_count: exportedBundle.events.length,
          newly_inserted_count: archivedFromFile(),
        });
        state.failures = state.failures.filter((entry) => entry.sha256 !== candidate.fileHash);
        state = {
          ...state,
          status: state.pending_file_count <= 1 && state.failures.length === 0 ? 'current' : 'syncing',
          last_successful_import_at: now,
          imported_file_count: state.processed_files.length,
          imported_event_count: state.processed_files.reduce((sum, entry) => sum + entry.newly_inserted_count, 0),
          pending_file_count: Math.max(0, state.pending_file_count - 1),
          failed_file_count: state.failures.length + Number(Boolean(state.read_error)),
        };
        await writeAppleHealthState({ privateRoot, state });
        continue;
      }

      let captured;
      for (const bundle of bundles) {
        const partNow = Number.isFinite(parsedNow) ? new Date(parsedNow + intakeSequence++).toISOString() : now;
        const preliminary = await previewIntakeBundle({
          db, bundle, privateRoot, workspaceRoot,
          previewedAt: partNow,
          verifyExistingArchive: false,
        });
        if (preliminary.status === 'rejected') throw new Error(preliminary.error);

        if (!captured) {
          // Capture exactly the bytes that were hashed and validated.
          stagingRoot = await mkdtemp(path.join(os.tmpdir(), 'vita-health-export-'));
          const stagedPath = path.join(stagingRoot, 'export.json');
          await writeFile(stagedPath, candidate.bytes, { mode: 0o600 });
          captured = await captureSourceBundle({
            db, inputPaths: [stagedPath],
            intakeContext: {
              material_type: 'device_export', expected_file_count: 1,
              file_structure: 'single_file', completeness: 'complete', conclusion_state: 'not_applicable',
            },
            privateRoot, workspaceRoot, capturedAt: candidateNow,
          });
        }
        const evidencedBundle = attachEvidence(bundle, captured);
        const evidencedPreview = await previewIntakeBundle({
          db, bundle: evidencedBundle, inputPath: candidate.filePath,
          privateRoot, workspaceRoot, previewedAt: partNow,
          verifyExistingArchive: false,
        });
        if (evidencedPreview.status === 'rejected') throw new Error(evidencedPreview.error);
        const closed = await closeIntakeBundle({
          db, bundle: evidencedBundle, inputPath: candidate.filePath,
          privateRoot, workspaceRoot, backupRoot,
          backupCreatedAt: partNow, recoveryStatus: await getRestoreDrillStatus({ privateRoot }),
          refreshCatalog: false, backupSession,
        });
        eventsImportedNow += closed.newly_inserted_count;
      }
      importedNow += 1;
      state.processed_files.push({
        sha256: candidate.fileHash,
        batch_id: exportedBundle.batch_id,
        imported_at: now,
        event_count: exportedBundle.events.length,
        newly_inserted_count: archivedFromFile(),
      });
      state.failures = state.failures.filter((entry) => entry.sha256 !== candidate.fileHash);
      state = {
        ...state,
        status: state.pending_file_count <= 1 && state.failures.length === 0 ? 'current' : 'syncing',
        last_successful_import_at: now,
        imported_file_count: state.processed_files.length,
        imported_event_count: state.processed_files.reduce((sum, entry) => sum + entry.newly_inserted_count, 0),
        pending_file_count: Math.max(0, state.pending_file_count - 1),
        failed_file_count: state.failures.length + Number(Boolean(state.read_error)),
      };
      await writeAppleHealthState({ privateRoot, state });
      onProgress({ phase: 'import', imported: importedNow, total: candidates.length, events: eventsImportedNow });
    } catch (error) {
      const existing = state.failures.find((entry) => entry.sha256 === candidate.fileHash);
      state.failures = [
        ...state.failures.filter((entry) => entry.sha256 !== candidate.fileHash),
        existing
          ? { ...existing, last_attempt_at: now, error_summary: String(error.message).slice(0, 500) }
          : failureEntry({ fileHash: candidate.fileHash, now, message: error.message }),
      ];
      state = {
        ...state,
        status: 'attention',
        failed_file_count: state.failures.length + Number(Boolean(state.read_error)),
      };
      await writeAppleHealthState({ privateRoot, state });
      break;
    } finally {
      if (stagingRoot) await rm(stagingRoot, { recursive: true, force: true });
    }
  }

  if (state.read_error) {
    state.status = 'attention';
    await writeAppleHealthState({ privateRoot, state });
  }
  const verification = await verifyArchive({ db, privateRoot, workspaceRoot });
  // Recover a run interrupted after commit but before its backup/checkpoint.
  // Such exports can be all duplicates on retry and never call close-intake.
  let backup = backupSession.latest ?? await getLatestBackupStatus({ backupRoot });
  const backupDecision = decideIntakeBackup({
    bundle: { events: [] }, ingestResult: { status: 'duplicate_batch' }, latestBackupStatus: backup,
    totalEvents: verification.event_count, currentReceiptCount: verification.receipt_count,
    currentCapturedSourceCount: verification.captured_source_count, now,
  });
  if (backupDecision.create) {
    try {
      backup = await createBackupSnapshot({ db, privateRoot, workspaceRoot, backupRoot,
        createdAt: Number.isFinite(Date.parse(now)) ? new Date(Date.parse(now) + intakeSequence).toISOString() : now });
    } catch (error) {
      state.status = 'attention';
      state.maintenance_error = 'backup_incomplete';
      await writeAppleHealthState({ privateRoot, state });
      throw error;
    }
  }
  // Refresh once per run, including recovery after an interrupted prior run.
  const catalog = await writeArchiveCatalog({ db, privateRoot, workspaceRoot, generatedAt: now });
  return publicResult(state, {
    imported_now: importedNow, events_imported_now: eventsImportedNow,
    unscanned_file_count: state.unscanned_file_count, catalog,
    backup: { status: backup.status, event_count: backup.event_count, receipt_count: backup.receipt_count,
      unbacked_events: verification.event_count - backup.event_count },
  });
}
