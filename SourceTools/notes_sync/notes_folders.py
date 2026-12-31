"""Apple Notes folder identities and local archive paths. Only reads the source DB."""
import hashlib
import json
from pathlib import Path
import re
import unicodedata
import urllib.parse

LEGACY = '旧版备忘录'


def local(root, relative):
    """Never follow archive links, including links back into a different note."""
    path = Path(relative)
    if path.is_absolute() or '..' in path.parts or not path.parts:
        raise ValueError('归档路径超出范围')
    target = root / path
    if target.resolve() != root.resolve() / path:
        raise ValueError('归档路径含符号链接')
    return target


def read_index(root, all_folders):
    version = 2 if all_folders else 1
    path = local(root, 'manifest.json')
    if path.exists():
        index = json.loads(path.read_text())
        if index.get('version') != version or not isinstance(index.get('notes'), dict):
            raise ValueError('同步模式与已有索引不符，未覆盖')
        return index
    index = {'version': version, 'notes': {}}
    if not all_folders:
        return index
    index['folders'] = {}
    legacy = local(root, LEGACY)
    # Adopt the old archive by stable IDs, never by the current folder name.
    if (legacy / 'manifest.json').exists():
        old = read_index(legacy, False)
        index['legacy_folder_id'] = old['folder_id']
        for key, entry in old['notes'].items():
            if 'path' in entry:
                entry['path'] = (Path(LEGACY) / entry['path']).as_posix()
                local(root, entry['path'])
            index['notes'][key] = entry
    elif legacy.exists() and any(legacy.iterdir()):
        raise ValueError('旧归档缺少索引，未重复导入')
    return index


def stable_key(account, folder):
    # System folders have non-UUID identifiers, repeated across accounts.
    return hashlib.sha256(json.dumps([account, folder]).encode()).hexdigest()


def name_key(path):
    return unicodedata.normalize('NFD', path).casefold()


def safe_name(title):
    label = re.sub(r'[/\\:\x00-\x1f\x7f]', '_', title).strip(' .')[:60] or '未命名'
    if re.fullmatch(r'\d{4}-\d{2}-\d{2}', label):
        label = '文件夹-' + label
    return label


def discover(db, root, index, folder_name):
    folders = {}
    for item in db.execute("""
            SELECT * FROM ZICCLOUDSYNCINGOBJECT
            WHERE Z_ENT=(SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME='ICFolder')
            AND COALESCE(ZMARKEDFORDELETION,0)=0 ORDER BY Z_PK"""):
        row = dict(item)
        if row.get('ZFOLDERTYPE') == 1 or (row['ZIDENTIFIER'] or '').startswith('TrashFolder-'):
            continue
        if row.get('ZSMARTFOLDERQUERYJSON') is not None:
            continue  # A saved search does not own additional notes.
        folders[row['Z_PK']] = row
    if not folders:
        raise ValueError('未找到可用备忘录文件夹，保留旧索引')
    if folder_name is not None:
        matches = [r for r in folders.values() if r['ZTITLE2'] == folder_name]
        if len(matches) != 1:
            raise ValueError('目标文件夹不存在或存在同名文件夹，保留旧归档')
        item = matches[0]
        if not item['ZIDENTIFIER'] or index.get('folder_id') not in (None, item['ZIDENTIFIER']):
            raise ValueError('文件夹身份改变，未混入其他内容')
        index['folder_id'] = item['ZIDENTIFIER']
        selected = {item['Z_PK']}
        while True:
            more = {pk for pk, row in folders.items() if row['ZPARENT'] in selected}
            if more <= selected:
                break
            selected.update(more)
        return {pk: {'path': '', 'source_path': [folder_name], 'key': item['ZIDENTIFIER']}
                for pk in selected}

    accounts = dict(db.execute("""
        SELECT Z_PK,ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT
        WHERE Z_ENT=(SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME='ICAccount')"""))
    stored = index['folders']
    used = {name_key(r['path']) for r in stored.values()}
    for r in stored.values():
        r['active'] = False
    result = {}
    old_id = index.get('legacy_folder_id')
    if old_id and sum(r['ZIDENTIFIER'] == old_id for r in folders.values()) > 1:
        raise ValueError('旧文件夹标识不唯一，未混入其他账户')

    def visit(pk, ancestors):
        if pk in result:
            return result[pk]
        if pk in ancestors:
            raise ValueError('备忘录文件夹层级循环，保留旧索引')
        row = folders[pk]
        parent_pk = row['ZPARENT']
        parent = visit(parent_pk, ancestors | {pk}) if parent_pk in folders else None
        account = accounts.get(row.get('ZACCOUNT8'))
        if row.get('ZACCOUNT8') and not account:
            raise ValueError('无法识别备忘录账户，保留旧索引')
        if parent and account != parent['account_id']:
            raise ValueError('文件夹父级属于其他账户')
        fid = row['ZIDENTIFIER']
        if not fid:
            raise ValueError('缺少文件夹稳定标识')
        key = stable_key(account, fid)
        title = row['ZTITLE2'] or '未命名'
        if key in stored:
            if stored[key]['active']:
                raise ValueError('同一账户内文件夹标识重复')
            relative = stored[key]['path']
        elif old_id and fid == old_id and name_key(LEGACY) not in used:
            relative = LEGACY
        else:
            base = Path(parent['path']) if parent else Path()
            leaf = safe_name(title)
            relative = (base / leaf).as_posix()
            if name_key(relative) in used or (root / relative).exists():
                relative = (base / (leaf + '-' + key[:12])).as_posix()
                if name_key(relative) in used or (root / relative).exists():
                    raise ValueError('归档目录已被占用，未覆盖')
        used.add(name_key(relative))
        result[pk] = stored[key] = {
            'key': key, 'id': fid, 'account_id': account, 'path': relative,
            'source_path': (parent['source_path'] if parent else []) + [title], 'active': True,
        }
        return result[pk]

    for pk in folders:
        visit(pk, set())
    return result


def catalog(root, index):
    """Follow the current source hierarchy while keeping existing links stable."""
    groups = {}
    for note in index['notes'].values():
        if note['status'] != 'not_in_source':
            groups.setdefault(note.get('folder'), []).append(note)
    lines = ['# Apple 备忘录', '', '按来源目录列出。此文件由同步工具生成，手工笔记请另存。']
    for folder in sorted(index['folders'].values(), key=lambda f: f['source_path']):
        if not folder['active']:
            continue
        notes = groups.get(folder['key'], [])
        title = ' / '.join(folder['source_path']).replace('\n', ' ')
        lines.extend(['', f"## {title}（{len(notes)}）", ''])
        for note in sorted(notes, key=lambda n: n.get('path', ''), reverse=True):
            if note['status'] == 'locked':
                lines.append('- 已锁定，待解锁')
                continue
            if not note.get('path'):
                lines.append('- 待下载或核对')
                continue
            target = local(root, note['path'])
            if not (target / 'metadata.json').is_file() or not (target / '笔记.md').is_file():
                lines.append('- 待核对本地文件')
                continue
            label = note.get('title') or '查看笔记'
            label = re.sub(r'[\[\]<>\\\r\n]', ' ', label)
            link = urllib.parse.quote(note['path'] + '/笔记.md', safe='/')
            suffix = '' if note['status'] == 'synced' else '（待核对）'
            lines.append(f'- [{label}]({link}){suffix}')
    return ('\n'.join(lines) + '\n').encode()
