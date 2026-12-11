"""Measure paired integer paths or the candidate-only exact-number workload."""
import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess


MODES = ('parse-memory', 'parse-stream', 'render-memory', 'render-stream')
TYPED_DOM_MODES = ('typed-parse', 'typed-render', 'dom-parse', 'dom-render')
NATIVE_MODES = ('custom-parse', 'yyjson-parse')
SAMPLES = {
    'small': [((i * 61) % 131) - 65 for i in range(4096)],
    'edges': [-(1 << 63), (1 << 63) - 1, (1 << 53) + 1, -(1 << 53) - 1] * 1024,
}
EXACT_TOKENS = ('-0.0', '1.0000000000000001', '1E+003', '1e-0007',
                '9223372036854775808', '-9223372036854775809', '123456789123456789.0123', '5e-324')
EXACT_MODES = ('parse-exact-memory', 'parse-exact-stream')
SURFACES = {
    'value': MODES, 'typed-dom': TYPED_DOM_MODES, 'native': NATIVE_MODES, 'value-exact': EXACT_MODES,
}
# Predeclared before timings: ratio <= 1.05, both process CVs <= 5%.
MAX_RATIO = MAX_CV = 0.05


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('baseline', type=Path, nargs='?')
    cli.add_argument('candidate', type=Path)
    cli.add_argument('new_result_directory', type=Path)
    cli.add_argument('--repetitions', type=int, default=48)
    cli.add_argument('--surface', choices=SURFACES, default='value')
    cli.add_argument('--cpu', type=int, help='one allowed CPU for every pair')
    args = cli.parse_args()
    if args.repetitions < 1:
        cli.error('repetitions must be positive')
    exact = args.surface == 'value-exact'
    if exact == (args.baseline is not None):
        cli.error('omit the baseline for value-exact; all other surfaces require it')
    binaries = {name: path.resolve(strict=True) for name, path in (
        ('baseline', args.baseline), ('candidate', args.candidate)) if path is not None}
    out = args.new_result_directory.resolve()
    out.mkdir(mode=0o700)
    fixtures = {}
    data_sets = {'exact': ('[' + ','.join(EXACT_TOKENS * 512) + ']').encode()} if exact else {
        name: json.dumps(values, separators=(',', ':')).encode() for name, values in SAMPLES.items()}
    for name, data in data_sets.items():
        path = out / f'{name}.json'
        path.write_bytes(data)
        fixtures[name] = (path, hashlib.sha256(data).hexdigest())
    case_keys = [(data, mode) for data in fixtures for mode in SURFACES[args.surface]]
    env = {**os.environ, 'cjHeapSize': '128mb'}
    allowed = os.sched_getaffinity(0)
    cpu = min(allowed) if args.cpu is None else args.cpu
    if cpu not in allowed:
        cli.error('--cpu must be in the current CPU affinity mask')
    samples = {case: {variant: [] for variant in binaries} for case in case_keys}
    checksums = {}
    with (out / 'samples.tsv').open('x', newline='') as file:
        table = csv.writer(file, delimiter='\t', lineterminator='\n')
        table.writerow(('case', 'mode', 'input_sha256', 'pair', 'position', 'variant', 'repetitions',
                        'nanoseconds', 'input_checksum', 'work_checksum'))
        for pair in range(11):
            rotation = pair % len(case_keys)
            cases = case_keys[rotation:] + case_keys[:rotation]
            if pair % 2:
                cases.reverse()
            for case in cases:
                name, mode = case
                path, sha = fixtures[name]
                order = reversed(binaries) if pair % 2 else binaries
                for position, variant in enumerate(order, 1):
                    command = ['taskset', '-c', str(cpu), binaries[variant], mode, path, str(args.repetitions)]
                    mode_text, count, nanos, initial, work = subprocess.check_output(
                        command, env=env, text=True, timeout=20).strip().split('\t')
                    if (mode_text != mode or int(count) != args.repetitions or int(nanos) <= 0 or
                            checksums.setdefault(case, (initial, work)) != (initial, work)):
                        raise ValueError(f'{case}: unequal work or invalid measurement')
                    samples[case][variant].append(int(nanos) / args.repetitions)
                    table.writerow((name, mode, sha, pair + 1, position, variant,
                                    count, nanos, initial, work))
    with (out / 'summary.tsv').open('x', newline='') as file:
        table = csv.writer(file, delimiter='\t', lineterminator='\n')
        table.writerow(('case', 'mode', 'baseline_ns', 'candidate_ns', 'candidate_ratio',
                        'baseline_cv', 'candidate_cv', 'verdict'))
        for (name, mode), variants in samples.items():
            right = variants['candidate']
            if exact:
                cv = statistics.stdev(right) / statistics.mean(right)
                table.writerow((name, mode, '', f'{statistics.median(right):.1f}', '', '', f'{cv:.4f}',
                                'noisy' if cv > MAX_CV else 'candidate-only'))
                continue
            left = variants['baseline']
            a, b = statistics.median(left), statistics.median(right)
            ratio = b / a
            cv = [statistics.stdev(series) / statistics.mean(series) for series in (left, right)]
            verdict = 'noisy' if max(cv) > MAX_CV else ('regression' if ratio > 1 + MAX_RATIO else 'within')
            table.writerow((name, mode, f'{a:.1f}', f'{b:.1f}', f'{ratio:.3f}',
                            *(f'{value:.4f}' for value in cv), verdict))
    print((out / 'summary.tsv').read_text(), end='')


if __name__ == '__main__':
    main()
