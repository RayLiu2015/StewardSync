#!/usr/bin/env python3
"""Archive Apple Notes folders locally. Never write to the source database.
Text envelope: NoteStoreProto.document(2).note(3).note_text(2).
Reference: https://github.com/threeplanetssoftware/apple_cloud_notes_parser/blob/master/proto/notestore.proto
"""
import argparse
from contextlib import ExitStack
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import tempfile
import urllib.parse
import uuid
import zlib
from zoneinfo import ZoneInfo

ARCHIVE = Path.home() / "Library/Application Support/StewardSyncOpen/Workspace/Archive"
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))

from notes_folders import LEGACY, catalog, discover, local, read_index

TZ = ZoneInfo('Asia/Shanghai')
EPOCH = dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc)


def atomic(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.sync-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data); out.flush(); os.fsync(out.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary): os.unlink(temporary)


def json_bytes(value):
    return (json.dumps(value, ensure_ascii=False, indent=2) + '\n').encode()


def fields(data):
    pos = 0
    def varint():
        nonlocal pos
        value = 0
        for shift in range(0, 70, 7):
            if pos >= len(data): raise ValueError('截断的备忘录数据')
            byte = data[pos]; pos += 1; value |= (byte & 127) << shift
            if not byte & 128: return value
        raise ValueError('无效的备忘录数据')
    while pos < len(data):
        tag = varint(); number, wire = tag >> 3, tag & 7
        if not number: raise ValueError('无效的字段编号')
        if wire == 0: value = varint()
        elif wire in (1, 2, 5):
            size = varint() if wire == 2 else (8 if wire == 1 else 4)
            if pos + size > len(data): raise ValueError('截断的备忘录字段')
            value = data[pos:pos + size]; pos += size
        else: raise ValueError('不支持的备忘录字段类型')
        yield number, wire, value


def message_field(data, number):
    matches = [value for field, wire, value in fields(data) if field == number and wire == 2]
    if len(matches) != 1: raise ValueError('正文结构不完整，保留旧归档')
    return matches[0]


def decode_text(blob):
    if blob.startswith(b'\x1f\x8b'):
        decoder = zlib.decompressobj(31)
        raw = decoder.decompress(blob, 32 * 1024 * 1024)
        if not decoder.eof or decoder.unconsumed_tail or decoder.unused_data:
            raise ValueError('正文压缩数据不完整或过大')
    else: raw = blob
    return message_field(message_field(message_field(raw, 2), 3), 2).decode('utf-8')


def stamp(value):
    if value is None: raise ValueError('缺少创建日期，不猜测日记日期')
    return (EPOCH + dt.timedelta(seconds=float(value))).astimezone(TZ)


def identifier(value):
    return str(uuid.UUID(value)).upper()


def hash_bytes(data):
    return hashlib.sha256(data).hexdigest()


def embedded_files(item):
    """Keep original embedded objects even when Notes stores no separate media file."""
    kind = item.get('ZTYPEUTI') or item.get('ZTYPEUTI1')
    info = {k: item[k] for k in ('ZIDENTIFIER', 'ZTYPEUTI', 'ZTYPEUTI1', 'ZTITLE',
                                 'ZSUMMARY', 'ZURLSTRING', 'ZALTTEXT', 'ZTOKENCONTENTIDENTIFIER',
                                 'ZCREATIONDATE', 'ZMODIFICATIONDATE') if item.get(k) is not None}
    files = [(k + '.bin', item[k]) for k in ('ZMERGEABLEDATA', 'ZMERGEABLEDATA1', 'ZMERGEABLEDATA2',
                                             'ZLINKPRESENTATIONARCHIVEDMETADATA', 'ZMETADATADATA')
             if isinstance(item.get(k), bytes) and item[k]]
    if not item['ZMEDIA']:
        if kind == 'com.apple.notes.table':
            if not any(name.startswith('ZMERGEABLEDATA') for name, _ in files):
                raise ValueError('表格原始数据尚未下载')
        elif not item.get('ZURLSTRING') and not item.get('ZALTTEXT'):
            raise ValueError('内嵌附件待处理')
    if files or not item['ZMEDIA']:
        files.append(('内嵌对象.json', json_bytes(info)))
    return files


def attachments_for(db, root, note):
    attachments = []
    for row in db.execute("""SELECT * FROM ZICCLOUDSYNCINGOBJECT
            WHERE (ZNOTE=? OR ZNOTE1=?) AND Z_ENT IN
              (SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME IN ('ICAttachment','ICInlineAttachment'))
            AND COALESCE(ZMARKEDFORDELETION,0)=0 ORDER BY Z_PK""", (note['Z_PK'], note['Z_PK'])):
        item = dict(row)
        extra = embedded_files(item)
        if not row['ZMEDIA']:
            attachments.append((identifier(row['ZIDENTIFIER']), '内嵌对象.json', extra))
            continue
        media = db.execute('SELECT * FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=?', (row['ZMEDIA'],)).fetchone()
        account = db.execute('SELECT ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=?',
                             (note['ZACCOUNT7'],)).fetchone()
        if not media or not account or not account[0] or Path(account[0]).name != account[0]:
            raise ValueError('附件或账户尚未就绪')
        media_id = identifier(media['ZIDENTIFIER'])
        source = local(root, Path('Accounts') / account[0] / 'Media' / media_id)
        if not source.is_dir():
            raise ValueError('附件尚未下载到本机')
        files = []
        for path in sorted(source.rglob('*')):
            if path.is_symlink():
                raise ValueError('附件含符号链接')
            if path.is_file():
                files.append((path.relative_to(source).as_posix(), path.read_bytes()))
        if not files:
            raise ValueError('附件目录为空')
        files.extend(('对象数据/' + name, data) for name, data in extra)
        attachments.append((media_id, media['ZFILENAME'], files))
    return attachments


def save_note(db, notes_root, destination, row, key, previous, folder, summary):
    blob = row['NOTE_BLOB']
    if blob is None:
        raise ValueError('正文尚未下载到本机')
    text = decode_text(blob)
    created = stamp(row['ZCREATIONDATE3'])
    modified = stamp(row['ZMODIFICATIONDATE1'] or row['ZCREATIONDATE3'])
    title = row['ZTITLE1'] or (text.splitlines()[0] if text else '无标题')
    attachments = attachments_for(db, notes_root, row)
    if text.count('\ufffc') > len(attachments):
        raise ValueError('正文含尚未取得的附件')
    source = ' / '.join(folder['source_path'])
    content = {
        'id': key, 'title': title, 'created': created.isoformat(), 'modified': modified.isoformat(),
        'source_folder': source,
        'attachments': [{'id': aid, 'filename': name, 'files': [
            {'path': p, 'sha256': hash_bytes(b)} for p, b in files
        ]} for aid, name, files in attachments],
    }
    metadata = json_bytes(content)
    fingerprint = hash_bytes(blob + metadata)
    relative = previous.get('path', (Path(folder['path']) / created.date().isoformat() / key).as_posix())
    target = local(destination, relative)
    if target.name != key:
        raise ValueError('笔记路径和稳定标识不符')
    old_text = local(target, '原文.txt')
    if not text.strip() and old_text.exists() and old_text.read_bytes().strip():
        raise ValueError('来源正文变为空白，旧版保留待核对')
    markdown = (f'# {title}\n\n创建时间：{created:%Y-%m-%d %H:%M}\n修改时间：{modified:%Y-%m-%d %H:%M}'
                f'\n来源：Apple 备忘录 · {source}\n\n' + text.replace('\ufffc', '[见附件]') + '\n')
    payload = {'原文.txt': text.encode(), '原始数据.bin': blob, 'metadata.json': metadata}
    for aid, name, files in attachments:
        markdown += '\n## 附件\n\n'
        for p, data in files:
            path = f'attachments/{aid}/{p}'
            if path in payload and payload[path] != data:
                raise ValueError('附件路径冲突')
            payload[path] = data
            link = urllib.parse.quote(path, safe='/')
            markdown += f'[{Path(p).name}]({link})\n\n'
    encoded = markdown.encode()
    current = local(target, '笔记.md')
    actual = hash_bytes(current.read_bytes()) if current.is_file() else None
    conflict = actual is not None and actual not in (previous.get('markdown_sha256'), hash_bytes(encoded))
    payload['备忘录更新待核对.md' if conflict else '笔记.md'] = encoded
    paths = [(local(target, name), data) for name, data in payload.items()]

    def intact():
        return all(path.is_file() and path.read_bytes() == data for path, data in paths)

    if intact():
        summary['unchanged'] += 1
    else:
        if target.exists():
            archive = local(destination, Path('.history') / key / dt.datetime.now(TZ).strftime('%Y%m%d-%H%M%S-%f'))
            shutil.copytree(target, archive, symlinks=True)
        for path, data in paths:
            atomic(path, data)
        if not intact():
            raise ValueError('归档回读核对失败')
        summary['updated'] += 1
    if conflict:
        summary['conflicts'] += 1
    summary['attachments'] += len(attachments)
    return {'path': relative, 'title': title, 'fingerprint': fingerprint,
            'markdown_sha256': previous.get('markdown_sha256') if conflict else hash_bytes(encoded),
            'status': 'conflict' if conflict else 'synced'}


def sync(database, notes_root, destination, folder_name=None):
    if not database.is_file():
        raise ValueError('未找到本机备忘录数据库')
    if destination.is_symlink():
        raise ValueError('归档根目录不能是符号链接')
    if folder_name is not None and (destination.parent / 'manifest.json').exists():
        raise ValueError('请在上一级运行全部文件夹同步，避免产生两套索引')
    destination.mkdir(parents=True, exist_ok=True, mode=0o700)
    with ExitStack() as stack:
        locks = [local(destination, '.sync.lock')]
        if folder_name is None and local(destination, LEGACY).is_dir():
            locks.append(local(destination, Path(LEGACY) / '.sync.lock'))
        for path in locks:
            lock = stack.enter_context(path.open('a'))
            fcntl.flock(lock, fcntl.LOCK_EX)
        db = sqlite3.connect(database.resolve().as_uri() + '?mode=ro', uri=True)
        stack.callback(db.close)
        db.row_factory = sqlite3.Row
        db.execute('BEGIN')
        index = read_index(destination, folder_name is None)
        previous_folders = set(index.get('folders', {}))
        folders = discover(db, destination, index, folder_name)
        if folder_name is None:
            if set(index['folders']) != previous_folders:
                # Reserve new paths before creating directories, even if this run is interrupted.
                atomic(destination / 'manifest.json', json_bytes(index))
            for folder in folders.values():
                local(destination, folder['path']).mkdir(mode=0o700, parents=True, exist_ok=True)
        return mirror(db, notes_root, destination, index, folders)


def mirror(db, root, destination, index, folders):
    placeholders = ','.join('?' for _ in folders)
    query = f"""SELECT n.*, CASE WHEN NOT COALESCE(n.ZISPASSWORDPROTECTED,0) THEN d.ZDATA END AS NOTE_BLOB
        FROM ZICCLOUDSYNCINGOBJECT n LEFT JOIN ZICNOTEDATA d ON d.Z_PK=n.ZNOTEDATA
        WHERE n.ZFOLDER IN ({placeholders}) AND COALESCE(n.ZMARKEDFORDELETION,0)=0
        AND n.Z_ENT=COALESCE((SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME='ICNote'),n.Z_ENT)
        ORDER BY n.Z_PK"""
    rows = list(db.execute(query, tuple(folders)))
    keys = [identifier(row['ZIDENTIFIER']) for row in rows]
    seen = set(keys)
    if len(seen) != len(rows):
        raise ValueError('多个来源的笔记标识冲突，保留原索引')
    summary = {'folders': len(folders), 'found': len(rows), 'updated': 0, 'unchanged': 0,
               'locked': 0, 'errors': [], 'attachments': 0, 'conflicts': 0, 'new_issues': 0}
    for key, row in zip(keys, rows):
        previous = index['notes'].get(key, {})
        folder = folders[row['ZFOLDER']]
        if row['ZISPASSWORDPROTECTED']:
            entry = {**previous, 'status': 'locked'}
            summary['locked'] += 1
        else:
            try:
                entry = save_note(db, root, destination, row, key, previous, folder, summary)
            except (OSError, ValueError, TypeError, OverflowError, zlib.error) as error:
                reason = str(error) if type(error) is ValueError else type(error).__name__
                summary['errors'].append({'id': key, 'reason': reason})
                entry = {**previous, 'status': 'pending', 'reason': reason}
        if entry['status'] != 'synced' and (entry['status'] != previous.get('status')
                or entry.get('reason') != previous.get('reason')
                or entry.get('fingerprint') != previous.get('fingerprint')):
            summary['new_issues'] += 1
        index['notes'][key] = {**entry, 'folder': folder['key']}
    for key, entry in index['notes'].items():
        if key not in seen:
            entry['status'] = 'not_in_source'  # Retain the original archive and history.
    index['last_run'] = dt.datetime.now(TZ).isoformat()
    if index['version'] == 2:
        listing = local(destination, '目录.md')
        data = catalog(destination, index)
        old = listing.read_bytes() if listing.exists() else None
        if old != data:
            if old is not None and hash_bytes(old) != index.get('catalog_sha256'):
                atomic(local(destination, f'.history/目录/{hash_bytes(old)}.md'), old)
            atomic(listing, data)
        index['catalog_sha256'] = hash_bytes(data)
    atomic(destination / 'manifest.json', json_bytes(index))
    atomic(local(destination, 'last-run.json'), json_bytes(summary))
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument('--all-folders', action='store_true', help='归档所有正常文件夹（默认）')
    scope.add_argument('--folder', help='仅归档指定文件夹及其子目录，需指定独立的 --destination')
    parser.add_argument('--notes-root', type=Path, default=Path.home() / 'Library/Group Containers/group.com.apple.notes')
    parser.add_argument('--destination', type=Path)
    args = parser.parse_args()
    if args.folder is not None and args.destination is None:
        parser.error('单文件夹模式需指定独立的 --destination')
    os.umask(0o077)
    destination = args.destination or ARCHIVE / 'journals/备忘录'
    if not args.destination and destination.is_dir():
        if destination.resolve() != destination:
            raise ValueError('本地归档路径含符号链接，未写入')
        destination.chmod(0o700)
    result = sync(args.notes_root / 'NoteStore.sqlite', args.notes_root, destination, args.folder)
    print(json.dumps({k: v for k, v in result.items() if k != 'errors'}, ensure_ascii=False))
    if result['errors']:
        print(f"有 {len(result['errors'])} 条待处理，详见本地 last-run.json。既有归档未删除")
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
