"""Report the new numeric command timings. Never print transcripts, element names or arguments."""
import argparse
from collections import Counter, defaultdict
import math
from pathlib import Path
import re

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--log', type=Path, default=Path.home() / 'Library/Logs/Parachute.log')
parser.add_argument('--date', help='UTC date, YYYY-MM-DD')
args = parser.parse_args()
groups, outcomes, reasons = defaultdict(list), Counter(), Counter()
pattern = re.compile(r'engine: latency: source=(voice|text|hold) route=([a-z]+) outcome=([a-z]+) fallback=([a-z_]+) '
                     r'release=(-|\d+) final=(\d+) plan=(-|\d+) dispatch=(-|\d+) reaction=(-|\d+) verified=(-|\d+) end=(\d+) ms$')
with args.log.open(errors='replace') as log:
    for line in log:
        if args.date and not line.startswith(args.date): continue
        m = pattern.search(line)
        if not m: continue
        source, route, outcome, reason, release, final, plan, dispatch, reaction, verified, end = m.groups()
        outcomes[outcome] += 1
        reasons[reason] += 1
        valid = int(verified) if verified != '-' and outcome == 'verified' else None
        for key in ('all', source + '/' + route):
            groups[key].append((valid, None if valid is None or release == '-' else valid - int(release)))

def summarize(samples):
    ordered = sorted(t for t in samples if t is not None)
    if not ordered: return '-'
    return '/'.join(str(ordered[math.ceil(len(ordered) * p) - 1]) for p in (0.5, 0.9, 0.95))

print('route | requests | verified | verified <200ms / all | verified <500ms / all | verified p50/p90/p95 ms | from release ms')
for group, rows in sorted(groups.items()):
    times, from_release = zip(*rows)
    n = sum(t is not None for t in times)
    def under(limit):
        hits = sum(t is not None and t < limit for t in times)
        return f'{hits} ({hits/len(rows):.1%})'
    print(f'{group} | {len(rows)} | {n} | {under(200)} | {under(500)} | {summarize(times)} | {summarize(from_release)}')
print('Outcomes:', dict(outcomes))
print('Fallbacks:', dict(reasons))
