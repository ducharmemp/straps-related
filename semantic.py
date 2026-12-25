import contextlib
import dataclasses
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys

FILE_BYTES = 1024**2
TEXT_BYTES = 64 * 1024**2
LISTING_BYTES = 4 * 1024**2
CHUNK_LIMIT = 40000
CHUNK_LINES = 20
LARGE_FILE_CHUNKS = 100
INDEX_HELD = 75
DATABASE_LOCKED = 76


@dataclasses.dataclass
class Project:
    files: dict
    skipped: int
    unread: set
    partial: bool


def digest(data):
    return hashlib.sha256(data).hexdigest()


def chunk_count(lines):
    return (len(lines) + CHUNK_LINES - 1) // CHUNK_LINES


def load(root, name):
    path = root / name
    if (not name.isprintable() or '\\' in name or not path.is_relative_to(root)
            or path.resolve() != path or not path.is_file() or path.stat().st_size > FILE_BYTES):
        return None
    with path.open('rb') as stream:
        data = stream.read(FILE_BYTES + 1)
        modified = os.fstat(stream.fileno()).st_mtime_ns
    if not data.strip() or b'\0' in data or len(data) > FILE_BYTES:
        return None
    try:
        lines = data.decode().split('\n')
    except UnicodeError:
        return None
    if lines[-1] == '':
        lines.pop()
    return {'hash': digest(data), 'lines': lines, 'bytes': len(data), 'modified': modified}


def listed(root):
    args = ['rg', '--no-config', '--files', '-0']
    if not any((folder / marker).exists() for folder in (root, *root.parents) for marker in ('.git', '.jj')):
        args.append('--no-require-git')
    with subprocess.Popen(args, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        listing = proc.stdout.read(LISTING_BYTES + 1)
        if len(listing) > LISTING_BYTES:
            proc.kill()
            raise ValueError(f'file list exceeds {LISTING_BYTES // 1024**2} MiB')
        code = proc.wait()
        if code not in (0, 1) and not (code == 2 and listing):
            raise ValueError('rg failed')
    return sorted(listing.split(b'\0')[:-1]), code == 2


def scan(root):
    names, partial = listed(root)
    files, unread = {}, set()
    size = chunks = 0
    for raw in names:
        name = raw.decode(errors='replace')
        try:
            source = load(root, name)
        except OSError:
            unread.add(name)
            continue
        if source is None:
            continue
        count = chunk_count(source['lines'])
        size += source['bytes']
        chunks += count
        if size > TEXT_BYTES or chunks > CHUNK_LIMIT:
            raise ValueError(f'project exceeds {TEXT_BYTES // 1024**2} MiB or {CHUNK_LIMIT} chunks')
        files[name] = {'hash': source['hash'], 'chunks': count, 'modified': source['modified']}
    return Project(files, len(names) - len(files), unread, partial)


def encoder(model, tokenizer, threads):
    import numpy as np
    import onnxruntime as ort
    from tokenizers import Tokenizer

    opts = ort.SessionOptions()
    opts.intra_op_num_threads = threads
    session = ort.InferenceSession(model, opts, providers=['CPUExecutionProvider'])
    tokens = Tokenizer.from_str(tokenizer.decode())
    tokens.enable_truncation(max_length=256)
    tokens.no_padding()

    def encode(text):
        ids = np.array([tokens.encode(text).ids], dtype=np.int64)
        inputs = {'input_ids': ids, 'attention_mask': np.ones_like(ids)}
        vector = session.run(['sentence_embedding'], inputs)[0][0]
        norm = np.linalg.norm(vector)
        if vector.shape != (768,) or not np.isfinite(norm) or not norm:
            raise ValueError('invalid CodeRankEmbed output')
        return (vector / norm).astype('<f4').tobytes()
    return encode


@contextlib.contextmanager
def transaction(db, mode):
    db.execute('BEGIN ' + mode)
    try:
        yield
    except BaseException:
        if db.in_transaction:
            db.execute('ROLLBACK')
        raise
    db.execute('COMMIT')


def connect(path, mode, timeout):
    db = sqlite3.connect(f'{path.as_uri()}?mode={mode}', uri=True, isolation_level=None, timeout=timeout)
    db.execute('PRAGMA trusted_schema=OFF')
    return db


def prepare(db, identity, project):
    with transaction(db, 'IMMEDIATE'):
        db.execute('CREATE TABLE IF NOT EXISTS metadata (identity TEXT)')
        db.execute('CREATE TABLE IF NOT EXISTS chunks (path TEXT, hash TEXT, line INTEGER, vector BLOB, PRIMARY KEY(path,line))')
        if db.execute('SELECT identity FROM metadata').fetchone() != (identity,):
            db.execute('DELETE FROM chunks')
            db.execute('DELETE FROM metadata')
            db.execute('INSERT INTO metadata VALUES (?)', (identity,))
        stored = dict(db.execute('SELECT path, hash FROM chunks WHERE line=1'))
        if not project.partial:
            gone = stored.keys() - project.files.keys() - project.unread
            db.executemany('DELETE FROM chunks WHERE path=?', [(path,) for path in gone])
    return stored


def index(db, root, identity, encode, wanted=lambda: True):
    project = scan(root)
    files, skipped = project.files, project.skipped
    stored = prepare(db, identity, project)
    changed = [name for name, source in files.items() if stored.get(name) != source['hash']]
    changed.sort(key=lambda name: (max(files[name]['chunks'], LARGE_FILE_CHUNKS), -files[name]['modified']))
    recomputed = 0
    for name in changed:
        if not wanted():
            break
        try:
            source = load(root, name)
        except OSError:
            source = None
        if source is None:
            skipped += 1
            continue
        lines, rows = source['lines'], []
        for start in range(0, len(lines), CHUNK_LINES):
            if not wanted():
                break
            rows.append((name, source['hash'], start + 1, encode('\n'.join(lines[start:start + CHUNK_LINES]))))
        if len(rows) < chunk_count(lines):
            break
        with transaction(db, 'IMMEDIATE'):
            db.execute('DELETE FROM chunks WHERE path=?', (name,))
            db.executemany('INSERT INTO chunks VALUES (?,?,?,?)', rows)
        recomputed += 1
    return {'indexed': len(files) - len(changed) + recomputed, 'recomputed': recomputed, 'skipped': skipped}


def rank(db, identity, files, embedding, chunks=None):
    import numpy as np

    vector = np.frombuffer(embedding, dtype='<f4')
    best = {}
    with transaction(db, 'DEFERRED'):
        tables = {name for name, in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if {'metadata', 'chunks'} <= tables and db.execute('SELECT identity FROM metadata').fetchone() == (identity,):
            for path, sha, line, blob in db.execute('SELECT path, hash, line, vector FROM chunks ORDER BY path,line'):
                if path in files and files[path]['hash'] == sha:
                    score = float(vector @ np.frombuffer(blob, dtype='<f4'))
                    if chunks is not None:
                        chunks.setdefault(path, []).append((score, line))
                    if path not in best or score > best[path][0]:
                        best[path] = score, line
    return best


def terms(text):
    return set(re.findall(r'[a-z]{3,}', text.lower())) - {'the', 'and', 'for', 'how', 'does', 'where', 'are', 'when', 'what'}


def rerank(root, name, sha, scores, query):
    best, first = max(scores, key=lambda pair: pair[0])
    if not query or len(scores) == 1:
        return first
    try:
        source = load(root, name)
    except OSError:
        return first
    if not source or source['hash'] != sha:
        return first
    winner = first
    for score, line in scores:
        if score + 0.12 < best:
            continue
        words = terms('\n'.join(source['lines'][line - 1:line - 1 + CHUNK_LINES]))
        adjusted = score + min(0.12, 0.06 * len(query & words))
        if adjusted > best:
            best, winner = adjusted, line
    return winner


def search(path, root, identity, encode, query):
    chunks = {}
    best = {}
    if path.exists():
        embedding = encode('Represent this query for searching relevant code: ' + query)
        project = scan(root)
        with contextlib.closing(connect(path, 'rw', 5)) as db:
            db.execute('PRAGMA query_only=ON')
            best = rank(db, identity, project.files, embedding, chunks)
    else:
        project = scan(root)

    def relevance(name):
        score = best[name][0]
        source = Path(name)
        test = source.parent / 'tests' / f'{source.stem}_test{source.suffix}'
        test_score = best.get(str(test), best[name])[0]
        return score + min(0.06, max(0, test_score - score) * 2 / 3)

    ranked = sorted(best, key=relevance, reverse=True)[:5]
    words = terms(query)
    return {'hits': [{'path': name, 'line': rerank(root, name, project.files[name]['hash'], chunks[name], words)} for name in ranked],
            'indexed': len(best), 'pending': len(project.files) - len(best), 'skipped': project.skipped}


@contextlib.contextmanager
def exclusive(path):
    descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            sys.exit(INDEX_HELD)
        yield
    finally:
        os.close(descriptor)


def main(action, root, state, model_path, tokenizer_path):
    root = Path(root).resolve(strict=True)
    if root == Path('/') or action not in ('index', 'search'):
        raise ValueError('invalid project or operation')
    path = Path(state).absolute() / (digest(os.fsencode(root)) + '.sqlite3')
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError('invalid index path')

    def backend(threads):
        model, tokenizer = Path(model_path).read_bytes(), Path(tokenizer_path).read_bytes()
        runner = None

        def encode(text):
            nonlocal runner
            if runner is None:
                runner = encoder(model, tokenizer, threads)
            return runner(text)
        return 'v1:' + digest(model) + digest(tokenizer), encode

    if action == 'search':
        query = sys.stdin.read(1024)
        return search(path, root, *backend(6), query)
    parent = int(os.environ.get('STRAPS_RELATED_OWNER') or os.getppid())
    if parent != os.getppid():
        raise ValueError('the helper wrapper must start Python with exec')
    os.nice(19)
    os.umask(0o077)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with exclusive(path.with_suffix('.lock')):
        with contextlib.closing(connect(path, 'rwc', 30)) as db:
            return index(db, root, *backend(2), wanted=lambda: os.getppid() == parent)


def run(arguments):
    try:
        print(json.dumps(main(*arguments)))
    except sqlite3.OperationalError as error:
        if error.sqlite_errorcode & 0xff != sqlite3.SQLITE_BUSY:
            raise
        print('index database is locked by another process', file=sys.stderr)
        sys.exit(DATABASE_LOCKED)
    except ValueError as error:
        sys.exit(str(error))


if __name__ == '__main__':
    run(sys.argv[1:])
