"""D076-R1: run from a verified single-type bundle in a delegated scope under the NUMA lock."""
import argparse
import csv
import hashlib
import json
import math
import os
from pathlib import Path
from statistics import median
import subprocess
import sys

from collection_worker import ATTEMPTS, digest, isolated, require
from d072.paired import BIND, LOAD, NUMA, await_idle, child_us, measure


QUEUE = ('oros', 'std', 'std-heap', 'natural')
MAP = ('oros', 'std')
POLICY = {'policy: bind', 'physcpubind: 12', 'membind: 0'}
FILES = ('bin/generic', 'verified.tsv', 'collection_measure.py', 'collection_worker.py',
         'd072/paired.py', 'queue_frequency.py', 'runtime.sha256')


def inputs():
    bound = {path: digest(path) for path in FILES}
    require(Path('strict.sha256').read_text().splitlines() == [f'{v}  {k}' for k, v in bound.items()],
            'strict input mismatch')
    return bound


def add_origins(parser):
    parser.add_argument('--origins', nargs=3, metavar=('MANIFEST', 'TRUSTED_SHA256', 'TYPE/RUN'),
                        help='required for check; use the digest from the approved receipt')


def verify_origins(folder, origins, strict):
    # A lost penultimate tick can look like a legal exit interval. Authenticate the
    # complete run, not just the worker payload referenced by each accounting row.
    require(origins, 'check requires --origins MANIFEST TRUSTED_SHA256 TYPE/RUN')
    manifest, expected, prefix = origins
    data = Path(manifest).read_bytes()
    require(hashlib.sha256(data).hexdigest() == expected, 'untrusted origins manifest')
    parts = prefix.split('/')
    require(len(parts) == 2 and all(p not in ('', '.', '..') for p in parts), 'invalid run prefix')
    entries = {}
    for line in data.decode('utf-8').splitlines():
        checksum, name = line.split('  ', 1)
        require(name not in entries, 'duplicate origin')
        entries[name] = checksum
    require(entries.get(parts[0] + '/strict.sha256') == digest(strict), 'wrong bundle origin')
    selected = {name.removeprefix(prefix + '/'): value for name, value in entries.items()
                if name.startswith(prefix + '/')}
    require('inputs.json' in selected, 'missing run origin')
    for path in folder.rglob('*'):
        require(not path.is_symlink(), 'unexpected link in run')
        if path.is_dir():
            continue
        name = path.relative_to(folder).as_posix()
        require(path.is_file() and selected.pop(name, None) == digest(path), f'origin mismatch: {name}')
    require(not selected, 'missing run files')


def workload(case):
    arms, count = (QUEUE, '24') if case == 'priority-queue' else (MAP, '48')
    with open('verified.tsv') as f:
        rows = [r for r in csv.DictReader(f, delimiter='\t') if r['case'] == case]
    require(len(rows) == len(arms) and {r['variant'] for r in rows} == set(arms), 'missing or duplicate arm')
    require({r['iters'] for r in rows} == {count} and len({r['checksum'] for r in rows}) == 1,
            'unequal workload or checksum')
    return arms, count, rows[0]['checksum']


def sample_lines(case, arm, count, checksum, lines):
    require(len(lines) == 7, 'incomplete batch sequence')
    times = []
    for i, line in enumerate(lines, 1):
        fields = line.split('\t')
        require(len(fields) == 7 and fields[:5] == ['inproc', case, arm, count, str(i)], 'wrong batch')
        require(fields[6] == checksum and int(fields[5]) > 0, 'checksum or duration mismatch')
        times.append(int(fields[5]))
    return times


def round_idle(counters):
    elapsed, root, slices, measured, idle = counters
    require(all(type(v) is int for v in counters), 'invalid CPU counters')
    require(elapsed > 0 and min(root, slices) >= 0 and measured > 0, 'invalid CPU counters')
    other = max(root, slices) - measured
    require(idle == int(0 <= other and other * 10000 < elapsed), 'inconsistent CPU verdict')
    return bool(idle)


def batches(folder, case, collect):
    arms, count, checksum = workload(case)
    times = {arm: [] for arm in arms}
    index = 0
    with (folder / 'rounds.jsonl').open('x' if collect else 'r') as log:
        for attempt in range(18):
            order = arms if index % 2 == 0 else arms[::-1]
            if collect:
                rows = []

                def run():
                    start = child_us()
                    for arm in order:
                        cmd = BIND + LOAD + ['lib', 'bin/generic', 'collection', 'inproc', case, arm, count]
                        rows.append(subprocess.check_output(cmd, text=True, timeout=60).splitlines())
                    return child_us() - start

                counters = measure(run)
                print(json.dumps([attempt, index, counters, rows]), file=log, flush=True)
            else:
                number, current, counters, rows = json.loads(log.readline())
                require((number, current) == (attempt, index), 'round sequence')
            require(len(rows) == len(order), 'missing arm')
            batch = {a: sample_lines(case, a, count, checksum, r) for a, r in zip(order, rows)}
            if round_idle(counters):
                for arm in arms:
                    times[arm].extend(batch[arm])
                index += 1
                if index == 9:
                    break
        require(index == 9 and (collect or not log.readline()), 'wrong round count')
    return {arm: median(values) for arm, values in times.items()}


def process_command(case, arm, count):
    return NUMA + ['--membind=0'] + LOAD + ['lib', 'bin/generic', 'collection', case, arm, count]


def unpack(path, command):
    data = json.loads(path.read_text())
    require(len(data['benchmarks']) == 1, 'unexpected benchmark count')
    bench = data['benchmarks'][0]
    for run in bench['runs']:
        meta = {**data.get('metadata', {}), **bench.get('metadata', {}), **run.get('metadata', {})}
        require(meta['cpu_affinity'] == '12' and meta['command'].split() == command, 'process binding')
        require(meta['perf_version'] == '2.10.0' and meta['unit'] == 'second', 'unexpected pyperf')
        yield meta['date'], meta['loops'], run.get('warmups', []), run.get('values', [])


def verify_worker(folder, index, command, run):
    records = (folder / f'{index}.jsonl').read_text().splitlines()
    require(1 <= len(records) <= ATTEMPTS, 'worker attempt count')
    for attempt, line in enumerate(records):
        row = json.loads(line)
        require(row['attempt'] == attempt, 'worker sequence')
        points = row['cpu']
        ok = isolated(points)
        require(row['elapsed_ns'] == points[-1][0] - points[0][0], 'truncated window')
        require(ok is row['accepted'] and ok == (attempt == len(records) - 1), 'wrong worker verdict')
        path = folder / f'{index}-{attempt}.json'
        require(row['sha256'] == digest(path), 'worker digest mismatch')
        raw, = unpack(path, command)
        if ok:
            require(raw == run, 'worker result mismatch')


def process_medians(folder, case):
    arms, count, checksum = workload(case)
    meta = json.loads((folder / 'inputs.json').read_text())
    require(meta['files'] == inputs() and meta['case'] == case, 'process inputs')
    require(POLICY <= set(map(str.strip, meta['policy'].splitlines())), 'wrong NUMA policy')
    results = {}
    for arm in arms:
        directory = folder / arm
        require((directory / 'checksum').read_text().splitlines() == ['\t'.join((case, arm, count, checksum))],
                'wrong process checksum')
        cmd = process_command(case, arm, count)
        runs = list(unpack(directory / 'result.json', cmd))
        require(len(runs) == 41 and not runs[0][3], 'expected calibration and 40 workers')
        require(len(list(directory.glob('*.jsonl'))) == len(runs), 'worker count')
        for i, run in enumerate(runs):
            verify_worker(directory, i, cmd, run)
        require(all(len(r[2]) == 1 and len(r[3]) == 3 for r in runs[1:]), 'wrong warmup or sample count')
        values = [v for run in runs for v in run[3]]
        require(all(math.isfinite(v) and v > 0 for v in values), 'invalid samples')
        results[arm] = median(values) * 1000
    return results


def collect(folder, case):
    bound = inputs()
    subprocess.run(['sha256sum', '-c', '--quiet', 'runtime.sha256'], check=True, timeout=30)
    policy = subprocess.check_output(BIND + NUMA + ['--show'], text=True, timeout=10)
    require(POLICY <= set(map(str.strip, policy.splitlines())), 'binding failed')
    folder.mkdir()
    (folder / 'inputs.json').write_text(json.dumps({'files': bound, 'case': case, 'policy': policy}))
    arms, count, checksum = workload(case)
    await_idle()
    batches(folder, case, True)
    for arm in arms:
        directory = folder / arm
        directory.mkdir()
        await_idle()
        cmd = process_command(case, arm, count)
        env = dict(os.environ, OROS_WORKERS=str(directory), PYTHONPATH=str(Path('site').resolve()))
        subprocess.run([sys.executable, '-B', '-m', 'pyperf', 'command', '--affinity=12', '--rigorous',
                        '--python=./collection_worker.py', '--inherit-environ=OROS_WORKERS',
                        '-o', str(directory / 'result.json'), '--', *cmd], env=env, check=True, timeout=300)
        result = subprocess.check_output(BIND + cmd[len(NUMA) + 1:], text=True, timeout=60)
        (directory / 'checksum').write_text(result)
        require(result.splitlines() == ['\t'.join((case, arm, count, checksum))], 'wrong checksum')
    require(inputs() == bound, 'input changed during collection')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('collect', 'check'))
    parser.add_argument('case', choices=('priority-queue', 'multi-map'))
    parser.add_argument('output', type=Path)
    add_origins(parser)
    args = parser.parse_args()
    if args.action == 'collect':
        collect(args.output, args.case)
    else:
        verify_origins(args.output, args.origins, 'strict.sha256')
    process = process_medians(args.output, args.case)
    inside = batches(args.output, args.case, False)
    print('process_ms', process, 'original_inproc_ns', inside)
    if args.case == 'priority-queue':
        # The working directory may contain a historical, pre-verification launcher.
        queue = Path(__file__).with_name('queue_frequency.py')
        command = [sys.executable, '-B', str(queue), args.action, str(args.output / 'start-v2'),
                   '--strict', str(args.output)]
        if args.action == 'check':
            command.extend(['--origins', *args.origins])
        subprocess.run(command, check=True, timeout=180)
    if args.case == 'multi-map':
        ratios = process['oros'] / process['std'], inside['oros'] / inside['std']
        print('multi-map', *ratios)
        if args.action == 'check' and max(ratios) > 1:
            raise SystemExit(1)


if __name__ == '__main__':
    main()
