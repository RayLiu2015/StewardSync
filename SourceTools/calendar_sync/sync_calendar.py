#!/usr/bin/env python3
"""One-way local archive of Apple Calendar events on this Mac. Never edit the source."""
import base64
import datetime as dt
import fcntl
from hashlib import sha256
import html
import json
import os
from pathlib import Path
import re
import sqlite3
import tempfile
from collections import defaultdict
from contextlib import closing
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

ARCHIVE = Path.home() / "Library/Application Support/StewardSyncOpen/Workspace/Archive"

SOURCE = Path.home() / 'Library/Group Containers/group.com.apple.calendar/Calendar.sqlitedb'
DEST = ARCHIVE / 'calendars'
EPOCH = dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc)
LOCAL = ZoneInfo('Asia/Taipei')
EVENT = 2  # CalendarItem.entity_type in this Mac's Calendar.sqlitedb
FIELDS = """UUID unique_identifier summary description start_date start_tz end_date end_tz all_day orig_date
status invitation_status availability privacy_level url last_modified sequence_num
response_comment has_recurrences has_attachment has_attendees creation_date
default_alarm_removed calendar_scale travel_time travel_advisory_behavior proposed_start_date
conference_url recurrence_set special_day""".split()


def digest(data):
    return sha256(data).hexdigest()


def encoded(obj):
    return (json.dumps(obj, sort_keys=True, ensure_ascii=False, indent=2, allow_nan=False,
                       default=lambda b: {'base64': base64.b64encode(b).decode('ascii')}) + '\n').encode()


def stamp(seconds, zone, all_day):
    if seconds is None:
        raise ValueError('missing time')
    value = EPOCH + dt.timedelta(seconds=seconds)
    if all_day or zone in (None, '', '_float', 'floating'):
        return value.date().isoformat() if all_day else value.replace(tzinfo=None).isoformat()
    try:
        return value.astimezone(ZoneInfo(zone)).isoformat()
    except (ZoneInfoNotFoundError, ValueError):
        return value.isoformat()  # Original timezone text is retained alongside UTC.


def grouped(db, query):
    result = defaultdict(list)
    for row in db.execute(query):
        item = dict(row)
        result[item.pop('owner_id')].append(item)
    return result


def read_source(path):
    if not path.is_file() or path.is_symlink() or not path.stat().st_size:
        raise FileNotFoundError('missing source')
    with closing(sqlite3.connect(path.absolute().as_uri() + '?mode=ro', uri=True, timeout=8)) as db:
        db.row_factory = sqlite3.Row
        db.execute('PRAGMA query_only=ON')
        db.execute('BEGIN')
        catalog, by_number = {}, {}
        for r in db.execute("""SELECT c.ROWID AS num,c.UUID,c.title,c.color,c.notes,
                s.persistent_id,s.type AS account_type FROM Calendar c
                JOIN Store s ON s.ROWID=c.store_id WHERE NOT coalesce(s.disabled,0)
                AND ((c.supported_entity_types & ?) != 0 OR EXISTS
                (SELECT 1 FROM CalendarItem i WHERE i.calendar_id=c.ROWID AND i.entity_type=?))""",
                            (1 << EVENT, EVENT)):
            if not r['UUID'] or not r['persistent_id']:
                raise ValueError('unstable calendar id')
            account = digest(str(r['persistent_id']).encode())
            ck = digest(encoded([account, r['UUID']]))
            if ck in catalog:
                raise ValueError('duplicate calendar id')
            by_number[r['num']] = ck
            catalog[ck] = dict(account=account, **{k: r[k] for k in ('UUID','title','color','notes','account_type')})

        # Read the same transaction for masters, detached occurrences and related tables.
        rules = grouped(db, """SELECT owner_id,UUID,frequency,interval,week_start,count,end_date,
            specifier,by_month_months FROM Recurrence""")
        exceptions = grouped(db, 'SELECT owner_id,date FROM ExceptionDate')
        alerts = grouped(db, """SELECT calendaritem_owner_id AS owner_id,UUID,trigger_date,
            trigger_interval,type,proximity,disabled,default_alarm,email_address FROM Alarm
            WHERE calendaritem_owner_id>0""")
        places = grouped(db, """SELECT coalesce(nullif(l.item_owner_id,0),nullif(l.start_loc_owner_id,0),
            nullif(l.end_loc_owner_id,0),nullif(l.client_loc_owner_id,0),a.calendaritem_owner_id) AS owner_id,
            l.title,l.address,l.latitude,l.longitude,l.radius,l.reference_frame,a.UUID AS alarm,
            CASE WHEN l.start_loc_owner_id>0 THEN 'start' WHEN l.end_loc_owner_id>0 THEN 'end'
            WHEN l.client_loc_owner_id>0 THEN 'client' WHEN l.alarm_owner_id>0 THEN 'alarm'
            ELSE 'event' END AS kind FROM Location l LEFT JOIN Alarm a ON a.ROWID=l.alarm_owner_id""")
        people = grouped(db, """SELECT p.owner_id,p.UUID,p.type,p.status,p.role,p.email,p.phone_number,
            p.is_self,p.comment,i.display_name,i.address,p.ROWID=e.organizer_id AS organizer
            FROM Participant p JOIN CalendarItem e ON p.owner_id=e.ROWID
            LEFT JOIN Identity i ON i.ROWID=p.identity_id""")
        attachments = grouped(db, """SELECT a.owner_id,f.UUID,f.format,f.filename,f.file_size,f.local_path
            FROM Attachment a LEFT JOIN AttachmentFile f ON f.ROWID=a.file_id""")
        items = {}
        for row in db.execute("""SELECT e.*,parent.UUID AS master FROM CalendarItem e
                LEFT JOIN CalendarItem parent ON parent.ROWID=e.orig_item_id
                WHERE e.entity_type=? AND NOT coalesce(e.hidden,0)
                AND NOT coalesce(e.phantom_master,0) AND NOT coalesce(e.junk_status,0)""", (EVENT,)):
            ck = by_number.get(row['calendar_id'])
            if not ck:
                continue
            uid = row['UUID'] or row['unique_identifier']
            if not uid:
                raise ValueError('missing event id')
            key = digest(encoded([ck, uid]))
            if key in items:
                raise ValueError('duplicate event id')
            ev = {k: row[k] for k in FIELDS if k in row.keys() and row[k] is not None}
            ev['calendar'] = ck
            ev['master'] = row['master']
            for side in ('start','end'):
                ev[side] = stamp(row[side+'_date'], row[side+'_tz'], row['all_day'])
            for name, group in [('rules',rules),('exceptions',exceptions),('alerts',alerts),
                                ('locations',places),('participants',people),('attachments',attachments)]:
                ev[name] = sorted(group[row['ROWID']], key=encoded)
            items[key] = ev
        if not catalog or not items:
            raise ValueError('no readable calendar events')
        return catalog, items


def put(path, data, immutable=False):
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError('unsafe path')
    if path.exists():
        if path.read_bytes() == data:
            return
        if immutable:
            raise ValueError('local version conflict')
    path.parent.mkdir(mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        if immutable:
            os.link(tmp, path)
        else:
            os.replace(tmp, path)
        if path.read_bytes() != data:
            raise OSError('verification failed')
    finally:
        Path(tmp).unlink(missing_ok=True)


def object_path(root, folder, h):
    if not re.fullmatch('[0-9a-f]{64}', h):
        raise ValueError('invalid hash')
    return root / folder / (h + ('.json' if folder != 'attachments' else ''))


def save_blob(root, folder, data):
    h = digest(data)
    put(object_path(root, folder, h), data, immutable=True)
    return h


def check_blob(root, folder, h):
    path = object_path(root, folder, h)
    if path.is_symlink() or digest(path.read_bytes()) != h:
        raise ValueError('archive changed')


def save_attachments(root, source, ev, key, issues):
    base = source.parent / 'Attachments'
    for num, part in enumerate(ev['attachments']):
        local_path = part.pop('local_path', None)
        if local_path:
            candidate = base / local_path
            try:
                file = candidate.resolve(strict=True)
                if (not base.is_symlink() and file.is_relative_to(base) and file.is_file()
                        and not candidate.is_symlink()):
                    data = file.read_bytes()
                    if part['file_size'] in (None, len(data)):
                        part['sha256'] = save_blob(root, 'attachments', data)
                        continue
            except (FileNotFoundError, PermissionError):
                pass
        issues.add(key + '/attachment/' + digest(encoded(part['UUID'] or num)))
    if ev.get('has_attachment') and not ev['attachments']:
        issues.add(key + '/attachment')
    if ev.get('has_recurrences') and not (ev['rules'] or ev.get('recurrence_set')):
        issues.add(key + '/recurrence')


def label(value):
    txt = html.escape(' '.join(str(value or '未命名').split()))
    return re.sub(r'([\\|\x60*_\[\]~])', r'\\\1', txt)


def index_text(catalog, events, records):
    rows = ['# Apple 日历', '', '按各日历的原始日程列出。重复日程列出原始条目，例外日期见详情。'
            '全天日程的结束日期不含当天。时间保留来源时区，浮动时间不换算。', '']
    by_cal = defaultdict(list)
    for key, ev in events.items():
        by_cal[ev['calendar']].append((ev['start'], key, ev))
    for ck, cal in sorted(catalog.items(), key=lambda pair: (pair[1]['title'] or '', pair[0])):
        rows.extend([f"## {label(cal['title'])} · {ck[:8]}（{len(by_cal[ck])} 条）", ''])
        if not by_cal[ck]:
            continue
        rows.extend(['| 开始 | 结束 | 日程 | 类型 |', '| --- | --- | --- | --- |'])
        for start, key, ev in sorted(by_cal[ck], reverse=True):
            flags = []
            if ev.get('all_day'):
                flags.append('全天')
            if ev['rules'] or ev.get('recurrence_set'):
                flags.append('重复')
            if ev.get('master'):
                flags.append('例外')
            link = 'records/' + records[key] + '.json'
            rows.append(f"| {start} | {ev['end']} | [{label(ev.get('summary'))}]({link}) | {'、'.join(flags) or '单次'} |")
        rows.append('')
    return ('\n'.join(rows) + '\n').encode()


def sync(source=SOURCE, root=DEST):
    if root.resolve() != root.absolute() or (root.exists() and root.stat().st_mode & 0o077):
        raise ValueError('unsafe archive directory')
    if not source.is_file() or not source.stat().st_size:
        raise FileNotFoundError('missing calendar database')
    root.mkdir(mode=0o700, exist_ok=True)
    with os.fdopen(os.open(root/'.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), 'r+') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        manifest = root / 'manifest.json'
        index = root / '目录.md'
        report = root / 'last-run.json'
        for name in ('manifest.json','目录.md','last-run.json','records','attachments','history'):
            if (root/name).is_symlink():
                raise ValueError('unsafe archive path')
        previous = manifest.read_bytes() if manifest.exists() else None
        if previous is None:
            if report.exists() or index.exists() or (root/'history').exists():
                raise ValueError('missing existing manifest')
            prior = {'version':1, 'events':{}, 'calendars':{}, 'issues':[]}
        else:
            prior = json.loads(previous)
            if prior['version'] != 1 or not prior['events'] or not prior['calendars']:
                raise ValueError('invalid manifest')
            if index.exists() and digest(index.read_bytes()) != prior['index_sha256']:
                raise ValueError('local index edited')
            for h in set(prior['events'].values()) | set(prior.get('unseen', {}).values()):
                check_blob(root, 'records', h)
            for h in prior['attachments']:
                check_blob(root, 'attachments', h)

        catalog, events = read_source(source)
        issues, blobs, records = set(), set(), {}
        for key, ev in events.items():
            save_attachments(root, source, ev, key, issues)
            blobs.update(x['sha256'] for x in ev['attachments'] if 'sha256' in x)
            records[key] = save_blob(root, 'records', encoded(ev))

        old = {**prior.get('unseen', {}), **prior['events']}
        old_calendars = {**prior.get('unseen_calendars', {}), **prior['calendars']}
        missing = old.keys() - records.keys()
        unseen_calendars = old_calendars.keys() - catalog.keys()
        issues.update(k + '/missing' for k in missing)
        issues.update(k + '/calendar' for k in unseen_calendars)
        created = len(records.keys() - old.keys())
        updated = sum(old[k] != records[k] for k in records.keys() & old.keys())
        directory = index_text(catalog, events, records)
        state = {'version':1, 'events':records, 'calendars':catalog, 'issues':sorted(issues),
                 'unseen':{k:old[k] for k in missing},
                 'unseen_calendars':{k:old_calendars[k] for k in unseen_calendars},
                 'attachments':sorted(blobs), 'index_sha256':digest(directory)}
        stats = dict(checked_at=dt.datetime.now(LOCAL).isoformat(timespec='seconds'),
                     calendars=len(catalog), found=len(events), created=created, updated=updated,
                     unchanged=len(records)-created-updated, missing=len(missing),
                     recurring=sum(bool(e['rules']) for e in events.values()),
                     attachments=len(blobs), pending_attachments=sum('/attachment' in x for x in issues),
                     new_issues=len(issues-set(prior['issues'])), pending=len(issues))
        if previous is not None and previous != encoded(state):
            save_blob(root, 'history', previous)
        if (manifest.read_bytes() if manifest.exists() else None) != previous:
            raise ValueError('concurrent manifest change')
        put(manifest, encoded(state))
        put(index, directory)
        if json.loads(manifest.read_text()) != state or digest(index.read_bytes()) != state['index_sha256']:
            raise ValueError('verification failed')
        put(report, encoded(stats))
        return stats


if __name__ == '__main__':
    os.umask(0o077)
    try:
        print(json.dumps(sync(), ensure_ascii=False))
    except Exception as error:
        print(json.dumps({'failed': type(error).__name__}))
        raise SystemExit(1)
