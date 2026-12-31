"""Synthetic fixtures only. No access to the user's calendars."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import sync_calendar as cal


class CalendarTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name).resolve()
        self.source = base / 'Calendar.sqlitedb'
        self.root = base / 'archive'
        self.source.write_bytes(b'synthetic source')
        self.calendars = {'c': {'title': '测试'}, 'd': {'title':'测试'}}
        self.events = {'a': dict(calendar='c', start='2001-01-01', end='2001-01-02',
                                 summary='A | [x](https://test.invalid/)', all_day=1,
                                 rules=[{'frequency':1}], exceptions=[{'date':0}], attachments=[]),
                       'b': dict(calendar='d', start='2001-01-01', end='2001-01-02',
                                 summary='B', rules=[], attachments=[])}

    def sync(self):
        data = json.loads(json.dumps((self.calendars, self.events)))
        with patch.object(cal, 'read_source', return_value=data):
            return cal.sync(self.source, self.root)

    def manifest(self):
        return json.loads((self.root / 'manifest.json').read_text())

    def test_incremental_history(self):
        self.assertEqual(self.sync()['created'], 2)
        before = self.manifest()
        self.assertEqual(self.sync()['unchanged'], 2)
        self.assertFalse((self.root/'history').exists())
        self.events['a']['start'] = '2001-01-02'
        del self.events['b']
        report = self.sync()
        self.assertEqual((report['updated'],report['missing'],report['new_issues']), (1,1,1))
        self.assertEqual(self.sync()['new_issues'], 0)
        self.assertEqual(json.loads(next((self.root/'history').glob('*.json')).read_text()), before)
        for h in before['events'].values():
            cal.check_blob(self.root,'records',h)
        self.assertEqual(len(list((self.root/'records').glob('*.json'))), 3)
        self.assertNotIn('[x](https:', (self.root/'目录.md').read_text())

    def test_attachment_retry_and_scope(self):
        folder = self.source.parent/'Attachments'
        folder.mkdir()
        f = folder/'local'
        self.events['a']['attachments'] = [dict(local_path=str(f), file_size=3, UUID='T')]
        self.assertEqual(self.sync()['pending_attachments'], 1)
        self.assertEqual(self.sync()['new_issues'], 0)
        f.write_bytes(b'123')
        self.assertEqual(self.sync()['attachments'], 1)
        self.assertEqual(self.sync()['updated'], 0)
        self.assertEqual(next((self.root/'attachments').iterdir()).read_bytes(), b'123')
        f.unlink()
        f.symlink_to(self.source)
        self.events['a']['attachments'][0]['file_size'] = self.source.stat().st_size
        self.assertEqual(self.sync()['pending_attachments'], 1)

    def test_missing_source_no_archive(self):
        self.source.unlink()
        with self.assertRaises(FileNotFoundError):
            cal.sync(self.source, self.root)
        self.assertFalse(self.root.exists())

    def test_local_conflict(self):
        self.sync()
        old = self.manifest()
        f = cal.object_path(self.root, 'records', old['events']['a'])
        f.write_bytes(b'local')
        with self.assertRaises(ValueError):
            self.sync()
        self.assertEqual(f.read_bytes(), b'local')
        self.assertEqual(old, self.manifest())

    def test_unsafe_destination(self):
        self.root.symlink_to(self.source.parent, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.sync()

    def test_time(self):
        self.assertEqual(cal.stamp(0, 'Asia/Taipei', 0), '2001-01-01T08:00:00+08:00')
        self.assertEqual(cal.stamp(0, '_float', 1), '2001-01-01')
        self.assertEqual(cal.stamp(3600, '_float', 0), '2001-01-01T01:00:00')
        self.assertEqual(cal.stamp(0, 'Unknown/Zone', 0), '2001-01-01T00:00:00+00:00')
