import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const execute = promisify(execFile);

// iCloud hydration can block a filesystem read indefinitely. Isolate the read
// so a timeout also terminates the blocked I/O and releases the archive lock.
export async function readHealthExport(filePath, { timeoutMs = 30_000 } = {}) {
  try {
    const { stdout } = await execute(process.execPath, [
      '--input-type=module', '-e',
      'import { readFileSync } from "node:fs"; process.stdout.write(readFileSync(process.argv[1]));',
      filePath,
    ], { encoding: 'buffer', timeout: timeoutMs, killSignal: 'SIGKILL', maxBuffer: 32 * 1024 * 1024 });
    return stdout;
  } catch (error) {
    const failure = new Error(error.killed
      ? 'iCloud 文件读取超时，保留队列并在下次收档时重试'
      : 'iCloud 文件暂时无法读取，保留队列并在下次收档时重试');
    failure.code = error.killed ? 'ICLOUD_READ_TIMEOUT' : 'ICLOUD_READ_FAILED';
    throw failure;
  }
}
