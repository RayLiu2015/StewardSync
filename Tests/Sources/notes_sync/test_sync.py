import gzip
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from sync_apple_notes import decode_text, sync

def field(number, data):
    n=len(data); size=[]
    while n>127: size.append((n&127)|128); n>>=7
    return bytes([number*8+2]+size+[n])+data

def blob(text):
    return gzip.compress(field(2,field(3,field(2,text.encode()))))

class Tests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(); self.root=Path(self.temp.name)
    def tearDown(self): self.temp.cleanup()
    def test_decode_corruption(self):
        self.assertEqual(decode_text(blob('日记\n原文')),'日记\n原文')
        with self.assertRaises(ValueError): decode_text(blob('日记')[:-3])
        with self.assertRaises(ValueError): decode_text(b'\x12\xff')
    def fixture(self):
        database=self.root/'NoteStore.sqlite'; db=sqlite3.connect(database)
        db.executescript('''CREATE TABLE Z_PRIMARYKEY(Z_ENT INTEGER,Z_NAME TEXT);
        INSERT INTO Z_PRIMARYKEY VALUES(1,'ICFolder');
        CREATE TABLE ZICNOTEDATA(Z_PK INTEGER,ZDATA BLOB);
        CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK INTEGER,Z_ENT INTEGER,ZTITLE2 TEXT,ZMARKEDFORDELETION INTEGER,ZIDENTIFIER TEXT,ZPARENT INTEGER,ZFOLDER INTEGER,ZNOTEDATA INTEGER,ZISPASSWORDPROTECTED INTEGER,ZCREATIONDATE3 REAL,ZMODIFICATIONDATE1 REAL,ZTITLE1 TEXT,ZNOTE INTEGER,ZNOTE1 INTEGER,ZMEDIA INTEGER,ZACCOUNT7 INTEGER);
        INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZTITLE2,ZIDENTIFIER) VALUES(1,1,'旧版备忘录','00000000-0000-0000-0000-000000000001');
        INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZNOTEDATA,ZISPASSWORDPROTECTED,ZCREATIONDATE3,ZTITLE1) VALUES(2,2,'00000000-0000-0000-0000-000000000002',1,1,0,800000000,'日记');
        INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZISPASSWORDPROTECTED) VALUES(3,2,'00000000-0000-0000-0000-000000000003',1,1);''')
        db.execute('INSERT INTO ZICNOTEDATA VALUES(1,?)',(blob('原文'),)); db.commit(); return database,db
    def test_notes_locked_history_and_local_conflict(self):
        database,db=self.fixture(); dest=self.root/'archive'
        first=sync(database,self.root,dest,'旧版备忘录'); self.assertEqual((first['updated'],first['locked']),(1,1))
        self.assertEqual(sync(database,self.root,dest,'旧版备忘录')['unchanged'],1)
        markdown=next(dest.glob('*/*/笔记.md')); markdown.write_text('本地修改')
        db.execute('UPDATE ZICNOTEDATA SET ZDATA=?',(blob('新原文'),)); db.commit()
        self.assertEqual(sync(database,self.root,dest,'旧版备忘录')['conflicts'],1)
        self.assertEqual(markdown.read_text(),'本地修改')
        self.assertIn('新原文',(markdown.parent/'备忘录更新待核对.md').read_text())
        self.assertTrue((dest/'.history').is_dir())
        before=(dest/'manifest.json').read_bytes()
        with self.assertRaises(ValueError): sync(database,self.root,dest,'不存在')
        self.assertEqual((dest/'manifest.json').read_bytes(),before)
        db.close()

if __name__=='__main__': unittest.main()
