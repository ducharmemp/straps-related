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
        result = semantic.search(db, '1', files, encode, 'needle')
        check(result['hits'][0] == {'path': 'a.lua', 'line': 21})
        check(len(result['hits']) == 2)
    (root / 'a.lua').write_text('other')
    files, _ = semantic.sources(root)
    with db:
        result = semantic.search(db, '1', files, encode, 'needle')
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
print(count)
