import contextlib
import fcntl
import json
import os
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path
import numpy as np
import semantic

count = 0
FAKE = '''
import os, sys, time
import numpy as np
import semantic
def encoder(model, tokenizer, threads):
    assert threads == {'index': 2, 'search': 6}[sys.argv[1]] and 'UNUSED' not in os.environ
    def encode(text):
        if 'slow' in text:
            open(os.environ['STARTED'], 'w').close()
            time.sleep(float(os.environ.get('SLOW', '30')))
        match = 'needle' in text
        return np.array([match, not match], dtype='<f4').tobytes()
    return encode
semantic.encoder = encoder
semantic.run(sys.argv[1:])
'''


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


def refuse(text):
    raise AssertionError('encoded ' + text)


def database(path):
    return contextlib.closing(semantic.connect(path, 'rwc', 0))


def stored(path):
    with database(path) as db:
        return dict(db.execute('SELECT path, hash FROM chunks WHERE line=1'))


def touch(path, text, age):
    path.write_text(text)
    os.utime(path, (1000 - age, 1000 - age))


def refused(root):
    try:
        semantic.scan(root)
    except ValueError as error:
        return str(error)


def wait_for(condition):
    deadline = time.monotonic() + 20
    while not condition():
        assert time.monotonic() < deadline, 'timed out'
        time.sleep(0.02)


@contextlib.contextmanager
def project():
    with tempfile.TemporaryDirectory() as directory:
        base = Path(directory).resolve()
        (base / 'project').mkdir()
        yield base, base / 'project'


with project() as (base, root):
    path = base / 'index.sqlite3'
    source = root / 'worker.lua'
    source.write_text('init\n' * 20 + 'cancel_worker_job')
    with database(path) as db:
        semantic.index(db, root, '1', encode)
    def line(query):
        return semantic.search(path, root, '1', encode, query)['hits'][0]['line']
    check(line('cancel worker') == 21)
    check(line('absent') == 1)
    with database(path) as db:
        db.execute('UPDATE chunks SET vector=? WHERE line=21', (np.array([0, .91], dtype='<f4').tobytes(),))
    check(line('cancel worker') == 21)
    with database(path) as db:
        db.execute('UPDATE chunks SET vector=? WHERE line=21', (np.array([0, .85], dtype='<f4').tobytes(),))
    check(line('cancel worker job') == 1)
    scores = [(1.0, 1), (.98, 21)]
    check(semantic.terms('How does CANCEL_worker cancel it?') == {'cancel', 'worker'})
    check(semantic.rerank(root, source.name, semantic.load(root, source.name)['hash'], [(1, 1), (.93, 21)], {'cancel'}) == 1)
    sha = semantic.load(root, source.name)['hash']
    source.write_text('cancel_worker_job\n' * 20 + 'cancel_worker')
    current = semantic.load(root, source.name)['hash']
    check(semantic.rerank(root, source.name, current, [(.95, 1), (1, 21)], {'cancel', 'worker', 'job'}) == 21)
    source.write_text('init\n' * 20 + 'cancel_worker changed')
    check(semantic.rerank(root, source.name, sha, scores, {'cancel', 'worker'}) == 1)
    source.unlink()
    check(semantic.rerank(root, source.name, sha, scores, {'cancel', 'worker'}) == 1)


with project() as (base, root):
    def scored(text):
        score = 1 if text.startswith('Represent') else float(text.splitlines()[0])
        return np.array([score, np.sqrt(1 - score**2)], dtype='<f4').tobytes()

    path = base / 'index.sqlite3'
    (root / 'pkg/tests').mkdir(parents=True)
    test = root / 'pkg/tests/cache_test.py'
    test.write_text('.44')
    (root / 'pkg/cache.py').write_text('.20\n' * 20 + '.37')
    (root / 'cache.py').write_text('.39')
    (root / 'pkg/tests/weak_test.py').write_text('.90')
    (root / 'pkg/weak.py').write_text('.33')
    for i, score in enumerate(['.46', '.42', '.41', '.40']):
        (root / f'other{i}.py').write_text(score)
    with database(path) as db:
        semantic.index(db, root, '1', scored)
    hits = semantic.search(path, root, '1', scored, 'stale results')['hits']
    check({'path': 'pkg/cache.py', 'line': 21} in hits)
    check(len(hits) == 5)
    check(hits[3]['path'] == 'other1.py')
    check('pkg/weak.py' not in {hit['path'] for hit in hits})
    check('cache.py' not in {hit['path'] for hit in hits})
    test.write_text('.51')
    hits = semantic.search(path, root, '1', scored, 'stale results')['hits']
    check('pkg/cache.py' not in {hit['path'] for hit in hits})


with project() as (base, root):
    (root / 'a.lua').write_text('a\n' * 20 + 'needle')
    (root / 'b.lua').write_text('b')
    (root / 'link.lua').symlink_to(root / 'a.lua')
    (root / '.ignore').write_text('private.lua\n')
    (root / 'private.lua').write_text('private')
    (root / 'binary.lua').write_bytes(b'\0')
    path = base / 'index.sqlite3'
    found = semantic.scan(root)
    check(set(found.files) == {'a.lua', 'b.lua'})
    check(found.skipped == 1)
    check(semantic.search(path, root, '1', refuse, 'needle') == {'hits': [], 'indexed': 0, 'pending': 2, 'skipped': 1})
    path.touch()
    check(semantic.search(path, root, '1', encode, 'needle')['pending'] == 2)
    with database(path) as db:
        check(semantic.index(db, root, '1', encode) == {'indexed': 2, 'recomputed': 2, 'skipped': 1})
        check(semantic.index(db, root, '1', refuse)['recomputed'] == 0)
    result = semantic.search(path, root, '1', encode, 'needle')
    check(result['hits'][0] == {'path': 'a.lua', 'line': 21})
    check(len(result['hits']) == 2)
    check((result['indexed'], result['pending']) == (2, 0))
    changed = semantic.search(path, root, '2', encode, 'needle')
    check((changed['hits'], changed['pending']) == ([], 2))
    (root / 'a.lua').write_text('other')
    result = semantic.search(path, root, '1', encode, 'needle')
    check(result['hits'] == [{'path': 'b.lua', 'line': 1}])
    check((result['indexed'], result['pending']) == (1, 1))
    with database(path) as db:
        check(semantic.index(db, root, '1', encode)['recomputed'] == 1)
        check(db.execute("SELECT count(*) FROM chunks WHERE path='a.lua'").fetchone() == (1,))
        check(semantic.index(db, root, '2', encode)['recomputed'] == 2)
        (root / 'b.lua').unlink()
        semantic.index(db, root, '2', refuse)
        check([row[0] for row in db.execute('SELECT path FROM chunks')] == ['a.lua'])

with project() as (base, root):
    (root / 'src').mkdir()
    (root / 'src' / 'main.rs').write_text('fn main() {}')
    (root / 'tool.py').write_text('needle = 1')
    (root / 'Makefile').write_text('all:\n')
    (root / 'logo.png').write_bytes(b'\x89PNG\r\n\x1a\n\0')
    found = semantic.scan(root)
    check(set(found.files) == {'src/main.rs', 'tool.py', 'Makefile'})
    check(found.skipped == 1)

with project() as (base, root):
    (base / '.gitignore').write_text('outer\n')
    (root / '.gitignore').write_text('inner\n')
    for name in ('outer', 'inner', 'kept'):
        (root / name).write_text(name)
    check(set(semantic.scan(root).files) == {'kept'})
    for marker in ('.git', '.jj'):
        (root / marker).mkdir()
        check(set(semantic.scan(root).files) == {'outer', 'kept'})
        (root / 'nested').mkdir()
        (root / 'nested' / 'outer').write_text('outer')
        check(set(semantic.scan(root / 'nested').files) == {'outer'})
        (root / 'nested' / 'outer').unlink()
        (root / 'nested').rmdir()
        (root / marker).rmdir()

with project() as (base, root):
    touch(root / 'large', 'large\n' * 20 * 101, 0)
    touch(root / 'larger', 'larger\n' * 20 * 102, -5)
    touch(root / 'same', 'same\n' * 20 * 101, 5)
    touch(root / 'limit', 'limit\n' * 20 * 100, 5)
    touch(root / 'gone', 'gone', 30)
    touch(root / 'old', 'old', 20)
    touch(root / 'new', 'new', 10)
    order = []
    def record(text):
        first = text.split('\n')[0]
        if first not in order:
            order.append(first)
        if first == 'new':
            (root / 'old').write_text('edited')
            (root / 'gone').unlink()
        return encode(text)
    with database(base / 'index') as db:
        check(semantic.index(db, root, '1', record) == {'indexed': 6, 'recomputed': 6, 'skipped': 1})
    check(order == ['limit', 'new', 'edited', 'large', 'same', 'larger'])
    check(stored(base / 'index')['old'] == semantic.digest(b'edited'))
    (root / 'old').write_text('again')
    with database(base / 'index') as db:
        check(semantic.index(db, root, '1', refuse, wanted=lambda: False)['indexed'] == 5)
        turns = iter([True, True, False])
        (root / 'old').write_text('again\n' * 60)
        check(semantic.index(db, root, '1', encode, wanted=lambda: next(turns))['recomputed'] == 0)
        check(db.execute("SELECT count(*) FROM chunks WHERE path='old'").fetchone() == (1,))

with project() as (base, root):
    (root / 'a').write_text('needle')
    with database(base / 'index') as db:
        semantic.index(db, root, 'A', encode)
        files = semantic.scan(root).files
        writes = []
        class Interrupted:
            in_transaction = True
            def execute(self, statement, *arguments):
                cursor = db.execute(statement, *arguments)
                if 'FROM metadata' in statement:
                    row = cursor.fetchone()
                    try:
                        with database(base / 'index') as other, semantic.transaction(other, 'IMMEDIATE'):
                            other.execute("UPDATE metadata SET identity='B'")
                            other.execute('UPDATE chunks SET vector=?', (encode('model B'),))
                        writes.append('committed')
                    except sqlite3.OperationalError:
                        writes.append('blocked')
                    class Row:
                        def fetchone(self):
                            return row
                    return Row()
                return cursor
        best = semantic.rank(Interrupted(), 'A', files, encode('needle'))
        check(best == {'a': (1.0, 1)})
        check(writes == ['blocked'])

with project() as (base, root):
    (root / 'a').write_text('one\n' * 50)
    limits = {'TEXT_BYTES': 100, 'CHUNK_LIMIT': 2, 'LISTING_BYTES': 1}
    for name, value in limits.items():
        original = getattr(semantic, name)
        setattr(semantic, name, value)
        message = refused(root)
        setattr(semantic, name, original)
        check(message is not None and ('file list exceeds' if name == 'LISTING_BYTES' else 'project exceeds') in message)
    check(refused(root) is None)
    if os.geteuid() != 0:
        (root / 'closed').mkdir()
        (root / 'closed' / 'b').write_text('b')
        with database(base / 'index') as db:
            semantic.index(db, root, '1', encode)
            for path in (root / 'closed', root / 'closed' / 'b'):
                mode = path.stat().st_mode
                path.chmod(0)
                found = semantic.scan(root)
                semantic.index(db, root, '1', refuse)
                path.chmod(mode)
                check(set(found.files) == {'a'})
                check(semantic.index(db, root, '1', refuse)['indexed'] == 2)

with project() as (base, root):
    (root / 'a').write_text('a')
    with database(base / 'index') as db:
        semantic.index(db, root, '1', encode)
        def full():
            with semantic.transaction(db, 'IMMEDIATE'):
                db.execute('ROLLBACK')
                raise sqlite3.OperationalError('database or disk is full')
        try:
            full()
        except sqlite3.OperationalError as error:
            check(str(error) == 'database or disk is full')
    rank = semantic.rank
    def write(db, *arguments):
        db.execute('DELETE FROM chunks')
    semantic.rank = write
    try:
        semantic.search(base / 'index', root, '1', encode, 'a')
        written = True
    except sqlite3.OperationalError:
        written = False
    semantic.rank = rank
    check(not written)

with project() as (base, root):
    (root / 'binary').write_bytes(b'\0')
    touch(root / 'quick', 'needle', 0)
    touch(root / 'slow', 'slow', 10)
    (base / 'model').write_text('model')
    state = base / 'state'
    path = state / (semantic.digest(os.fsencode(root)) + '.sqlite3')
    environment = dict(os.environ, STARTED=str(base / 'started'))
    def helper(action, **options):
        arguments = [sys.executable, '-B', '-c', FAKE, action, root, state, base / 'model', base / 'model']
        return subprocess.Popen(arguments, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, env=dict(environment, **options))
    def finish(process, text=''):
        output, errors = process.communicate(text, timeout=30)
        return process.returncode, output, errors
    code, output, _ = finish(helper('search'), 'needle')
    check(code == 0 and json.loads(output)['pending'] == 2)
    check(not state.exists())
    first = helper('index')
    wait_for((base / 'started').exists)
    check(os.getpriority(os.PRIO_PROCESS, first.pid) == 19)
    check(finish(helper('index')) == (semantic.INDEX_HELD, '', ''))
    code, output, _ = finish(helper('search'), 'needle')
    check(code == 0 and json.loads(output)['hits'] == [{'path': 'quick', 'line': 1}])
    first.send_signal(signal.SIGTERM)
    check(finish(first)[0] == -signal.SIGTERM)
    check(set(stored(path)) == {'quick'})
    writer = subprocess.Popen([sys.executable, '-B', '-c', '''
import sqlite3, sys, time
db = sqlite3.connect(sys.argv[1], isolation_level=None)
db.execute('PRAGMA cache_size=1')
db.execute('BEGIN IMMEDIATE')
db.execute('DELETE FROM chunks')
db.executemany('INSERT INTO chunks VALUES (?,?,?,?)', ((str(i), 'x', 1, bytes(4096)) for i in range(500)))
print('ready', flush=True)
time.sleep(30)
''', path], stdout=subprocess.PIPE, text=True)
    writer.stdout.readline()
    writer.kill()
    writer.wait()
    writer.stdout.close()
    check(Path(str(path) + '-journal').stat().st_size > 0)
    code, output, _ = finish(helper('search'), 'needle')
    check(code == 0 and json.loads(output)['hits'] == [{'path': 'quick', 'line': 1}])
    with database(path) as db, semantic.transaction(db, 'IMMEDIATE'):
        held = subprocess.run([sys.executable, '-B', '-c', FAKE.replace('semantic.run', '''
connect = semantic.connect
semantic.connect = lambda path, mode, timeout: connect(path, mode, 0)
semantic.run'''), 'index', root, state, base / 'model', base / 'model'], capture_output=True, text=True, env=environment)
    check((held.returncode, held.stderr) == (semantic.DATABASE_LOCKED, 'index database is locked by another process\n'))
    (root / 'slow').unlink()
    code, _, _ = finish(helper('index', UNUSED='1'))
    check(code == 0)
    exhausted = subprocess.run([sys.executable, '-B', '-c', FAKE.replace('semantic.run', '''
def refuse(*arguments, **options):
    raise BlockingIOError(11, 'no processes')
semantic.subprocess.Popen = refuse
semantic.run'''), 'index', root, state, base / 'model', base / 'model'], capture_output=True, text=True, env=environment)
    check(exhausted.returncode == 1 and 'no processes' in exhausted.stderr)
    with database(path) as db:
        db.execute('BEGIN IMMEDIATE')
        waiting = [helper('index', UNUSED='1')]
        time.sleep(1)
        check(waiting[0].poll() is None)
        db.execute('COMMIT')
        check(finish(waiting[0])[0] == 0)
        db.execute('BEGIN EXCLUSIVE')
        waiting = helper('search')
        waiting.stdin.write('needle')
        waiting.stdin.close()
        waiting.stdin = None
        time.sleep(1)
        check(waiting.poll() is None)
        db.execute('COMMIT')
        check(finish(waiting, None)[0] == 0)
    touch(root / 'slow', 'slow', 10)
    orphan = helper('index', STRAPS_RELATED_OWNER='1')
    check(finish(orphan) == (1, '', 'the helper wrapper must start Python with exec\n'))
    check(set(stored(path)) == {'quick'})
    (base / 'started').unlink()
    (root / 'later').write_text('later\n' * 20 * 101)
    parent = subprocess.Popen([sys.executable, '-B', '-c', '''
import subprocess, sys, time
print(subprocess.Popen(sys.argv[1:], stdout=subprocess.DEVNULL).pid, flush=True)
time.sleep(30)
''', sys.executable, '-B', '-c', FAKE, 'index', root, state, base / 'model', base / 'model'],
        stdout=subprocess.PIPE, text=True, env=dict(environment, SLOW='1'))
    parent.stdout.readline()
    wait_for((base / 'started').exists)
    parent.kill()
    parent.wait()
    parent.stdout.close()
    def released():
        with open(path.with_suffix('.lock')) as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                return False
    wait_for(released)
    check(set(stored(path)) == {'quick', 'slow'})
print(count)
