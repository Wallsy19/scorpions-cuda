"""Pull the actual transaction sequence: which loader modules fire in which
order, what each one logs, and the key register writes shown in logs.
Grouped by GPU family where the issue header or log reveals it.
"""
import json
import re
import collections
import sys

sys.stdout.reconfigure(encoding='utf-8', errors='replace')
SRC = r'C:/Users/bob/AppData/Local/Temp/claude/s/449925878245/scratchpad/upstream/issues.json'
issues = json.load(open(SRC, encoding='utf-8'))


def texts():
    for i in issues:
        yield i['number'], i['title'], i.get('body') or ''
        for c in (i.get('comments') or []):
            yield i['number'], i['title'], c.get('body') or ''


# Match any upstream log line
pat_logline = re.compile(
    r'(?:\[\s*\d+ms\]\s*(?:INFO|WARN|ERROR|DEBUG|TRACE)?\s*:?\s*loader::\w+\s*:'
    r'|\[\s*(?:INFO|WARN|ERROR|DEBUG|TRACE)\s*\]\s*loader::\w+\s*:)',
    re.I)
pat_mod = re.compile(r'loader::(\w+)\s*:\s*(.*)$')
pat_ts = re.compile(r'\[\s*(\d+)ms\s*\]')
pat_famtok = re.compile(r'\b(tu10x|tu11x|ga10[2-9]|ga1[01][0-9]|ad10[0-9]|hopper)\b', re.I)


# Collect tagged log lines (module, message, optional timestamp, issue#)
def collect():
    for num, title, t in texts():
        fam = None
        fm = pat_famtok.search(title + '\n' + t[:2000])
        if fm:
            fam = fm.group(0).lower()
            if fam.startswith('ga10'): fam = 'ga102' if fam in ('ga102','ga103') else fam
            if fam.startswith('ad10'): fam = 'ad102'
        for ln in t.splitlines():
            s = ln.strip().strip('`').strip()
            if not pat_logline.search(s): continue
            ts = None
            m = pat_ts.search(s)
            if m: ts = int(m.group(1))
            m = pat_mod.search(s)
            if not m: continue
            yield num, fam, ts, m.group(1), m.group(2)[:260]


lines = list(collect())
print(f'tagged log lines: {len(lines)}')
by_mod = collections.Counter(x[3] for x in lines)
print('\nmodule counts:')
for m, n in by_mod.most_common(20):
    print(f'  n={n:5d}  {m}')


# Order modules fire within a single run (same issue, monotonic ts)
print('\n' + '=' * 72)
print('TYPICAL MODULE FIRING ORDER (by first-ts within an issue)')
print('=' * 72)
# first appearance of each module per issue
first = collections.defaultdict(dict)
for num, fam, ts, mod, msg in lines:
    if ts is None: continue
    if mod not in first[num] or ts < first[num][mod]:
        first[num][mod] = ts
# For every issue, order its modules by first ts
pair_follows = collections.Counter()
for num, modts in first.items():
    seq = sorted(modts.items(), key=lambda x: x[1])
    mods_only = [m for m,_ in seq]
    for i in range(len(mods_only)-1):
        pair_follows[(mods_only[i], mods_only[i+1])] += 1
# Most frequent follow pairs
print('\nmost-frequent "X then Y" pairs:')
for (a,b), n in pair_follows.most_common(30):
    print(f'  n={n:4d}  {a:22s} -> {b}')


# One issue's full trace, as a sanity check (pick one with many modules)
print('\n' + '=' * 72)
print('A FULL TRACE FROM ONE WELL-INSTRUMENTED ISSUE')
print('=' * 72)
best = max(first.items(), key=lambda kv: len(kv[1]))
num0 = best[0]
print(f'  issue #{num0} has {len(best[1])} distinct modules')
trace = sorted([(ts, mod, msg) for n, fam, ts, mod, msg in lines
                if n == num0 and ts is not None],
               key=lambda x: (x[0], x[1]))
# print first 60 lines after the first tx:/tx_prep marker
started = False
shown = 0
for ts, mod, msg in trace:
    if not started and mod.startswith('tx'): started = True
    if not started: continue
    if 'tx' in mod or 'preflight' in mod or 'revive' in mod or 'sample' in mod or 'rebar' in mod:
        print(f'  [{ts:>8}ms] {mod:16s} {msg[:170]}')
        shown += 1
        if shown >= 80: break


# Family-tagged register writes / reads in logs
print('\n' + '=' * 72)
print('REGISTER TRAFFIC IN LOGS, BY FAMILY')
print('=' * 72)
# Patterns of "read 0x....=0x...." and "write 0x....<-0x...." seen in upstream traces
pat_rw = re.compile(r'\b(?:read|rd|get)\s+([0-9A-Z_]+|0x[0-9a-f]+)\s*=\s*0x([0-9a-f]+)', re.I)
pat_wr = re.compile(r'\b(?:write|wr|set|poke)\s+([0-9A-Z_]+|0x[0-9a-f]+)\s*(?:[<=]-?|:=|=)\s*0x([0-9a-f]+)', re.I)
pat_before_after = re.compile(r'\b([A-Z][A-Z0-9_]+)\s+([0-9a-fA-FxX]{3,10})\s*->\s*([0-9a-fA-FxX]{3,10})\b')

for fam_key in ['tu10x', 'tu11x', 'ga102', 'ad102']:
    print(f'\n--- {fam_key} ---')
    writes = collections.Counter()
    for num, fam, ts, mod, msg in lines:
        if fam != fam_key: continue
        for m in pat_wr.finditer(msg):
            writes[(m.group(1).upper(), m.group(2).lower())] += 1
        for m in pat_before_after.finditer(msg):
            writes[(m.group(1), m.group(2) + '->' + m.group(3))] += 1
    for (reg, val), n in writes.most_common(18):
        print(f'  n={n:4d}  {reg:30s} {val}')
