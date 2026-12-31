import { createHash } from 'node:crypto';
import { mkdir, readFile, rename, writeFile } from 'node:fs/promises';
import path from 'node:path';

export const APPLE_HEALTH_STATE_SCHEMA_VERSION = 1;
export const APPLE_HEALTH_INBOX_NAME = 'VitaHealthInbox';
export function appleHealthStatePath(privateRoot) {
  return path.join(privateRoot, 'apple-health-sync-state.json');
}

export function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

export function emptyAppleHealthState({ inboxPath }) {
  return {
    schema_version: APPLE_HEALTH_STATE_SCHEMA_VERSION,
    inbox_path: path.resolve(inboxPath),
    status: 'awaiting_setup',
    last_attempt_at: null,
    last_successful_import_at: null,
    imported_file_count: 0,
    imported_event_count: 0,
    pending_file_count: 0,
    failed_file_count: 0,
    processed_files: [],
    failures: [],
  };
}

export async function readAppleHealthState({ privateRoot, inboxPath }) {
  try {
    const parsed = JSON.parse(await readFile(appleHealthStatePath(privateRoot), 'utf8'));
    if (parsed.schema_version !== APPLE_HEALTH_STATE_SCHEMA_VERSION || !Array.isArray(parsed.processed_files) || !Array.isArray(parsed.failures)) {
      throw new Error('Apple Health sync state is unsupported');
    }
    return parsed;
  } catch (error) {
    if (error?.code === 'ENOENT') return emptyAppleHealthState({ inboxPath });
    throw error;
  }
}

export async function writeAppleHealthState({ privateRoot, state }) {
  await mkdir(privateRoot, { recursive: true, mode: 0o700 });
  const target = appleHealthStatePath(privateRoot);
  const temporary = `${target}.tmp-${process.pid}`;
  await writeFile(temporary, `${JSON.stringify(state, null, 2)}\n`, { encoding: 'utf8', mode: 0o600 });
  await rename(temporary, target);
}
