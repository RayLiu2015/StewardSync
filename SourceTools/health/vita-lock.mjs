import { randomUUID } from 'node:crypto';
import { hostname } from 'node:os';
import { mkdir, open, readFile, rename, rm, stat } from 'node:fs/promises';
import path from 'node:path';

const LOCK_NAME = '.vita-active.lock';
const STALE_AFTER_MS = 12 * 60 * 60 * 1000;

export function archiveLockPath(privateRoot) {
  return path.join(privateRoot, LOCK_NAME);
}

function processIsAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error?.code === 'EPERM';
  }
}

async function readOwner(lockPath) {
  try {
    const owner = JSON.parse(await readFile(lockPath, 'utf8'));
    if (owner?.schema_version !== 1 || typeof owner.lock_id !== 'string' || typeof owner.started_at !== 'string') return null;
    return owner;
  } catch {
    return null;
  }
}

async function lockAge(lockPath, owner, nowTime) {
  const startedAt = Date.parse(owner?.started_at ?? '');
  if (Number.isFinite(startedAt)) return nowTime - startedAt;
  try {
    return nowTime - (await stat(lockPath)).mtimeMs;
  } catch {
    return 0;
  }
}

async function moveAsideStaleLock(lockPath) {
  const stalePath = `${lockPath}.stale-${randomUUID()}`;
  try {
    await rename(lockPath, stalePath);
  } catch (error) {
    if (error?.code === 'ENOENT') return false;
    throw error;
  }
  await rm(stalePath, { force: true });
  return true;
}

function busyError(owner) {
  const command = typeof owner?.command === 'string' ? owner.command : 'unknown';
  const startedAt = typeof owner?.started_at === 'string' ? owner.started_at : 'unknown';
  const error = new Error(`VITA_ARCHIVE_BUSY: Vita archive is busy with another operation (${command}, started ${startedAt}); retry after it finishes`);
  error.code = 'VITA_ARCHIVE_BUSY';
  return error;
}

export async function acquireArchiveLock({
  privateRoot,
  command,
  now = new Date().toISOString(),
  processId = process.pid,
  hostName = hostname(),
  isProcessAlive = processIsAlive,
  staleAfterMs = STALE_AFTER_MS,
}) {
  await mkdir(privateRoot, { recursive: true, mode: 0o700 });
  const lockPath = archiveLockPath(privateRoot);

  for (let attempt = 0; attempt < 3; attempt += 1) {
    const owner = {
      schema_version: 1,
      lock_id: randomUUID(),
      pid: processId,
      hostname: hostName,
      command,
      started_at: now,
    };
    let handle;
    try {
      handle = await open(lockPath, 'wx', 0o600);
      await handle.writeFile(`${JSON.stringify(owner, null, 2)}\n`, 'utf8');
      let released = false;
      return {
        owner,
        path: lockPath,
        async release() {
          if (released) return;
          released = true;
          await handle.close();
          const current = await readOwner(lockPath);
          if (current?.lock_id === owner.lock_id) await rm(lockPath, { force: true });
        },
      };
    } catch (error) {
      if (handle) {
        await handle.close().catch(() => {});
        await rm(lockPath, { force: true }).catch(() => {});
      }
      if (error?.code !== 'EEXIST') throw error;
      const existing = await readOwner(lockPath);
      const sameHostAlive = existing?.hostname === hostName && isProcessAlive(existing.pid);
      const age = await lockAge(lockPath, existing, Date.parse(now));
      const recoverable = !sameHostAlive && age >= 0 && (existing?.hostname === hostName || age >= staleAfterMs);
      if (!recoverable) throw busyError(existing);
      if (!await moveAsideStaleLock(lockPath)) continue;
    }
  }
  throw new Error('could not acquire Vita archive lock after recovering stale state');
}

export async function withArchiveLock(options, task) {
  const lock = await acquireArchiveLock(options);
  try {
    return await task(lock.owner);
  } finally {
    await lock.release();
  }
}
