"""D-076: run from a verified D-075 bundle under the NUMA lock; check against its strict process run."""

import argparse
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import time

from collection_measure import (POLICY, QUEUE as ARMS, add_origins, inputs, process_medians, round_idle,
                                sample_lines, verify_origins, workload)
from collection_worker import digest, require
from d072.paired import BIND, LOAD, NUMA, child_us, measure


ORDERS = ('0132', '1203', '2310', '3021')
CLOCK = Path('/sys/devices/system/cpu/cpu12/cpufreq/scaling_cur_freq')
KHZ = 3_600_000
TOLERANCE = KHZ // 100
WARM_NS = 150_000_000
ROUNDS = 12
ATTEMPTS = 36
PROTOCOL = 'start-v2'


def read_clock():
    frequency = int(CLOCK.read_text())
    require(frequency > 0, 'CPU frequency unavailable')
    return frequency


def sample(arm):
    cmd = BIND + LOAD + ['lib', 'bin/generic', 'collection', 'inproc', 'priority-queue', arm, '24']
    # Include intermediate readings so the start sample does not average in the
    # previous idle interval. No benchmark code runs in this window.
    start = time.thread_time_ns()
    trace = []
    for step in range(1, 6):
        deadline = start + WARM_NS * step // 5
        while time.thread_time_ns() < deadline:
            sum(range(20000))
        trace.append(read_clock())
    warm = time.thread_time_ns() - start
    lines = subprocess.check_output(cmd, timeout=30, text=True).splitlines()
    after = read_clock()
    return {'arm': arm, 'warm_ns': warm, 'warm_khz': trace, 'before': trace[-1], 'after': after, 'lines': lines}


def decode(row, arm, checksum):
    require(row['arm'] == arm and type(row['warm_ns']) is int and row['warm_ns'] >= WARM_NS, 'order or warmup')
    trace = row['warm_khz']
    require(len(trace) == 5 and trace[-1] == row['before'] and all(type(v) is int and v > 0 for v in trace),
            'warmup trace')
    return sample_lines('priority-queue', arm, '24', checksum, row['lines'])


def qualify(record, index, checksum):
    require(record['round'] == index and len(record['arms']) == 4, 'missing arm or wrong round')
    idle = round_idle(record['cpu'])
    require(record['cpu'][3] >= sum(row['warm_ns'] for row in record['arms']) // 1000, 'missing warmup charge')
    starts = []
    times = {}
    for pos, digit in enumerate(ORDERS[index % 4]):
        arm = ARMS[int(digit)]
        row = record['arms'][pos]
        times[arm] = decode(row, arm, checksum)
        starts.append(row['before'])
        for freq in (row['before'], row['after']):
            require(type(freq) is int and freq > 0, 'missing frequency')
    stable = all(abs(freq - KHZ) <= TOLERANCE for freq in starts)
    return bool(idle and stable and max(starts) - min(starts) <= TOLERANCE), times


def collect(output, bound, checksum):
    output.mkdir()
    os.sched_setaffinity(0, {12})
    policy = subprocess.check_output(BIND + NUMA + ['--show'], text=True, timeout=10)
    require(POLICY <= set(map(str.strip, policy.splitlines())), 'binding failed')
    (output / 'inputs.json').write_text(json.dumps({'files': bound, 'policy': policy, 'protocol': PROTOCOL}))
    index = 0
    with (output / 'attempts.jsonl').open('x') as log:
        for attempt in range(ATTEMPTS):
            rows = []

            def run():
                start = child_us()
                for digit in ORDERS[index % 4]:
                    rows.append(sample(ARMS[int(digit)]))
                # The integer warmup is part of the controller, not a competing task.
                return child_us() - start + sum(row['warm_ns'] for row in rows) // 1000

            record = {'attempt': attempt, 'round': index, 'arms': rows, 'cpu': measure(run)}
            accepted, _ = qualify(record, index, checksum)
            record['accepted'] = accepted
            print(json.dumps(record), file=log, flush=True)
            if accepted:
                index += 1
                if index == ROUNDS:
                    break
    require(index == ROUNDS, f'only {index} complete rounds')


def replay(output, bound, checksum):
    meta = json.loads((output / 'inputs.json').read_text())
    require(meta['protocol'] == PROTOCOL and meta['files'] == bound, 'wrong protocol or inputs')
    require(POLICY <= set(map(str.strip, meta['policy'].splitlines())), 'wrong NUMA policy')
    times = {arm: [] for arm in ARMS}
    exits = {arm: [] for arm in ARMS}
    index = 0
    with (output / 'attempts.jsonl').open() as log:
        for attempt, line in enumerate(log):
            record = json.loads(line)
            require(attempt < ATTEMPTS and record['attempt'] == attempt and index < ROUNDS, 'attempt sequence')
            accepted, batch = qualify(record, index, checksum)
            require(accepted is record['accepted'], 'incorrect round verdict')
            if accepted:
                for arm in ARMS:
                    times[arm].extend(batch[arm])
                for row in record['arms']:
                    exits[row['arm']].append(row['after'])
                index += 1
    require(index == ROUNDS, 'incomplete measurement')
    for arm, values in exits.items():
        print('exit_khz', arm, min(values), median(values), max(values))
    return {arm: median(values) for arm, values in times.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('collect', 'check'))
    parser.add_argument('output', type=Path)
    parser.add_argument('--strict', type=Path, required=True)
    add_origins(parser)
    args = parser.parse_args()
    if args.action == 'check':
        require(args.output.resolve() == (args.strict / 'start-v2').resolve(), 'unbound queue output')
        verify_origins(args.strict, args.origins, 'strict.sha256')
    bound = inputs()
    _, _, checksum = workload('priority-queue')
    process = process_medians(args.strict, 'priority-queue')
    for arm in ARMS:
        bound[arm] = digest(args.strict / arm / 'result.json')
    if args.action == 'collect':
        collect(args.output, bound, checksum)
    inside = replay(args.output, bound, checksum)
    print('inproc_ns', inside)
    if args.action == 'check':
        passed = True
        for control in ('std', 'std-heap'):
            for arm in ('oros', 'natural'):
                ratios = process[arm] / process[control], inside[arm] / inside[control]
                print(arm, control, *ratios)
                if control == 'std' and max(ratios) > 1:
                    passed = False
        if not passed:
            raise SystemExit(1)


if __name__ == '__main__':
    main()
