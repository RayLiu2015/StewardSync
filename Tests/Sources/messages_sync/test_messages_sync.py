import base64
import datetime as dt
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from sync_messages import sync, EPOCH, TZ, timestamp, file_hash

def apple_date(day):
    return int((dt.datetime.fromisoformat(day+'T10:00:00').replace(tzinfo=TZ)-EPOCH).total_seconds())*10**9

class Tests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.root=Path(self.temp.name)
        self.source=self.root/'Messages';self.source.mkdir()
        self.archive=self.root/'archive';self.database=self.source/'chat.db'
        self.db=sqlite3.connect(self.database)
        self.db.executescript('''
        CREATE TABLE message(guid TEXT,text TEXT,attributedBody BLOB,service TEXT,date INTEGER,is_from_me INTEGER,handle_id INTEGER,reply_to_guid TEXT,is_empty INTEGER,item_type INTEGER,is_system_message INTEGER,date_retracted INTEGER);
        CREATE TABLE handle(id TEXT,service TEXT);
        CREATE TABLE chat(guid TEXT,display_name TEXT);
        CREATE TABLE chat_message_join(chat_id INTEGER,message_id INTEGER);
        CREATE TABLE chat_handle_join(chat_id INTEGER,handle_id INTEGER);
        CREATE TABLE attachment(guid TEXT,filename TEXT,transfer_name TEXT,mime_type TEXT,total_bytes INTEGER);
        CREATE TABLE message_attachment_join(message_id INTEGER,attachment_id INTEGER);
        INSERT INTO handle VALUES('fixture-participant','iMessage');
        INSERT INTO chat VALUES('fixture-chat','测试会话');
        INSERT INTO chat_handle_join VALUES(1,1);
        ''')
    def tearDown(self):self.db.close();self.temp.cleanup()
    def message(self,guid='message-1',body='测试正文',service='SMS',day='2026-01-02',blob=b'\x00\xff\x80'):
        cursor=self.db.execute('INSERT INTO message(guid,text,attributedBody,service,date,is_from_me,handle_id) VALUES(?,?,?,?,?,0,1)',(guid,body,blob,service,apple_date(day)))
        self.db.execute('INSERT INTO chat_message_join VALUES(1,?)',(cursor.lastrowid,));self.db.commit();return cursor.lastrowid
    def run_sync(self):return sync(self.database,self.source,self.archive,'2026-01-02')
    def original(self):return next(self.archive.glob('????-??-??/*/原始记录.json'))
    def test_roundtrip_metadata_and_no_duplicates(self):
        self.message()
        source_hash=file_hash(self.database)
        first=self.run_sync();self.assertEqual(first['created'],1)
        raw=json.loads(self.original().read_text())
        self.assertEqual(base64.b64decode(raw['message']['attributedBody']['base64']),b'\x00\xff\x80')
        self.assertEqual(raw['chats'][0]['guid'],'fixture-chat')
        self.assertEqual(raw['participants'][0]['id'],'fixture-participant')
        self.assertEqual(self.run_sync()['unchanged'],1)
        self.assertEqual(len(list(self.archive.glob('????-??-??/*/正文.txt'))),1)
        self.assertEqual(file_hash(self.database),source_hash)
    def test_edits_keep_history_and_raw_original(self):
        self.message();self.run_sync()
        self.db.execute("UPDATE message SET text='修改后',reply_to_guid='prior-message'");self.db.commit()
        self.assertEqual(self.run_sync()['updated'],1)
        self.assertEqual((self.original().parent/'正文.txt').read_text(),'修改后')
        historic=list((self.archive/'.history').glob('*/*/正文.txt'))
        self.assertEqual(historic[0].read_text(),'测试正文')
        self.assertEqual(json.loads(self.original().read_text())['message']['reply_to_guid'],'prior-message')
    def test_missing_attachment_recovery_and_file_hash(self):
        mid=self.message()
        attachment=self.source/'Attachments/a.png'
        self.db.execute('INSERT INTO attachment VALUES(?,?,?,?,?)',('asset-1',str(attachment),'a.png','image/png',5))
        self.db.execute('INSERT INTO message_attachment_join VALUES(?,1)',(mid,));self.db.commit()
        self.assertEqual(self.run_sync()['pending'],1)
        self.assertEqual(self.run_sync()['new_issues'],0)
        attachment.parent.mkdir();attachment.write_bytes(b'image')
        recovered=self.run_sync();self.assertEqual(recovered['pending'],0);self.assertEqual(recovered['updated'],1)
        meta=json.loads((self.original().parent/'message.json').read_text())
        stored=self.archive/meta['attachments'][0]['archive_path']
        self.assertEqual(stored.read_bytes(),b'image')
        self.assertEqual(file_hash(stored),meta['attachments'][0]['sha256'])
        attachment.unlink()
        self.assertEqual(self.run_sync()['pending'],1)
        self.assertEqual(stored.read_bytes(),b'image')
    def test_local_edit_preserved_in_conflict(self):
        self.message();self.run_sync();body=self.original().parent/'正文.txt';body.write_text('本地修改')
        self.db.execute("UPDATE message SET text='来源修改'");self.db.commit()
        self.assertEqual(self.run_sync()['conflicts'],1)
        self.assertEqual(body.read_text(),'本地修改')
        incoming=list((body.parent/'待核对').glob('*/正文.txt'))
        self.assertEqual(incoming[0].read_text(),'来源修改')
    def test_late_arrival_and_deleted_source_retained(self):
        self.message(day='2026-01-03');self.run_sync()
        self.message(guid='late',service='RCS',day='2026-01-02')
        self.assertEqual(self.run_sync()['created'],1)
        self.db.execute('DELETE FROM message');self.db.commit()
        self.assertEqual(self.run_sync()['found'],0)
        self.assertEqual(len(list(self.archive.glob('????-??-??/*/正文.txt'))),2)
    def test_body_without_text_is_pending_and_binary_preserved(self):
        self.message(body=None,service='iMessage')
        self.assertEqual(self.run_sync()['pending'],1)
        self.assertEqual(self.run_sync()['new_issues'],0)
        self.assertFalse((self.original().parent/'正文.txt').exists())
        self.assertEqual(base64.b64decode(json.loads(self.original().read_text())['message']['attributedBody']['base64']),b'\x00\xff\x80')
    def test_scope_and_path_guards(self):
        self.message();self.run_sync();before=(self.archive/'manifest.json').read_bytes()
        with self.assertRaises(ValueError):sync(self.database,self.source,self.archive,'2026-01-01')
        self.assertEqual((self.archive/'manifest.json').read_bytes(),before)
        mid=self.db.execute('SELECT ROWID FROM message').fetchone()[0]
        self.db.execute('INSERT INTO attachment VALUES(?,?,?,?,?)',('escape',str(self.database.parent.parent/'outside'),'outside','text/plain',1))
        self.db.execute('INSERT INTO message_attachment_join VALUES(?,1)',(mid,));self.db.commit()
        self.assertEqual(self.run_sync()['pending'],1)
        self.assertFalse((self.archive/'attachments').exists())
    def test_epoch_units(self):
        self.assertEqual(timestamp(apple_date('2026-01-02')).date(),dt.date(2026,1,2))
        self.assertEqual(timestamp(apple_date('2026-01-02')//10**9).date(),dt.date(2026,1,2))

if __name__=='__main__':unittest.main()
