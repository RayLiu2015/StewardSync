import json
from pathlib import Path
import tempfile
import unittest

from sync_apple_notes import sync
import test_sync
from test_sync import blob


class AllFolders(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dest = self.root / 'journals/备忘录'
        self.database, self.db = test_sync.Tests.fixture(self)
        self.addCleanup(self.db.close)
        self.db.executescript("""
            INSERT INTO Z_PRIMARYKEY VALUES (2,'ICNote'),(3,'ICAccount'),(4,'ICAttachment');
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZACCOUNT8 INTEGER;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZFOLDERTYPE INTEGER;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZSMARTFOLDERQUERYJSON TEXT;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZTYPEUTI TEXT;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZMERGEABLEDATA1 BLOB;
            ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZURLSTRING TEXT;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZACCOUNT8=7 WHERE Z_ENT=1;
            INSERT INTO ZICCLOUDSYNCINGOBJECT(Z_PK,Z_ENT,ZIDENTIFIER) VALUES
              (7,3,'acct1'),(8,3,'acct2');
        """)

    def folder(self, pk, name, fid, parent=None, account=7, kind=0):
        self.db.execute("""INSERT INTO ZICCLOUDSYNCINGOBJECT
            (Z_PK,Z_ENT,ZIDENTIFIER,ZTITLE2,ZPARENT,ZACCOUNT8,ZFOLDERTYPE)
            VALUES (?,1,?,?,?,?,?)""", (pk, fid, name, parent, account, kind))

    def note(self, pk, folder, text='笔记'):
        self.db.execute('INSERT INTO ZICNOTEDATA VALUES(?,?)', (pk, blob(text)))
        self.db.execute("""INSERT INTO ZICCLOUDSYNCINGOBJECT
            (Z_PK,Z_ENT,ZIDENTIFIER,ZFOLDER,ZNOTEDATA,ZCREATIONDATE3)
            VALUES (?,2,?,?,?,800000001)""", (pk, f'00000000-0000-0000-0000-{pk:012d}', folder, pk))

    def run_sync(self):
        self.db.commit()
        return sync(self.database, self.root, self.dest)

    def index(self):
        return json.loads((self.dest / 'manifest.json').read_text())

    def test_legacy_adoption_default_nested_empty_accounts_and_trash(self):
        old = self.dest / '旧版备忘录'
        sync(self.database, self.root, old, '旧版备忘录')
        before = next(old.glob('*/*/笔记.md'))
        inode = before.stat().st_ino
        self.folder(11, '备忘录', 'DefaultFolder-CloudKit')
        self.folder(12, '备忘录', 'DefaultFolder-CloudKit', account=8)
        self.folder(13, '项目', 'sub', 11)
        self.folder(14, '空目录', 'empty', 13)
        self.folder(15, '最近删除', 'TrashFolder-CloudKit', kind=1)
        self.folder(16, '已删', 'deleted')
        self.db.execute('UPDATE ZICCLOUDSYNCINGOBJECT SET ZMARKEDFORDELETION=1 WHERE Z_PK=16')
        for pk in range(11, 17):
            if pk != 14:
                self.note(pk + 30, pk)
        result = self.run_sync()
        self.assertEqual([result[k] for k in ('folders','found','updated','unchanged','locked','new_issues')],
                         [5, 5, 3, 1, 1, 0])
        self.assertEqual(before.stat().st_ino, inode)
        self.assertTrue((self.dest / '备忘录/项目/空目录').is_dir())
        self.assertEqual(len({f['path'] for f in self.index()['folders'].values()}), 5)
        self.assertEqual(self.run_sync()['updated'], 0)
        self.assertFalse((self.dest / '.history').exists())
        with self.assertRaises(ValueError):
            sync(self.database, self.root, old, '旧版备忘录')

    def test_changes_move_and_removal_keep_original_path(self):
        self.folder(11, '另一个', 'other')
        self.run_sync()
        original = next(self.dest.glob('旧版备忘录/*/*/笔记.md'))
        self.db.execute('UPDATE ZICCLOUDSYNCINGOBJECT SET ZFOLDER=11 WHERE Z_PK=2')
        self.db.execute("UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE2='已改名' WHERE Z_PK=11")
        self.assertEqual(self.run_sync()['updated'], 1)
        self.assertIn('已改名', original.read_text())
        self.assertEqual(self.run_sync()['updated'], 0)
        self.assertEqual(len(list(self.dest.glob('*/????-??-??/*/笔记.md'))), 1)
        self.assertEqual(len(list((self.dest / '.history').rglob('笔记.md'))), 1)
        index = self.index()
        note = index['notes'][original.parent.name]
        self.assertEqual(index['folders'][note['folder']]['source_path'], ['已改名'])
        self.db.execute('UPDATE ZICCLOUDSYNCINGOBJECT SET ZMARKEDFORDELETION=1 WHERE Z_PK=2')
        self.run_sync()
        self.assertTrue(original.is_file())
        self.assertEqual(self.index()['notes'][original.parent.name]['status'], 'not_in_source')

    def test_embedded_and_missing_data(self):
        self.db.execute("UPDATE ZICNOTEDATA SET ZDATA=?", (blob('正文\ufffc'),))
        self.db.execute("""INSERT INTO ZICCLOUDSYNCINGOBJECT
            (Z_PK,Z_ENT,ZIDENTIFIER,ZNOTE,ZTYPEUTI,ZMERGEABLEDATA1)
            VALUES (9,4,'00000000-0000-0000-0000-000000000009',2,'com.apple.notes.table',?)""", (b'table',))
        self.assertEqual(self.run_sync()['attachments'], 1)
        copy = next(self.dest.rglob('ZMERGEABLEDATA1.bin'))
        self.assertEqual(copy.read_bytes(), b'table')
        self.db.execute('UPDATE ZICCLOUDSYNCINGOBJECT SET ZMERGEABLEDATA1=NULL WHERE Z_PK=9')
        self.assertEqual(self.run_sync()['new_issues'], 1)
        self.assertEqual(self.run_sync()['new_issues'], 0)
        self.assertEqual(copy.read_bytes(), b'table')

    def test_repeated_conflict_does_not_duplicate_history(self):
        self.run_sync()
        manual = next(self.dest.glob('旧版备忘录/*/*/笔记.md'))
        manual.write_text('本地版')
        self.db.execute('UPDATE ZICNOTEDATA SET ZDATA=?', (blob('新版本'),))
        self.assertEqual(self.run_sync()['new_issues'], 1)
        again = self.run_sync()
        self.assertEqual((again['new_issues'],again['updated'],again['conflicts']), (0,0,1))
        self.assertEqual(len(list((self.dest / '.history').rglob('笔记.md'))), 1)
        self.assertEqual(manual.read_text(), '本地版')

    def test_unsafe_and_cyclic_names_cannot_escape(self):
        self.folder(11, '../../other', 'unsafe')
        self.note(42, 11)
        self.assertEqual(self.run_sync()['updated'], 2)
        self.assertFalse((self.root / 'other').exists())
        before = (self.dest / 'manifest.json').read_bytes()
        self.db.execute('UPDATE ZICCLOUDSYNCINGOBJECT SET ZPARENT=11 WHERE Z_PK=11')
        with self.assertRaises(ValueError):
            self.run_sync()
        self.assertEqual(before, (self.dest / 'manifest.json').read_bytes())

    def test_empty_body_does_not_replace_previous_text(self):
        self.run_sync()
        original = next(self.dest.glob('旧版备忘录/*/*/原文.txt'))
        self.db.execute('UPDATE ZICNOTEDATA SET ZDATA=?', (blob(''),))
        self.assertEqual(self.run_sync()['new_issues'], 1)
        self.assertEqual(original.read_text(), '原文')
