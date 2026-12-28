"""Replay the two D-072 resampling directories; print the frozen 15-case decision table."""
from collections import defaultdict
import csv
from pathlib import Path
import random
from statistics import median
import sys


def rows(path):
    with path.open(encoding='utf-8') as stream:
        yield from csv.reader(stream, delimiter='\t')


REPO_CASES = ('linked-hash-map', 'linked-hash-set', 'bi-map')


def sequence(reference, short):
    for size in (('empty', 'one') if short else ('empty', 'one', 'scan')):
        for prefix in ('bi', 'ms'):
            for step in range(7):
                yield f'{prefix}-{size}', step
    if short:
        return
    for size in ('first', 'steady', 'active', 'grow'):
        for step in range(7):
            for prefix in ('map', 'set', 'pq', 'map-clear', 'set-clear'):
                yield f'{prefix}-{size}', step
    for name in reference:
        if name.startswith(('i32-', 'i64-')):
            for step in range(6):
                yield name, step
    for name in REPO_CASES:
        for step in range(1, 8):
            yield name, step


def collect(root, rounds, short, reference):
    expected = list(sequence(reference, short))
    elapsed, host, slices, used, ok = map(int, next(rows(root / 'control.tsv')))
    if ok or used or min(host, slices) < 200000 or max(host, slices) * 10000 < elapsed:
        raise ValueError('failed short-lived competitor control')
    windows = {}
    accepted = []
    for i, j, order, duration, total, slices, child, flag in rows(root / 'windows.tsv'):
        other = max(int(total), int(slices)) - int(child)
        good = 0 <= other and other * 10000 < int(duration)
        if (i, j) in windows or good != bool(int(flag)) or sorted(order.split(',')) != ['fixed', 'retained']:
            raise ValueError('invalid window')
        windows[i, j] = order.split(',')
        if good:
            accepted.append((i, j))
    if [int(i) for i, _ in accepted] != list(range(rounds)):
        raise ValueError('missing or duplicated accepted pair')
    seen = defaultdict(list)
    samples = defaultdict(list)
    for i, j, arm, case, step, ns, value, gc, delta in rows(root / 'raw.tsv'):
        if value != reference[case] or int(ns) <= 0 or (gc and int(gc) < 0):
            raise ValueError('incorrect result')
        if (case, int(step)) != expected[len(seen[i, j]) % len(expected)]:
            raise ValueError('missing, repeated or reordered batch')
        seen[i, j].append(arm)
        if int(step) >= 2 or case in REPO_CASES:
            samples[i, j, arm, case].append(int(ns))
    if seen.keys() != windows.keys():
        raise ValueError('unbound observations')
    for key, (first, second) in windows.items():
        if seen[key] != [first] * len(expected) + [second] * len(expected):
            raise ValueError('incomplete or reordered window')
    return lambda case: [(samples[i, j, 'fixed', case], samples[i, j, 'retained', case]) for i, j in accepted]


def estimate(pairs):
    left = median(x for a, _ in pairs for x in a)
    right = median(x for _, b in pairs for x in b)
    return left, right, right / left


def interval(groups):
    rng = random.Random(7201)
    ratios = sorted(estimate([pair for g in groups for pair in rng.choices(g, k=len(g))])[2] for _ in range(2000))
    return ratios[50], ratios[-51]


def main(root):
    ref = Path(__file__).resolve().parents[3] / 'evidence/p2/p2-01-collection-d072'
    reference = {r[3]: r[4] for r in rows(ref / 'inproc.tsv') if r[0] == 'finalready'}
    names = [r[1] for r in rows(ref / 'pooled.tsv') if r[0] == 'retained']
    if len(set(names)) != 15 or len(names) != 15:
        raise ValueError('reference case set changed')
    first = collect(root / 'fresh/run', 81, False, reference)
    extra = collect(root / 'extra/run', 512, True, reference)
    writer = csv.writer(sys.stdout, delimiter='\t', lineterminator='\n')
    writer.writerow('case pairs samples fixed_ns retained_ns ratio lower95 upper95 decision'.split())
    passed = True
    for name in names:
        groups = [first(name)]
        if name in ('bi-empty', 'bi-one'):
            groups.append(extra(name))
        pairs = sum(groups, [])
        count = 7 if name in REPO_CASES else 4 if name == 'i32-bm-iter' else 5
        if not all(len(a) == len(b) == count for a, b in pairs):
            raise ValueError(name)
        left, right, ratio = estimate(pairs)
        low, high = interval(groups)
        decision = 'pass' if high <= 1.05 else 'fail' if low > 1.05 else 'partial'
        writer.writerow([name, len(pairs), count * len(pairs), left, right, ratio, low, high, decision])
        passed &= decision == 'pass'
    return 0 if passed else 1


if __name__ == '__main__':
    sys.exit(main(Path(sys.argv[1])))
