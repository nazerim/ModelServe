#!/usr/bin/env python3
"""Build a real-text depth corpus from the local OpenCode database.

Reads sessions from opencode's sqlite db (read-only), concatenates the actual
message/part text (largest sessions first, message seq order, part ordinal
order), masks secrets/emails/base64 blobs, strips control characters, and
writes chunk-0001.txt ... (UTF-8 no BOM, LF, every chunk ends on a newline)
into --out for q4-ladder.ps1 -Depth. Prints only counts.

Usage (WSL):
  python3 extract-context.py [--db PATH] [--out DIR] [--chars N] [--chunk N]
"""
import argparse
import json
import os
import re
import sqlite3
import sys

# Order matters: PEM/blobs/URLs first, then quoted secret assignments (R1) before the
# unquoted rest-of-line form (R2), then bare token prefixes, then emails.
_SECRET_WORDS = r'api[_\-]?key|apikey|token|secret|passwd|password|access[_\-]?key|private[_\-]?key|authorization'
MASKS = [
    (re.compile(r'-----BEGIN [A-Z ]*PRIVATE KEY-----.{0,100000}?-----END [A-Z ]*PRIVATE KEY-----', re.S), '<REDACTED>'),
    (re.compile(r'data:[^;\s]+;base64,[A-Za-z0-9+/=]{2000,}'), ''),
    (re.compile(r'[A-Za-z0-9+/]{2000,}={0,2}'), ''),
    (re.compile(r'(?i)(\b[a-z][a-z0-9+.\-]*://)[^\s/@]+:[^\s/@]+@'), r'\1<REDACTED>@'),
    (re.compile(r'(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{8,}'), 'Bearer <REDACTED>'),
    (re.compile(r'github_pat_[A-Za-z0-9_]{8,}'), '<REDACTED>'),
    (re.compile(r'gh[pousr]_[A-Za-z0-9]{8,}'), '<REDACTED>'),
    (re.compile(r'sk-[A-Za-z0-9_\-]{8,}'), '<REDACTED>'),
    (re.compile(r'xox[baprs][A-Za-z0-9\-]{6,}'), '<REDACTED>'),
    (re.compile(r'AKIA[0-9A-Z]{12,}'), '<REDACTED>'),
    (re.compile(r'AIza[0-9A-Za-z_\-]{15,}'), '<REDACTED>'),
    (re.compile(r'eyJ[A-Za-z0-9_\-]{8,}(?:\.[A-Za-z0-9_\-]{4,})+'), '<REDACTED>'),
    # KEY [=:] "quoted value" / KEY "quoted value" (CLI form; spaces allowed; opening quote
    # may be backslash-escaped as inside serialized tool input; also JSON "api_key":"value")
    (re.compile(r'(?i)\b([\w.\-]*(?:' + _SECRET_WORDS + r')[\w.\-]*\\?["\']?)((?:\s*[=:])?)\s*(\\?["\'])((?:\\.|(?!\3)[^\\])*)\3'),
     r'\1\2\3<REDACTED>\3'),
    # KEY [=:] unquoted value -> rest of line (env/YAML/plain-text forms)
    (re.compile(r'(?im)\b([\w.\-]*(?:' + _SECRET_WORDS + r')[\w.\-]*\\?["\']?\s*[=:]\s*)(?![\s]*\\?["\'])(\S[^\r\n]*)'),
     r'\1<REDACTED>'),
    (re.compile(r'[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)+'), '<REDACTED>'),
]
CONTROLS = re.compile(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\ud800-\udfff]')
SECRET_KEY = re.compile(r'(?i)(?:' + _SECRET_WORDS + r')')


def scrub(obj):
    """Redact dict/list fields whose KEY names a secret, before serialization."""
    if isinstance(obj, dict):
        return {k: ('<REDACTED>' if SECRET_KEY.search(str(k)) and v is not None else scrub(v))
                for k, v in obj.items()}
    if isinstance(obj, list):
        return [scrub(x) for x in obj]
    return obj


def mask(text):
    """Redact secrets; return (clean_text, n_redactions)."""
    n = 0
    for rx, repl in MASKS:
        text, k = rx.subn(repl, text)
        n += k
    return CONTROLS.sub(' ', text), n


def piece_text(value):
    """Serialize a non-string JSON value (tool input dict, etc.) compactly."""
    try:
        return json.dumps(value, ensure_ascii=False, separators=(',', ':'))
    except (TypeError, ValueError):
        return ''


def part_text(data):
    """Text of one session_part row (data already JSON-parsed)."""
    if not isinstance(data, dict):
        return ''
    kind = data.get('type')
    if kind in ('text', 'reasoning'):
        t = data.get('text')
        return t if isinstance(t, str) else ''
    if kind == 'tool':
        name = data.get('name') if isinstance(data.get('name'), str) else ''
        state = data.get('state') if isinstance(data.get('state'), dict) else {}
        inp = piece_text(scrub(state.get('input'))) if isinstance(state.get('input'), dict) else ''
        out = ''
        c = state.get('content')
        if isinstance(c, list):
            out = '\n'.join(p['text'] for p in c
                            if isinstance(p, dict) and p.get('type') == 'text'
                            and isinstance(p.get('text'), str))
        if not out:
            for k in ('output', 'result'):
                if isinstance(state.get(k), str):
                    out = state[k]
                    break
        return '[tool %s]\ninput: %s\noutput: %s' % (name, inp, out)
    return ''


def refuse_repo_dir(path):
    # refuse the path itself and EVERY ancestor containing a .git - a file (linked worktree)
    # or a directory (normal repo) both count
    d = os.path.realpath(os.path.abspath(path))
    while True:
        if os.path.exists(os.path.join(d, '.git')):
            sys.exit('refusing: out dir is inside a git repo (%s)' % d)
        parent = os.path.dirname(d)
        if parent == d:
            return
        d = parent


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--db', default=os.path.expanduser('~/.local/share/opencode/opencode.db'))
    ap.add_argument('--out', default='/mnt/c/ModelServe/qwen4-test-scratch/depth-ctx')
    ap.add_argument('--chars', type=int, default=4500000)
    ap.add_argument('--chunk', type=int, default=40000)
    a = ap.parse_args()
    refuse_repo_dir(a.out)
    if a.chunk < 1 or a.chars < 1:
        sys.exit('--chunk and --chars must be positive')
    if not os.path.isfile(a.db):
        sys.exit('no db: %s' % a.db)

    con = sqlite3.connect('file:%s?mode=ro' % a.db.replace('?', '??'), uri=True)
    cur = con.cursor()
    cur.execute(
        'SELECT s.id, COALESCE(SUM(LENGTH(p.data)), 0) AS sz'
        ' FROM session_v2 s LEFT JOIN session_part p ON p.session_id = s.id'
        ' GROUP BY s.id ORDER BY sz DESC')
    order = [sid for sid, _ in cur.fetchall()]

    pieces = []
    total = 0
    sessions = 0
    redactions = 0
    for sid in order:
        if total >= a.chars:
            break
        msgs = cur.execute(
            'SELECT id, type, data FROM session_message WHERE session_id = ? ORDER BY seq',
            (sid,)).fetchall()
        if not msgs:
            continue
        parts_by_msg = {}
        for mid, ptype, pdata in cur.execute(
                'SELECT message_id, type, data FROM session_part WHERE session_id = ?'
                ' ORDER BY message_id, ordinal', (sid,)):
            try:
                pd = json.loads(pdata)
            except (TypeError, ValueError):
                pd = None
            text = part_text(pd)
            if text:
                parts_by_msg.setdefault(mid, []).append(text)
        buf = []
        for mid, mtype, mdata in msgs:
            try:
                m = json.loads(mdata)
            except (TypeError, ValueError):
                m = None
            if mtype == 'user' and isinstance(m, dict) and isinstance(m.get('text'), str):
                buf.append(m['text'])
            buf.extend(parts_by_msg.get(mid, ()))
        if not buf:
            continue
        text, n = mask('\n'.join(buf))
        redactions += n
        if not text:
            continue
        pieces.append(text)
        total += len(text) + 1
        sessions += 1
    con.close()

    stream = '\n'.join(pieces)
    if len(stream) > a.chars:
        stream = stream[:a.chars]
    stream, n = mask(stream)  # catch anything a cut boundary split apart
    redactions += n
    if stream and not stream.endswith('\n'):
        stream += '\n'

    os.makedirs(a.out, exist_ok=True)
    for f in os.listdir(a.out):
        if f.startswith('chunk-') and f.endswith('.txt'):
            os.unlink(os.path.join(a.out, f))

    chunks = 0
    i = 0
    nlen = len(stream)
    while i < nlen:
        end = min(i + a.chunk, nlen)
        if end < nlen:
            nl = stream.rfind('\n', i, end)
            if nl > i:
                end = nl + 1          # end on a newline
            else:
                end = i + a.chunk     # long line: split it
        piece = stream[i:end]
        if not piece.endswith('\n'):
            piece += '\n'
        with open(os.path.join(a.out, 'chunk-%04d.txt' % (chunks + 1)),
                  'w', encoding='utf-8', newline='\n') as fh:
            fh.write(piece)
        chunks += 1
        i = end

    print('sessions=%d chars=%d chunks=%d redactions=%d' % (sessions, len(stream), chunks, redactions))


if __name__ == '__main__':
    main()
