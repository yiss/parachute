"""Summarize a paired Parachute.app provider run. Never makes requests or drives the UI."""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
import math
from pathlib import Path
from statistics import median


FIREWORKS = {'accounts/fireworks/models/deepseek-v4p1-flash-1214',
             'accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast'}
PROVIDERS = ('deepseek', 'fireworks-ai')
CORRECT = {'pass', 'plain-answer', 'summary-answer'}


def validate(report, app):
    if app:
        digest = hashlib.sha256((app / 'Contents/MacOS/Parachute').read_bytes()).hexdigest()
        if digest != report['executableSHA256']:
            raise ValueError('results belong to a different build')
    pairs = defaultdict(dict)
    inputs = {}
    models = {'deepseek': 'deepseek-flash'}
    for sample in report['samples']:
        provider = sample['provider']
        model = sample['model']
        if provider not in PROVIDERS or (provider == 'fireworks-ai' and model not in FIREWORKS):
            raise ValueError('unexpected requested model')
        if model != models.setdefault(provider, model):
            raise ValueError('wrong or inconsistent model')
        if sample.get('reportedModel') not in (model, model.split('/')[-1]):
            raise ValueError(f"{provider}/{sample['scenario']}: {sample['grade']}, HTTP {sample.get('httpStatus', 'unknown')}")
        name = sample['scenario']
        pair = pairs[(sample['round'], name)]
        if provider in pair:
            raise ValueError(f'duplicate {provider}/{name}')
        if inputs.setdefault(name, sample['inputSHA256']) != sample['inputSHA256']:
            raise ValueError(f'inputs differ for {name}')
        pair[provider] = sample
    if not pairs or len(pairs) != report['pairs']:
        raise ValueError('incomplete benchmark')
    for key, pair in pairs.items():
        if pair.keys() != set(PROVIDERS) or {s['firstInPair'] for s in pair.values()} != {True, False}:
            raise ValueError(f'unmatched pair: {key}')
    return pairs


def summarize(report, pairs):
    print(f"{report['started']}: {len(pairs)} pairs, {len({k[1] for k in pairs})} distinct tasks")
    tools = [pair for pair in pairs.values() if all('firstToolMs' in x for x in pair.values())]
    for provider in PROVIDERS:
        samples = [pair[provider] for pair in pairs.values()]
        grades = Counter(s['grade'] for s in samples)
        print(f"\n{provider} ({samples[0]['model']}): {sum(grades[g] for g in CORRECT)}/{len(samples)} correct; {dict(grades)}")
        for field in ('firstTokenMs', 'firstToolMs', 'totalMs'):
            values = sorted(s[field] for s in samples if field in s)
            if values:
                p95 = values[math.ceil(0.95 * len(values)) - 1]
                print(f'  {field} n={len(values)} median={median(values):g} p95={p95}')
        if tools:
            first_tool = median(pair[provider]['firstToolMs'] for pair in tools)
            print(f'  firstToolMs on {len(tools)} common tool pairs: median={first_tool:g}')
        usage = Counter()
        for s in samples:
            usage.update(s.get('usage', {}))
        print(f'  tokens: {dict(usage)}')
        print('  misses:', dict(Counter(s['scenario'] for s in samples if s['grade'] not in CORRECT)))
    deltas = [p['fireworks-ai']['totalMs'] - p['deepseek']['totalMs'] for p in pairs.values()]
    print(f'\nFaster total: DeepSeek {sum(d > 0 for d in deltas)}, Fireworks {sum(d < 0 for d in deltas)}, ties {deltas.count(0)}')
    print(f'Median paired difference (Fireworks − DeepSeek): {median(deltas):g} ms')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('--app', type=Path, help='also require the same executable SHA-256')
    args = parser.parse_args()
    try:
        report = json.loads((args.folder / 'result.json').read_text())
        summarize(report, validate(report, args.app))
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.error(str(error))
