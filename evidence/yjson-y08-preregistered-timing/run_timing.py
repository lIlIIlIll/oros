"""Run the preregistered Y08 v2 protocol inside the pinned Linux image."""
import csv
import ctypes
from fractions import Fraction
from hashlib import file_digest
import json
import math
import os
from pathlib import Path
from statistics import median
import subprocess
import sys

CPU, NODE, MAX_ATTEMPTS = 36, 1, 5
ENV = {
    'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LC_ALL': 'C',
    'LD_LIBRARY_PATH': '/bench/bundle/lib',
    'TMPDIR': '/bench/out/tmp', 'TMP': '/bench/out/tmp', 'TEMP': '/bench/out/tmp',
}
LANES = {
    'value': ('value', ('parse-memory', 'parse-stream', 'render-memory', 'render-stream')),
    'typed-dom': ('typed', ('typed-parse', 'typed-render', 'dom-parse', 'dom-render')),
    'native': ('native', ('custom-parse', 'yyjson-parse')),
    'exact': ('value', ('parse-exact-memory', 'parse-exact-stream')),
}
BUNDLE = Path('/bench/bundle')
INPUT = Path('/bench/control')
OUTPUT = Path('/bench/out')
SAMPLE_HEADER = ('case', 'mode', 'input_sha256', 'pair', 'position', 'variant', 'repetitions',
                 'nanoseconds', 'input_checksum', 'work_checksum')
ALLOC_HEADER = ('fixture', 'mode', 'baseline_bytes_per_doc', 'candidate_bytes_per_doc',
                'input_checksum', 'work_checksum')
CASE_HEADER = ('surface', 'fixture', 'mode', 'baseline_ns', 'candidate_ns', 'ratio',
               'baseline_cv', 'candidate_cv', 'verdict')
LEDGER_HEADER = ('attempt', 'observations', 'status', 'max_ratio', 'max_cv', 'noisy_cases')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open('rb') as stream:
        return file_digest(stream, 'sha256').hexdigest()


def read_table(path, header):
    with path.open(newline='') as stream:
        rows = csv.reader(stream, delimiter='\t')
        require(tuple(next(rows)) == header, f'{path.name}: header mismatch')
        records = list(rows)
    require(all(len(row) == len(header) for row in records), f'{path.name}: malformed row')
    return records


def write_table(path, header, rows):
    with path.open('x', newline='') as stream:
        out = csv.writer(stream, delimiter='\t', lineterminator='\n')
        out.writerow(header)
        out.writerows(rows)


def check_bundle():
    for name, expected in (
        ('SOURCE-COMMIT', '61e1bf628947ed160dcbb1fabcfb61fad7da3250'),
        ('RELEASE-ARCHIVE', '9125201d0978f8ee2c97f1c376477827b616bc69f3159863f4e5c902c0fdbfae'),
        ('RELEASE-ANCHOR', '7911f6083b1ff61122280b64928eba52a6500ff3d7223f17c69bf280b9d79c92'),
    ):
        require((BUNDLE / name).read_text().strip() == expected, f'{name} mismatch')
    manifest = BUNDLE / 'SHA256SUMS'
    require(digest(manifest) == '82ef4c35e32b1a26d42fc20da0f7e41ab1fdb22c75254225320050179c8865cc',
            'workload manifest mismatch')
    subprocess.run(['sha256sum', '--quiet', '--strict', '-c', 'SHA256SUMS'], cwd=BUNDLE, check=True, env=ENV)
    require(digest(Path('/lib64/ld-linux-x86-64.so.2')) == digest(BUNDLE / 'lib/ld-linux-x86-64.so.2'),
            'active loader mismatch')


def bind():
    require(os.uname().machine == 'x86_64', 'requires Linux x86_64 syscall ABI')
    os.sched_setaffinity(0, {CPU})
    libc = ctypes.CDLL(None, use_errno=True)
    libc.syscall.restype = ctypes.c_long
    # x86_64 Linux set_mempolicy(238), MPOL_BIND=2; the narrow mask names node 1 only.
    mask = ctypes.c_ulong(1 << NODE)
    if libc.syscall(ctypes.c_long(238), ctypes.c_int(2), ctypes.byref(mask), ctypes.c_ulong(64)) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))
    binding()


def binding():
    require(os.sched_getaffinity(0) == {CPU}, f'must run on CPU {CPU}')
    policies = {line.split()[1] for line in Path('/proc/self/numa_maps').read_text().splitlines()}
    require(f'bind:{NODE}' in policies, 'inherited process NUMA bind not observed')


def host_counters(path):
    binding()
    siblings = Path(f'/sys/devices/system/cpu/cpu{CPU}/topology/thread_siblings_list').read_text().strip()
    require(siblings == '36,84', 'unexpected SMT sibling map')
    stats = [line for line in Path('/proc/stat').read_text().splitlines() if line.startswith(('cpu36 ', 'cpu84 '))]
    require(len(stats) == 2, 'missing CPU/SMT counters')
    pressure = Path('/proc/pressure/cpu').read_text().splitlines()
    require(len(pressure) == 2 and all(line.startswith(('some ', 'full ')) for line in pressure), 'missing CPU PSI')
    path.write_text('\n'.join([f'bound_cpu {CPU}', f'bound_memory_node {NODE}', f'smt {siblings}', *stats, *pressure]) + '\n')


def cv_squared(values):
    n, total = len(values), sum(values)
    return Fraction(n * (n * sum(x*x for x in values) - total*total), (n-1) * total*total)


def verdict(ratio, cv2):
    if ratio is not None and ratio > Fraction(21, 20):
        return 'regression'
    if cv2 > Fraction(1, 400):
        return 'noisy'
    return 'candidate-only' if ratio is None else 'within'


def attempt_status(verdicts):
    if 'regression' in verdicts:
        return 'regression'
    if 'noisy' in verdicts:
        return 'noisy'
    require(verdicts.count('within') == 20 and verdicts.count('candidate-only') == 2, 'bad case inventory')
    return 'pass'


def next_action(status, number):
    require(1 <= number <= MAX_ATTEMPTS, 'attempt number exceeds cap')
    return 'retry' if status == 'noisy' and number < MAX_ATTEMPTS else 'stop'


def classify(now, old, lane):
    _, modes = LANES[lane]
    names = ('exact',) if lane == 'exact' else ('small', 'edges')
    cases = [(name, mode) for name in names for mode in modes]
    reference = read_table(old / f'{lane}-samples.tsv', SAMPLE_HEADER)
    rows = read_table(now / lane / 'samples.tsv', SAMPLE_HEADER)
    fixtures = {name: digest(now / lane / f'{name}.json') for name in names}
    groups = {(name, mode): {'baseline': [], 'candidate': []} for name, mode in cases}
    schedule = []
    for turn in range(11):
        rotation = turn % len(cases)
        traversal = cases[rotation:] + cases[:rotation]
        order = ('candidate',) if lane == 'exact' else ('baseline', 'candidate')
        if turn % 2:
            traversal.reverse()
            order = order[::-1]
        for name, mode in traversal:
            for position, variant in enumerate(order, 1):
                schedule.append((name, mode, fixtures[name], str(turn+1), str(position), variant, '48'))
    require(len(rows) == len(reference) == len(schedule), f'{lane}: incomplete schedule')
    for row, prior, planned in zip(rows, reference, schedule, strict=True):
        require(tuple(row[:7]) == planned and row[:7] == prior[:7] and row[8:] == prior[8:],
                f'{lane}: schedule, fixture, input or work guard mismatch')
        n = int(row[7])
        require(n > 0, f'{lane}: invalid duration')
        groups[tuple(row[:2])][row[5]].append(n)
    for (name, mode), data in groups.items():
        base, cand = data['baseline'], data['candidate']
        require(len(cand) == 11 and len(base) == (0 if lane == 'exact' else 11), f'{lane}: incomplete case')
        cvb, cvc = cv_squared(base) if base else None, cv_squared(cand)
        b, c = median(base) if base else None, median(cand)
        ratio = Fraction(c, b) if b is not None else None
        status = verdict(ratio, max(cvb or 0, cvc))
        yield (lane, name, mode, b, c, ratio, cvb, cvc, status)


def summarize(now, reference):
    records = [row for lane in LANES for row in classify(now, reference, lane)]
    require(len(records) == 22, 'case inventory incomplete')
    def fmt(v):
        return '-' if v is None else f'{float(v):.12f}'
    write_table(now / 'cases.tsv', CASE_HEADER, (
        (*r[:3], fmt(Fraction(r[3], 48) if r[3] is not None else None), fmt(Fraction(r[4], 48)), fmt(r[5]),
         fmt(math.sqrt(r[6]) if r[6] is not None else None), fmt(math.sqrt(r[7])), r[8]) for r in records))
    labels = [r[-1] for r in records]
    noisy = sum(max(r[6] or 0, r[7]) > Fraction(1, 400) for r in records)
    return attempt_status(labels), fmt(max(r[5] for r in records if r[5] is not None)), fmt(math.sqrt(max(
        max(r[6] or 0, r[7]) for r in records))), noisy


def allocate(now):
    child_env = {**ENV, 'cjHeapSize': '128mb'}
    records = []
    for fixture in ('small', 'edges'):
        for mode in ('alloc-memory', 'alloc-stream'):
            arms = []
            for binary in ('value-base', 'value-candidate'):
                stem = now / f'{fixture}-{mode}-{binary}'
                raw = stem.with_suffix('.stdout')
                with raw.open('xb') as stdout, stem.with_suffix('.stderr').open('xb') as stderr:
                    subprocess.run([str(BUNDLE / 'bin' / binary), mode,
                                    str(now / 'value' / f'{fixture}.json'), '48'],
                                   cwd=BUNDLE, env=child_env, check=True, timeout=20, stdout=stdout, stderr=stderr)
                tag, count, size, initial, work = raw.read_text().strip().split('\t')
                require((tag, count) == (mode, '48') and int(size) == 274432*48, 'unexpected allocation witness')
                arms.append((initial, work))
            require(arms[0] == arms[1], 'allocation work guard mismatch')
            records.append((fixture, mode, '274432', '274432', *arms[0]))
    path = now / 'allocation.tsv'
    write_table(path, ALLOC_HEADER, records)
    require(path.read_bytes() == (INPUT / 'reference/allocation.tsv').read_bytes(), 'allocation reference mismatch')


def count_partial(now):
    total = 0
    for lane in LANES:
        path = now / lane / 'samples.tsv'
        if path.is_file():
            with path.open('rb') as stream:
                total += max(0, sum(1 for line in stream if line.endswith(b'\n')) - 1)
    return total


def collect(now):
    check_bundle()
    host_counters(now / 'host-before.txt')
    (now / 'benchmark-env.json').write_text(json.dumps({**ENV, 'cjHeapSize': '128mb'}, sort_keys=True) + '\n')
    for lane, (name, _) in LANES.items():
        arms = [BUNDLE / 'bin' / f'{name}-candidate']
        if lane != 'exact':
            arms.insert(0, BUNDLE / 'bin' / f'{name}-base')
        with (now / f'{lane}.log').open('x') as log:
            subprocess.run([sys.executable, '-I', '-B', INPUT / 'flush_samples.py', *arms, now / lane,
                            '--repetitions', '48', '--surface', 'value-exact' if lane == 'exact' else lane,
                            '--cpu', str(CPU)], cwd=BUNDLE, env=ENV, check=True, timeout=600,
                           stdout=log, stderr=subprocess.STDOUT)
    host_counters(now / 'host-after.txt')
    check_bundle()
    return summarize(now, INPUT / 'reference')


def main():
    require(os.environ == ENV, 'controller environment not exactly the allowlist')
    bind()
    out = OUTPUT / 'timing'
    out.mkdir(mode=0o700, exist_ok=False)
    with (out / 'attempts.tsv').open('x', newline='', buffering=1) as stream:
        ledger = csv.writer(stream, delimiter='\t', lineterminator='\n')
        ledger.writerow(LEDGER_HEADER)
        for number in range(1, MAX_ATTEMPTS+1):
            now = out / f'attempt-{number:02}'
            now.mkdir(mode=0o700)
            ratio = cv = noisy = '-'
            try:
                status, ratio, cv, noisy = collect(now)
                if status == 'pass':
                    allocate(now)
            except BaseException:
                ledger.writerow((number, count_partial(now), 'invalid', ratio, cv, noisy))
                raise
            ledger.writerow((number, 462, status, ratio, cv, noisy))
            print(f'COHORT {number} {status} ratio={ratio} cv={cv}', flush=True)
            if next_action(status, number) == 'stop':
                break
    write_table(out / 'verdict.tsv', ('scope', 'value'), (
        ('timing', status), ('attempts', number), ('accepted-attempt', number if status == 'pass' else '-')))
    return 0 if status == 'pass' else 2


if __name__ == '__main__':
    raise SystemExit(main())
