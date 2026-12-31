import { execFile } from 'node:child_process';
import { existsSync } from 'node:fs';
import { chmod, copyFile, lstat, mkdir, mkdtemp, readFile, readdir, rename, rm, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { backup as sqliteBackup, DatabaseSync } from 'node:sqlite';
import { createHash } from 'node:crypto';
import { promisify } from 'node:util';

import { fileSha256, stableStringify, verifyStore } from './vita-store.mjs';

const MANIFEST_NAME = 'backup-manifest.json';
const execFileAsync = promisify(execFile);
const RESTORE_STATUS_NAME = 'recovery-status.json';
const EXCLUDED_PRIVATE_ROOT_NAMES = new Set(['backups', RESTORE_STATUS_NAME, '.vita-active.lock', 'vita.sqlite', 'vita.sqlite-shm', 'vita.sqlite-wal']);

function backupIdFor(createdAt) {
  const canonical = new Date(createdAt).toISOString();
  return `vita-backup-${canonical.replace(/[^0-9A-Za-z]/g, '')}`;
}

function isInside(parent, child) {
  const relative = path.relative(parent, child);
  return relative === '' || (!relative.startsWith('..') && !path.isAbsolute(relative));
}

async function copyTree(source, destination, { snapshot = false } = {}) {
  const files = [];
  const byDirectory = new Map();
  async function collect(from, to) {
    const info = await lstat(from);
    if (info.isSymbolicLink()) throw new Error(`backup refuses symbolic links: ${from}`);
    if (info.isDirectory()) {
      await mkdir(to, { recursive: true, mode: 0o700 });
      for (const entry of await readdir(from, { withFileTypes: true })) {
        await collect(path.join(from, entry.name), path.join(to, entry.name));
      }
      return;
    }
    if (!info.isFile()) throw new Error(`backup refuses unsupported file type: ${from}`);
    if (snapshot && process.platform === 'darwin') {
      const directory = path.dirname(to);
      if (!byDirectory.has(directory)) byDirectory.set(directory, []);
      byDirectory.get(directory).push({ from, to, size: info.size });
    } else {
      files.push({ from, to });
    }
  }
  await collect(source, destination);

  // macOS cp -c uses independent copy-on-write files where available, with
  // ordinary copies on other volumes. Batch siblings to bound process count.
  const batches = [];
  for (const [directory, siblings] of byDirectory) {
    if (siblings.length < 8 && siblings.every(file => file.size < 64 * 1024)) {
      files.push(...siblings);
      continue;
    }
    for (let i = 0; i < siblings.length; i += 128) {
      batches.push({ directory, entries: siblings.slice(i, i + 128) });
    }
  }
  await mapFiles(batches, async ({ directory, entries }) => {
    await execFileAsync('/bin/cp', ['-c', ...entries.map(file => file.from), directory]);
    for (const { to } of entries) await chmod(to, 0o600);
  });
  await mapFiles(files, async ({ from, to }) => {
    await mkdir(path.dirname(to), { recursive: true, mode: 0o700 });
    await copyFile(from, to);
    await chmod(to, 0o600);
  });
}

async function mapFiles(items, action) {
  const results = new Array(items.length);
  let cursor = 0;
  let failure;
  // Bound file I/O, preserve manifest order, and drain every in-flight write
  // before allowing the caller to remove a failed staging directory.
  await Promise.all(Array.from({ length: Math.min(8, items.length) }, async () => {
    while (!failure && cursor < items.length) {
      const index = cursor++;
      try { results[index] = await action(items[index]); }
      catch (error) { failure ??= error; }
    }
  }));
  if (failure) throw failure;
  return results;
}

async function copyCanonicalPrivateData(privateRoot, destinationPrivateRoot) {
  for (const entry of await readdir(privateRoot, { withFileTypes: true })) {
    if (EXCLUDED_PRIVATE_ROOT_NAMES.has(entry.name)) continue;
    await copyTree(path.join(privateRoot, entry.name), path.join(destinationPrivateRoot, entry.name), { snapshot: true });
  }
}

async function listFiles(root, relative = '') {
  const current = path.join(root, relative);
  const entries = await readdir(current, { withFileTypes: true });
  const files = [];
  for (const entry of entries) {
    const childRelative = path.join(relative, entry.name);
    const child = path.join(root, childRelative);
    const info = await lstat(child);
    if (info.isSymbolicLink()) throw new Error(`backup contains symbolic link: ${childRelative}`);
    if (info.isDirectory()) files.push(...await listFiles(root, childRelative));
    else if (info.isFile()) files.push(childRelative);
    else throw new Error(`backup contains unsupported file type: ${childRelative}`);
  }
  return files.sort();
}

async function buildFileManifest(snapshotPath) {
  const filesRoot = path.join(snapshotPath, 'private-data');
  const paths = await listFiles(filesRoot);
  return mapFiles(paths, async (relativePath) => {
    const absolutePath = path.join(filesRoot, relativePath);
    const info = await stat(absolutePath);
    const bytes = await readFile(absolutePath);
    return { path: path.join('private-data', relativePath), size_bytes: info.size, sha256: fileSha256(bytes) };
  });
}

function manifestHash(core) {
  return createHash('sha256').update(stableStringify(core)).digest('hex');
}

function databaseCounts(db) {
  const counts = {
    events: db.prepare('SELECT COUNT(*) AS count FROM health_events').get().count,
    facts: db.prepare('SELECT COUNT(*) AS count FROM health_facts').get().count,
    annotations: db.prepare('SELECT COUNT(*) AS count FROM fact_annotations').get().count,
    feedback: db.prepare('SELECT COUNT(*) AS count FROM action_feedback').get().count,
  };
  const additionTableExists = Boolean(db.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'fact_additions'").get());
  if (additionTableExists) counts.additions = db.prepare('SELECT COUNT(*) AS count FROM fact_additions').get().count;
  return counts;
}

export async function verifyBackupSnapshot({ snapshotPath }) {
  const resolvedSnapshot = path.resolve(snapshotPath);
  const manifestPath = path.join(resolvedSnapshot, MANIFEST_NAME);
  if (!existsSync(manifestPath)) throw new Error('backup manifest is missing');
  const manifest = JSON.parse(await readFile(manifestPath, 'utf8'));
  const { manifest_sha256: storedHash, ...core } = manifest;
  if (manifest.schema_version !== 1 || typeof manifest.backup_id !== 'string' || !Array.isArray(manifest.files)) throw new Error('backup manifest is invalid');
  if (storedHash !== manifestHash(core)) throw new Error('backup manifest hash mismatch');
  if (manifest.file_count !== manifest.files.length) throw new Error('backup manifest file count mismatch');

  const actualPaths = (await listFiles(path.join(resolvedSnapshot, 'private-data'))).map((relativePath) => path.join('private-data', relativePath));
  const declaredPaths = manifest.files.map((file) => file.path).sort();
  if (stableStringify(actualPaths) !== stableStringify(declaredPaths)) throw new Error('backup file list mismatch');
  const sizes = await mapFiles(manifest.files, async (file) => {
    const absolutePath = path.join(resolvedSnapshot, file.path);
    const info = await stat(absolutePath);
    const bytes = await readFile(absolutePath);
    if (info.size !== file.size_bytes || fileSha256(bytes) !== file.sha256) throw new Error(`backup file mismatch: ${file.path}`);
    return info.size;
  });
  const totalBytes = sizes.reduce((sum, size) => sum + size, 0);
  if (totalBytes !== manifest.total_bytes) throw new Error('backup total size mismatch');

  const backupPrivateRoot = path.join(resolvedSnapshot, 'private-data');
  const backupDb = new DatabaseSync(path.join(backupPrivateRoot, 'vita.sqlite'), { readOnly: true });
  let capturedSourceCount = 0;
  try {
    const verification = await verifyStore({ db: backupDb, privateRoot: backupPrivateRoot, workspaceRoot: resolvedSnapshot });
    if (!verification.ok) throw new Error(`backup store verification failed: ${JSON.stringify(verification.issues)}`);
    const counts = databaseCounts(backupDb);
    if (stableStringify(counts) !== stableStringify(manifest.stats)) throw new Error('backup database counts mismatch');
    if (verification.receipt_count !== manifest.receipt_count) throw new Error('backup receipt count mismatch');
    if (Number.isInteger(manifest.captured_source_count) && verification.captured_source_count !== manifest.captured_source_count) {
      throw new Error('backup captured source count mismatch');
    }
    capturedSourceCount = verification.captured_source_count;
  } finally {
    backupDb.close();
  }

  return {
    status: 'verified',
    backup_id: manifest.backup_id,
    created_at: manifest.created_at,
    file_count: manifest.files.length,
    total_bytes: manifest.total_bytes,
    event_count: manifest.stats.events,
    receipt_count: manifest.receipt_count,
    captured_source_count: capturedSourceCount,
  };
}

async function verifyRestoredStore({ destinationRoot, expected }) {
  const restoredPrivateRoot = path.join(destinationRoot, 'private-data');
  const restoredDb = new DatabaseSync(path.join(restoredPrivateRoot, 'vita.sqlite'), { readOnly: true });
  try {
    const verification = await verifyStore({ db: restoredDb, privateRoot: restoredPrivateRoot, workspaceRoot: destinationRoot });
    if (!verification.ok) throw new Error(`restored store verification failed: ${JSON.stringify(verification.issues)}`);
    if (verification.event_count !== expected.event_count) throw new Error('restored event count mismatch');
    if (verification.receipt_count !== expected.receipt_count) throw new Error('restored receipt count mismatch');
    if (verification.captured_source_count !== expected.captured_source_count) throw new Error('restored captured source count mismatch');
    return verification;
  } finally {
    restoredDb.close();
  }
}

async function verifyRestoredFiles({ destinationRoot, manifest }) {
  const restoredFiles = await buildFileManifest(destinationRoot);
  if (stableStringify(restoredFiles) !== stableStringify(manifest.files)) throw new Error('restored file manifest mismatch');
  const restoredBytes = restoredFiles.reduce((sum, file) => sum + file.size_bytes, 0);
  if (restoredBytes !== manifest.total_bytes) throw new Error('restored file size mismatch');
}

export async function restoreBackupSnapshot({ snapshotPath, destinationRoot, restoredAt = new Date().toISOString() }) {
  const resolvedSnapshot = path.resolve(snapshotPath);
  const resolvedDestination = path.resolve(destinationRoot);
  if (existsSync(resolvedDestination)) throw new Error('restore destination must not already exist');
  if (isInside(resolvedSnapshot, resolvedDestination) || isInside(resolvedDestination, resolvedSnapshot)) {
    throw new Error('restore destination must be separate from the backup snapshot');
  }
  const backup = await verifyBackupSnapshot({ snapshotPath: resolvedSnapshot });
  const manifest = JSON.parse(await readFile(path.join(resolvedSnapshot, MANIFEST_NAME), 'utf8'));
  const parent = path.dirname(resolvedDestination);
  const staging = path.join(parent, `.${path.basename(resolvedDestination)}.restore-tmp-${process.pid}`);
  if (existsSync(staging)) throw new Error('restore staging path already exists');
  await mkdir(parent, { recursive: true, mode: 0o700 });
  try {
    await mkdir(staging, { recursive: true, mode: 0o700 });
    await copyTree(path.join(resolvedSnapshot, 'private-data'), path.join(staging, 'private-data'));
    await verifyRestoredFiles({ destinationRoot: staging, manifest });
    const verification = await verifyRestoredStore({ destinationRoot: staging, expected: backup });
    const receipt = {
      schema_version: 1,
      status: 'verified',
      restored_at: restoredAt,
      source_backup_id: backup.backup_id,
      source_manifest_sha256: manifest.manifest_sha256,
      event_count: verification.event_count,
      receipt_count: verification.receipt_count,
      captured_source_count: verification.captured_source_count,
    };
    await writeFile(path.join(staging, 'restore-receipt.json'), `${JSON.stringify(receipt, null, 2)}\n`, { encoding: 'utf8', mode: 0o600 });
    await rename(staging, resolvedDestination);
    await verifyRestoredFiles({ destinationRoot: resolvedDestination, manifest });
    await verifyRestoredStore({ destinationRoot: resolvedDestination, expected: backup });
    return { ...receipt, destination: resolvedDestination };
  } catch (error) {
    await rm(staging, { recursive: true, force: true });
    throw error;
  }
}

function restoreStatusHash(core) {
  return createHash('sha256').update(stableStringify(core)).digest('hex');
}

export async function getRestoreDrillStatus({ privateRoot }) {
  const statusPath = path.join(privateRoot, RESTORE_STATUS_NAME);
  if (!existsSync(statusPath)) return { status: 'missing', drilled_at: null };
  try {
    const stored = JSON.parse(await readFile(statusPath, 'utf8'));
    const { status_sha256: storedHash, ...core } = stored;
    if (![1, 2].includes(core.schema_version) || core.status !== 'verified' || typeof core.drilled_at !== 'string') throw new Error('restore drill status is invalid');
    if (!Number.isInteger(core.event_count) || !Number.isInteger(core.receipt_count)) throw new Error('restore drill counts are invalid');
    if (core.schema_version === 2 && !Number.isInteger(core.captured_source_count)) throw new Error('restore drill source count is invalid');
    if (storedHash !== restoreStatusHash(core)) throw new Error('restore drill status hash mismatch');
    return core.schema_version === 1 ? { ...core, captured_source_count: 0 } : core;
  } catch {
    return { status: 'invalid', drilled_at: null };
  }
}

export async function runRestoreDrill({ snapshotPath, privateRoot, drilledAt = new Date().toISOString() }) {
  const drillRoot = await mkdtemp(path.join(os.tmpdir(), 'vita-restore-drill-'));
  try {
    const restored = await restoreBackupSnapshot({
      snapshotPath,
      destinationRoot: path.join(drillRoot, 'restored'),
      restoredAt: drilledAt,
    });
    const statusCore = {
      schema_version: 2,
      status: 'verified',
      drilled_at: drilledAt,
      backup_created_at: (await verifyBackupSnapshot({ snapshotPath })).created_at,
      event_count: restored.event_count,
      receipt_count: restored.receipt_count,
      captured_source_count: restored.captured_source_count,
    };
    const status = { ...statusCore, status_sha256: restoreStatusHash(statusCore) };
    await mkdir(privateRoot, { recursive: true, mode: 0o700 });
    await writeFile(path.join(privateRoot, RESTORE_STATUS_NAME), `${JSON.stringify(status, null, 2)}\n`, { encoding: 'utf8', mode: 0o600 });
    return statusCore;
  } finally {
    await rm(drillRoot, { recursive: true, force: true });
  }
}

export async function createBackupSnapshot({ db, privateRoot, workspaceRoot, backupRoot, createdAt = new Date().toISOString() }) {
  const resolvedPrivateRoot = path.resolve(privateRoot);
  const resolvedBackupRoot = path.resolve(backupRoot);
  if (isInside(resolvedPrivateRoot, resolvedBackupRoot)) throw new Error('backup output must be outside private-data');
  const liveVerification = await verifyStore({ db, privateRoot: resolvedPrivateRoot, workspaceRoot: path.resolve(workspaceRoot) });
  if (!liveVerification.ok) throw new Error(`refusing to back up an invalid store: ${JSON.stringify(liveVerification.issues)}`);

  const backupId = backupIdFor(createdAt);
  const finalPath = path.join(resolvedBackupRoot, backupId);
  const stagingPath = path.join(resolvedBackupRoot, `.${backupId}.tmp-${process.pid}`);
  if (existsSync(finalPath) || existsSync(stagingPath)) throw new Error(`backup already exists: ${backupId}`);
  await mkdir(resolvedBackupRoot, { recursive: true, mode: 0o700 });
  await mkdir(path.join(stagingPath, 'private-data'), { recursive: true, mode: 0o700 });

  try {
    const backupPrivateRoot = path.join(stagingPath, 'private-data');
    const backupDbPath = path.join(backupPrivateRoot, 'vita.sqlite');
    await sqliteBackup(db, backupDbPath);
    await chmod(backupDbPath, 0o600);
    const portableDb = new DatabaseSync(backupDbPath);
    try {
      portableDb.exec('PRAGMA wal_checkpoint(TRUNCATE)');
      portableDb.exec('PRAGMA journal_mode = DELETE');
    } finally {
      portableDb.close();
    }
    await copyCanonicalPrivateData(resolvedPrivateRoot, backupPrivateRoot);

    const backupDb = new DatabaseSync(backupDbPath, { readOnly: true });
    let backupVerification;
    let counts;
    try {
      backupVerification = await verifyStore({ db: backupDb, privateRoot: backupPrivateRoot, workspaceRoot: stagingPath });
      if (!backupVerification.ok) throw new Error(`copied backup is invalid: ${JSON.stringify(backupVerification.issues)}`);
      counts = databaseCounts(backupDb);
    } finally {
      backupDb.close();
    }

    const files = await buildFileManifest(stagingPath);
    const manifestCore = {
      schema_version: 1,
      backup_id: backupId,
      created_at: createdAt,
      format: 'vita-portable-backup',
      stats: counts,
      receipt_count: backupVerification.receipt_count,
      captured_source_count: backupVerification.captured_source_count,
      file_count: files.length,
      total_bytes: files.reduce((sum, file) => sum + file.size_bytes, 0),
      files,
    };
    const manifest = { ...manifestCore, manifest_sha256: manifestHash(manifestCore) };
    await writeFile(path.join(stagingPath, MANIFEST_NAME), `${JSON.stringify(manifest, null, 2)}\n`, { encoding: 'utf8', mode: 0o600 });
    const verified = await verifyBackupSnapshot({ snapshotPath: stagingPath });
    await rename(stagingPath, finalPath);
    // Atomic rename changes the directory name, not its verified contents.
    return { ...verified, path: finalPath };
  } catch (error) {
    await rm(stagingPath, { recursive: true, force: true });
    throw error;
  }
}

export async function getLatestBackupStatus({ backupRoot }) {
  const resolvedRoot = path.resolve(backupRoot);
  if (!existsSync(resolvedRoot)) return { status: 'missing', created_at: null };
  const entries = (await readdir(resolvedRoot, { withFileTypes: true }))
    .filter((entry) => entry.isDirectory() && entry.name.startsWith('vita-backup-'))
    .map((entry) => entry.name);
  if (!entries.length) return { status: 'missing', created_at: null };
  const candidates = await Promise.all(entries.map(async (entry) => {
    try {
      const manifest = JSON.parse(await readFile(path.join(resolvedRoot, entry, MANIFEST_NAME), 'utf8'));
      const createdAt = Date.parse(manifest.created_at);
      return { entry, created_at: Number.isFinite(createdAt) ? createdAt : null };
    } catch {
      return { entry, created_at: null };
    }
  }));
  const latest = candidates
    .sort((a, b) => (b.created_at ?? Number.NEGATIVE_INFINITY) - (a.created_at ?? Number.NEGATIVE_INFINITY) || b.entry.localeCompare(a.entry))[0];
  try {
    return await verifyBackupSnapshot({ snapshotPath: path.join(resolvedRoot, latest.entry) });
  } catch {
    return { status: 'invalid', backup_id: latest.entry, created_at: null };
  }
}
