import os
import sqlite3
import tempfile
from pathlib import Path
import numpy as np
import semantic

count = 0


def check(value):
    global count
    count += 1
    if os.getenv('INVERT') == str(count):
        assert not value, f'inverted {count}'
    else:
        assert value, count


def encode(text):
    match = 'needle' in text
    return np.array([match, not match], dtype='<f4').tobytes()


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory).resolve()
    (root / 'a.lua').write_text('a\n' * 20 + 'needle')
    (root / 'b.lua').write_text('b')
    (root / 'link.lua').symlink_to(root / 'a.lua')
    (root / '.ignore').write_text('private.lua\n')
    (root / 'private.lua').write_text('private')
    (root / 'binary.lua').write_bytes(b'\0')
    files, skipped = semantic.sources(root)
    check(set(files) == {'a.lua', 'b.lua'})
    check(skipped == 1)
    db = sqlite3.connect(root / 'db')
    with db:
        check(semantic.update(db, '1', files, encode)['recomputed'] == 2)
    db.close()
    db = sqlite3.connect(root / 'db')
    with db:
        check(semantic.update(db, '1', files, None)['recomputed'] == 0)
    with db:
        result = semantic.search(db, '1', files, encode('needle'))
        check(result['hits'][0] == {'path': 'a.lua', 'line': 21})
        check(len(result['hits']) == 2)
    (root / 'a.lua').write_text('other')
    files, _ = semantic.sources(root)
    with db:
        result = semantic.search(db, '1', files, encode('needle'))
        check(result['stale'] == 1)
        check(result['hits'] == [{'path': 'b.lua', 'line': 1}])
    with db:
        check(semantic.update(db, '1', files, encode)['recomputed'] == 1)
    with db:
        check(semantic.update(db, '2', files, encode)['recomputed'] == 2)
    with db:
        semantic.update(db, '2', {}, encode)
        check(db.execute('SELECT count(*) FROM chunks').fetchone()[0] == 0)
    db.close()
    db = sqlite3.connect(root / 'auto', timeout=0)
    check(semantic.refresh(db, root, '1', encode, 'needle')['recomputed'] == 2)
    check(semantic.refresh(db, root, '1', encode, 'needle')['recomputed'] == 0)
    (root / 'a.lua').write_text('needle')
    (root / 'b.lua').unlink()
    def cancel(text):
        raise InterruptedError()
    try:
        semantic.refresh(db, root, '1', cancel)
    except InterruptedError:
        pass
    check(db.execute('SELECT count(*) FROM chunks').fetchone()[0] == 2)
    other = sqlite3.connect(root / 'auto')
    with other:
        other.execute('BEGIN IMMEDIATE')
        busy = False
        try:
            semantic.refresh(db, root, '1', encode, 'needle')
        except sqlite3.OperationalError as error:
            busy = error.sqlite_errorcode == sqlite3.SQLITE_BUSY
        check(busy)
    other.close()
    result = semantic.refresh(db, root, '1', encode, 'needle')
    check(result['recomputed'] == 1)
    check(result['hits'] == [{'path': 'a.lua', 'line': 1}])
    check(db.execute('SELECT DISTINCT path FROM chunks').fetchall() == [('a.lua',)])
    (root / 'a.lua').write_text('old')
    def save_during_index(text):
        if text == 'old':
            (root / 'a.lua').write_text('saved during indexing')
        return encode(text)
    result = semantic.refresh(db, root, '1', save_during_index, 'needle')
    check(result['hits'] == [])
    check(result['stale'] == 1)
    def save_during_query(text):
        if text.startswith('Represent this query'):
            (root / 'a.lua').write_text('saved during query')
        return encode(text)
    result = semantic.refresh(db, root, '1', save_during_query, 'needle')
    check(result['hits'] == [])
    db.close()

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory).resolve()
    (root / 'src').mkdir()
    (root / 'src' / 'main.rs').write_text('fn main() {}')
    (root / 'tool.py').write_text('needle = 1')
    (root / 'Makefile').write_text('all:\n')
    (root / 'init.lua').write_text('return {}')
    (root / 'logo.png').write_bytes(b'\x89PNG\r\n\x1a\n\0')
    files, skipped = semantic.sources(root)
    check(set(files) == {'src/main.rs', 'tool.py', 'Makefile', 'init.lua'})
    check(skipped == 1)
    db = sqlite3.connect(root / 'index', timeout=0)
    result = semantic.refresh(db, root, '1', encode, 'needle')
    check(result['recomputed'] == 4)
    check(result['hits'][0] == {'path': 'tool.py', 'line': 1})
    db.close()
print(count)
