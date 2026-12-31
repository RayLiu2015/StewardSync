#!/usr/bin/env python3
"""Read-only incremental archive of SMS, RCS and iMessage already on this Mac.
No network, sending, deletion, cloud download or contact lookup is performed.
"""
import argparse
import base64
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import tempfile
from zoneinfo import ZoneInfo

ARCHIVE = Path.home() / "Library/Application Support/StewardSyncOpen/Workspace/Archive"

EPOCH = dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc)
TZ = ZoneInfo('Asia/Taipei')
SERVICES = ['SMS', 'RCS', 'iMessage']

def encode(value):
    if isinstance(value, bytes): return {'$type':'bytes', 'base64':base64.b64encode(value).decode('ascii')}
    raise TypeError('Unsupported source value')

def packed(value):
    return (json.dumps(value, default=encode, ensure_ascii=False, sort_keys=True, indent=2, allow_nan=False)+'\n').encode()

def digest(data): return hashlib.sha256(data).hexdigest()

def file_hash(path):
    h=hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda:source.read(1024*1024),b''): h.update(chunk)
    return h.hexdigest()

def atomic(path, data):
    path.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
    fd,temp=tempfile.mkstemp(prefix='.sync-',dir=path.parent)
    try:
        with os.fdopen(fd,'wb') as out: out.write(data);out.flush();os.fsync(out.fileno())
        os.replace(temp,path)
    finally:
        if os.path.exists(temp):os.unlink(temp)

def safe_path(root, relative):
    path=root/relative
    if not path.resolve().is_relative_to(root.resolve()):raise ValueError('归档路径超出范围')
    return path

def timestamp(raw):
    if raw is None or int(raw)<=0:raise ValueError('缺少有效消息日期')
    raw=int(raw)
    micros=raw//1000 if raw>=10**12 else raw*10**6
    return (EPOCH+dt.timedelta(microseconds=micros)).astimezone(TZ)

def rows(db, sql, args=()):return [dict(r) for r in db.execute(sql,args)]

def copy_attachment(root, source_root, row):
    value=row.get('filename')
    if not value:raise ValueError('附件尚未下载到 Mac')
    source=Path(value).expanduser().resolve()
    if not source.is_relative_to(source_root.resolve()):raise ValueError('附件路径超出信息目录，保留待核对')
    if not source.is_file():raise ValueError('附件尚未下载到 Mac')
    before=source.stat()
    folder=root/'attachments';folder.mkdir(parents=True,exist_ok=True,mode=0o700)
    fd,temp=tempfile.mkstemp(prefix='.copy-',dir=folder)
    h=hashlib.sha256()
    try:
        with os.fdopen(fd,'wb') as out,source.open('rb') as src:
            for chunk in iter(lambda:src.read(1024*1024),b''):out.write(chunk);h.update(chunk)
            out.flush();os.fsync(out.fileno())
        after=source.stat()
        if (before.st_size,before.st_mtime_ns)!=(after.st_size,after.st_mtime_ns):raise ValueError('附件正在变化，稍后重试')
        expected=row.get('total_bytes')
        if expected and after.st_size!=expected:raise ValueError('附件大小与来源元数据不符')
        sha=h.hexdigest()
        relative=f'attachments/{sha[:2]}/{sha}/{source.name}'
        target=safe_path(root,relative)
        if target.exists():
            if file_hash(target)!=sha:raise ValueError('已归档附件校验失败，保留双方待核对')
        else:
            target.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
            os.replace(temp,target)
        if file_hash(target)!=sha:raise ValueError('附件回读校验失败')
        return {'archive_path':relative,'sha256':sha,'size':after.st_size,'status':'archived'}
    finally:
        if os.path.exists(temp):os.unlink(temp)

def sync(database, source_root, destination, since=None, services=None):
    destination.mkdir(parents=True,exist_ok=True,mode=0o700)
    with (destination/'.sync.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        return sync_locked(database,source_root,destination,since,services)

def sync_locked(database, source_root, destination, since, services):
    manifest_path=destination/'manifest.json'
    state=json.loads(manifest_path.read_text()) if manifest_path.exists() else {'version':1,'messages':{}}
    if state.get('version')!=1:raise ValueError('不支持的同步索引，未覆盖')
    since=since or state.get('since') or dt.datetime.now(TZ).date().isoformat()
    dt.date.fromisoformat(since)
    services=services or state.get('services') or SERVICES
    if state.get('since',since)!=since or state.get('services',services)!=services:raise ValueError('归档范围改变，需单独核对索引')
    source_uri=database.resolve().as_uri()
    if state.get('source_database',source_uri)!=source_uri:raise ValueError('消息来源改变，未混入其他数据库')
    state.update(since=since,services=services,source_database=source_uri)
    db=sqlite3.connect(source_uri+'?mode=ro',uri=True);db.row_factory=sqlite3.Row
    db.execute('PRAGMA query_only=ON');db.execute('BEGIN')
    summary={'found':0,'created':0,'updated':0,'unchanged':0,'attachments':0,'pending':0,'conflicts':0,'new_issues':0,'errors':[]}
    seen=set()
    try:
        required={'message','handle','chat','attachment','chat_message_join','chat_handle_join','message_attachment_join'}
        tables={r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if not required<=tables:raise ValueError('信息数据库结构不完整，保留已有归档')
        start=dt.datetime.combine(dt.date.fromisoformat(since),dt.time(),TZ)
        seconds=int((start-EPOCH).total_seconds())
        marks=','.join('?' for _ in services)
        messages=rows(db,f'SELECT ROWID AS _rowid,* FROM message WHERE service IN ({marks}) AND (date>=? OR (date>=? AND date<1000000000000)) ORDER BY date,ROWID',tuple(services)+(seconds*10**9,seconds))
        for message in messages:
            if timestamp(message['date'])>dt.datetime.now(TZ):continue # Leave scheduled future messages for their date.
            summary['found']+=1
            guid=message.get('guid')
            if not guid:summary['errors'].append({'rowid':message['_rowid'],'reason':'消息缺少稳定标识'});continue
            key=digest(guid.encode());seen.add(key);previous=state['messages'].get(key,{})
            try:
                date=timestamp(message['date'])
                chat_links=rows(db,'SELECT ROWID AS _rowid,* FROM chat_message_join WHERE message_id=? ORDER BY ROWID',(message['_rowid'],))
                chats=[];participants=[];chat_handle_links=[]
                for link in chat_links:
                    chats+=rows(db,'SELECT ROWID AS _rowid,* FROM chat WHERE ROWID=?',(link['chat_id'],))
                    links=rows(db,'SELECT ROWID AS _rowid,* FROM chat_handle_join WHERE chat_id=? ORDER BY ROWID',(link['chat_id'],))
                    chat_handle_links+=links
                    for item in links:participants+=rows(db,'SELECT ROWID AS _rowid,* FROM handle WHERE ROWID=?',(item['handle_id'],))
                sender=rows(db,'SELECT ROWID AS _rowid,* FROM handle WHERE ROWID=?',(message.get('handle_id'),))
                attachment_links=rows(db,'SELECT ROWID AS _rowid,* FROM message_attachment_join WHERE message_id=? ORDER BY ROWID',(message['_rowid'],))
                attachments=[];raw_attachments=[];issues=[]
                for link in attachment_links:
                    found=rows(db,'SELECT ROWID AS _rowid,* FROM attachment WHERE ROWID=?',(link['attachment_id'],))
                    if not found:
                        issues.append('附件关联记录缺失');continue
                    a=found[0];raw_attachments.append(a)
                    entry={'source_id':a.get('guid'),'filename':a.get('transfer_name'),'mime_type':a.get('mime_type')}
                    try:entry.update(copy_attachment(destination,source_root,a));summary['attachments']+=1
                    except (ValueError,OSError) as error:entry.update(status='pending',reason=str(error));issues.append(str(error))
                    attachments.append(entry)
                body=message.get('text')
                if body is None and message.get('attributedBody'):
                    body_status='raw_attributed_body_only';issues.append('已保留原始富文本二进制，正文尚待解码')
                elif body is None and not (attachments or message.get('is_empty') or message.get('item_type') or message.get('is_system_message') or message.get('date_retracted')):
                    body_status='missing';issues.append('正文尚未取得')
                else:body_status='text' if body is not None else 'no_text'
                raw={'message':message,'sender':sender,'chats':chats,'participants':participants,'chat_message_join':chat_links,
                     'chat_handle_join':chat_handle_links,'attachments':raw_attachments,'message_attachment_join':attachment_links}
                metadata={'guid':guid,'date':date.isoformat(),'service':message['service'],'direction':'outgoing' if message.get('is_from_me') else 'incoming',
                          'source':'Apple Messages on this Mac','body_status':body_status,'attachments':attachments,
                          'status':'pending' if issues else 'archived','issues':issues,
                          'relationships':'See 原始记录.json for chat, participant, reply, reaction, edit and retraction identifiers.'}
                files={'message.json':packed(metadata),'原始记录.json':packed(raw)}
                if body is not None:files['正文.txt']=body.encode()
                fingerprint=digest(packed({name:digest(data) for name,data in files.items()}))
                relative=previous.get('path',f'{date.date().isoformat()}/{key}')
                target=safe_path(destination,relative)
                managed=previous.get('files',{})
                conflict=target.exists() and not managed
                conflict=conflict or any(safe_path(target,p).exists() and file_hash(safe_path(target,p))!=sha for p,sha in managed.items())
                intact=all(safe_path(target,p).exists() and file_hash(safe_path(target,p))==digest(data) for p,data in files.items())
                status='conflict' if conflict else metadata['status']
                if conflict:
                    # Preserve local edits; write each source revision beside the original archive.
                    pending=target/'待核对'/fingerprint
                    for name,data in files.items():
                        p=pending/name
                        if p.exists() and p.read_bytes()!=data:raise ValueError('待核对来源版本被修改，未覆盖')
                        if not p.exists():atomic(p,data)
                    summary['conflicts']+=1
                elif previous.get('fingerprint')==fingerprint and intact:
                    summary['unchanged']+=1
                else:
                    if target.exists():
                        history=destination/'.history'/key/dt.datetime.now(TZ).strftime('%Y%m%d-%H%M%S-%f')
                        shutil.copytree(target,history)
                    for name,data in files.items():atomic(target/name,data)
                    for name,data in files.items():
                        if (target/name).read_bytes()!=data:raise ValueError('归档正文回读校验失败')
                    summary['updated' if previous else 'created']+=1
                if issues:summary['pending']+=1
                if status!='archived' and (previous.get('status')!=status or previous.get('fingerprint')!=fingerprint):summary['new_issues']+=1
                state['messages'][key]={'path':relative,'guid':guid,'status':status,'fingerprint':fingerprint,
                    'files':managed if conflict else {**managed,**{n:digest(b) for n,b in files.items()}}}
            except Exception as error:
                summary['errors'].append({'id':key,'reason':str(error)})
        for key,value in state['messages'].items():
            if key not in seen:value['source_presence']='not_seen_this_run' # Never delete archived messages.
            else:value['source_presence']='present'
        state['last_run']=dt.datetime.now(TZ).isoformat()
        atomic(manifest_path,packed(state));atomic(destination/'last-run.json',packed(summary))
        return summary
    finally:db.close()

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-root',type=Path,default=Path.home()/'Library/Messages')
    parser.add_argument('--destination',type=Path,default=ARCHIVE/'messages')
    parser.add_argument('--since',help='First authorized calendar day; persisted in manifest')
    args=parser.parse_args()
    result=sync(args.source_root/'chat.db',args.source_root,args.destination,args.since)
    print(json.dumps({k:v for k,v in result.items() if k!='errors'},ensure_ascii=False))
    if result['errors']:print('部分记录待处理，详见本地 last-run.json；已有归档未删除。')
    return 1 if result['errors'] or result['pending'] or result['conflicts'] else 0

if __name__=='__main__':
    try:raise SystemExit(main())
    except Exception as error:
        print('短信归档未完成：'+type(error).__name__+'；保留已有归档。')
        raise SystemExit(1)
