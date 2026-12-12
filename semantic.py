import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys


def digest(data):
    return hashlib.sha256(data).hexdigest()


def sources(root):
    args = ['rg', '--no-config', '--files', '-0', '--type', 'lua']
    with subprocess.Popen(args, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        listing = proc.stdout.read(2**20 + 1)
        if len(listing) > 2**20:
            proc.kill()
            raise ValueError('file list exceeds 1 MiB')
        if proc.wait() not in (0, 1):
            raise ValueError('rg failed')
    files = {}
    skipped = size = chunks = 0
    for raw in sorted(listing.split(b'\0')[:-1]):
        try:
            name = raw.decode()
            path = root / name
            if (not name.isprintable() or '\\' in name or not name.endswith('.lua') or not path.is_relative_to(root)
                    or path.resolve() != path or not path.is_file() or path.stat().st_size > 1024**2):
                skipped += 1
                continue
            with path.open('rb') as stream:
                data = stream.read(1024**2 + 1)
            if not data.strip() or b'\0' in data or len(data) > 1024**2:
                skipped += 1
                continue
            lines = data.decode().split('\n')
            if lines[-1] == '':
                lines.pop()
            size += len(data)
            chunks += (len(lines) + 19) // 20
            if size > 16 * 1024**2 or chunks > 20000:
                raise ValueError('project exceeds 16 MiB or 20000 chunks')
            files[name] = digest(data), lines
        except (OSError, UnicodeError):
            skipped += 1
    return files, skipped


def encoder(model, tokenizer):
    import numpy as np
    import onnxruntime as ort
    from tokenizers import Tokenizer

    opts = ort.SessionOptions()
    opts.intra_op_num_threads = 6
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


def update(db, identity, files, encode):
    db.execute('CREATE TABLE IF NOT EXISTS metadata (identity TEXT)')
    db.execute('CREATE TABLE IF NOT EXISTS chunks (path TEXT, hash TEXT, line INTEGER, vector BLOB, PRIMARY KEY(path,line))')
    if db.execute('SELECT identity FROM metadata').fetchone() != (identity,):
        db.execute('DELETE FROM chunks')
        db.execute('DELETE FROM metadata')
        db.execute('INSERT INTO metadata VALUES (?)', (identity,))
    old = dict(db.execute('SELECT path, hash FROM chunks WHERE line=1'))
    for path in old:
        if path not in files or files[path][0] != old[path]:
            db.execute('DELETE FROM chunks WHERE path=?', (path,))
    changed = 0
    for path, (sha, lines) in files.items():
        if old.get(path) == sha:
            continue
        changed += 1
        for start in range(0, len(lines), 20):
            vector = encode('\n'.join(lines[start:start+20]))
            db.execute('INSERT INTO chunks VALUES (?,?,?,?)', (path, sha, start+1, vector))
    return {'indexed': len(files), 'recomputed': changed}


def search(db, identity, files, embedding):
    import numpy as np

    if db.execute('SELECT identity FROM metadata').fetchone() != (identity,):
        raise ValueError('model changed; run :StrapsRelatedIndex')
    vector = np.frombuffer(embedding, dtype='<f4')
    best = {}
    indexed = set()
    for path, sha, line, blob in db.execute('SELECT path, hash, line, vector FROM chunks ORDER BY path,line'):
        indexed.add(path)
        if path in files and files[path][0] == sha:
            score = float(vector @ np.frombuffer(blob, dtype='<f4'))
            if path not in best or score > best[path][0]:
                best[path] = score, line
    ranked = sorted(best, key=lambda name: -best[name][0])[:5]
    return {'stale': len(indexed.union(files)) - len(best), 'hits': [{'path': p, 'line': best[p][1]} for p in ranked]}


def refresh(db, root, identity, encode, query=None):
    with db:
        db.execute('BEGIN IMMEDIATE')
        files, skipped = sources(root)
        result = update(db, identity, files, encode)
        if query is not None:
            embedding = encode('Represent this query for searching relevant code: ' + query)
            files, skipped = sources(root)
            result.update(search(db, identity, files, embedding))
        return dict(result, skipped=skipped)

def main(action, root, state, model_path, tokenizer_path):
    root = Path(root).resolve(strict=True)
    if root == Path('/') or action not in ('index', 'search'):
        raise ValueError('invalid project or operation')
    path = Path(state) / (digest(os.fsencode(root)) + '.sqlite3')
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError('invalid index path')
    model, tokenizer = Path(model_path).read_bytes(), Path(tokenizer_path).read_bytes()
    identity = 'v1:' + digest(model) + digest(tokenizer)
    def encode(text):
        nonlocal runner
        if runner is None:
            runner = encoder(model, tokenizer)
        return runner(text)
    runner = None
    os.umask(0o077)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with sqlite3.connect(path) as db:
        db.execute('PRAGMA trusted_schema=OFF')
        query = sys.stdin.read(1024) if action == 'search' else None
        print(json.dumps(refresh(db, root, identity, encode, query)))


if __name__ == '__main__':
    try:
        main(*sys.argv[1:])
    except sqlite3.OperationalError as error:
        if error.sqlite_errorcode == sqlite3.SQLITE_BUSY:
            sys.exit(75)
        raise
    except ValueError as error:
        sys.exit(str(error))
