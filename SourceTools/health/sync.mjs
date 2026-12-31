// The Mac passes an explicit container URL. Never search other accounts or iCloud Drive.
import { lstat } from 'node:fs/promises';
import { DatabaseSync } from 'node:sqlite';
import path from 'node:path';
import { syncAppleHealth } from './apple-health-sync.mjs';
import { withArchiveLock } from './vita-lock.mjs';
import { initSchema, openStore } from './vita-store.mjs';

process.umask(0o077);
const [workspaceRoot, inboxPath] = process.argv.slice(2);
if (typeof DatabaseSync.prototype.serialize !== 'function') throw new Error('Node with node:sqlite serialization required');
if (![workspaceRoot, inboxPath].every(p => p && path.isAbsolute(p))) throw new Error('Missing archive or inbox');
const privateRoot = path.join(workspaceRoot, 'private-data');
const backupRoot = path.join(workspaceRoot, 'private-backups');
const dbPath = path.join(privateRoot, 'vita.sqlite');
for (const dir of [workspaceRoot, privateRoot]) {
  if (!(await lstat(dir)).isDirectory()) throw new Error('Invalid archive directory');
}
const checkExisting = async (file, folder = false) => {
  try {
    const info = await lstat(file);
    if (!(folder ? info.isDirectory() : info.isFile())) throw new Error('Invalid archive entry');
    return true;
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    return false;
  }
};
await withArchiveLock({ privateRoot, command: 'sync-apple-health' }, async () => {
  const previous = await checkExisting(backupRoot, true) ||
                   await checkExisting(path.join(privateRoot, 'apple-health-sync-state.json')) ||
                   await checkExisting(path.join(privateRoot, 'events'), true);
  if (!(await checkExisting(dbPath)) && previous) throw new Error('Restore the missing local index first');
  const db = openStore(dbPath);
  try {
    initSchema(db);
    const result = await syncAppleHealth({ db, privateRoot, workspaceRoot, backupRoot, inboxPath });
    if (result.status === 'attention') process.exitCode = 1;
  } finally {
    db.close();
  }
});
