#!/usr/bin/env python3
"""What an update must keep (U42), for scripts/rehearse-update.sh.

rehearsal-state.py snapshot <preferences.plist> <support folder> <out.json>
    The preferences (every key and value), History (rows and PRAGMA integrity_check), the modes
    of the support folder, History's folder and files, and a digest of the voice files.
rehearsal-state.py diff <before.json> <after.json> [--allow KEY]... [--expect KEY=VALUE]...
    Fails unless every preference keeps its value, except the keys allowed to change (an
    allowed key may also appear or go), each --expect holds afterwards, and History, the modes
    and the voice files are the same. Prints one line per problem.
"""
import hashlib, json, os, plistlib, sqlite3, stat, sys
from datetime import datetime

def plain(value):
    if isinstance(value, bytes): return 'data:' + hashlib.sha256(value).hexdigest()
    if isinstance(value, datetime): return 'date:' + value.isoformat()
    if isinstance(value, dict): return {k: plain(v) for k, v in value.items()}
    if isinstance(value, list): return [plain(v) for v in value]
    return value

def snapshot(prefs, support, out):
    with open(prefs, 'rb') as f: values = plain(plistlib.load(f))
    state = {'preferences': values, 'modes': {}, 'history': None, 'voice': None}
    for rel in ['', 'History']:
        path = os.path.join(support, rel)
        if os.path.isdir(path): state['modes'][rel or '.'] = oct(stat.S_IMODE(os.lstat(path).st_mode))
    history = os.path.join(support, 'History')
    if os.path.isdir(history):
        # SQLite's -wal and -shm files come and go; whichever exist must be private too.
        files = [n for n in os.listdir(history) if n.startswith('History.sqlite')]
        state['modes']['History files private'] = all(stat.S_IMODE(os.lstat(os.path.join(history, n)).st_mode) == 0o600 for n in files)
        db = os.path.join(history, 'History.sqlite')
        if os.path.exists(db):
            con = sqlite3.connect('file:' + db + '?mode=ro', uri=True)
            rows = con.execute('SELECT count(*) FROM answers').fetchone()[0]
            check = con.execute('PRAGMA integrity_check').fetchone()[0]
            con.close()
            state['history'] = {'rows': rows, 'integrity': check}
    models = os.path.join(support, 'Models')
    if os.path.isdir(models):
        digest = hashlib.sha256()
        for root, _, files in sorted(os.walk(models)):
            for name in sorted(files):
                path = os.path.join(root, name)
                digest.update(os.path.relpath(path, models).encode() + b'\0')
                with open(path, 'rb') as f: digest.update(hashlib.sha256(f.read()).digest())
        state['voice'] = digest.hexdigest()
    with open(out, 'w') as f: json.dump(state, f, indent=1, sort_keys=True)

def diff(before_path, after_path, args):
    allow, expect = set(), {}
    i = 0
    while i < len(args):
        if args[i] == '--allow': allow.add(args[i + 1]); i += 2
        elif args[i] == '--expect':
            key, value = args[i + 1].split('=', 1); expect[key] = json.loads(value); i += 2
        else: raise SystemExit('unknown argument ' + args[i])
    before, after = (json.load(open(p)) for p in (before_path, after_path))
    problems = []
    a, b = before['preferences'], after['preferences']
    for key in sorted(set(a) | set(b)):
        if key in allow or key in expect: continue
        if a.get(key, '<absent>') != b.get(key, '<absent>'):
            problems.append('preference %s: %r -> %r' % (key, a.get(key, '<absent>'), b.get(key, '<absent>')))
    for key, value in expect.items():
        if b.get(key, None) != value:
            problems.append('preference %s is %r, expected %r' % (key, b.get(key, '<absent>'), value))
    for part in ['history', 'modes', 'voice']:
        if before[part] != after[part]:
            problems.append('%s: %r -> %r' % (part, before[part], after[part]))
    if after['history'] and after['history'].get('integrity') != 'ok':
        problems.append('History integrity_check: %s' % after['history'].get('integrity'))
    for line in problems: print(line)
    sys.exit(1 if problems else 0)

if __name__ == '__main__':
    if len(sys.argv) == 5 and sys.argv[1] == 'snapshot': snapshot(*sys.argv[2:])
    elif len(sys.argv) >= 4 and sys.argv[1] == 'diff': diff(sys.argv[2], sys.argv[3], sys.argv[4:])
    else: raise SystemExit(__doc__)
