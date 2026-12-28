"""D-072 Linux host: run from the verified fixed/retained binary bundle under the NUMA lock."""
import csv
import os
from pathlib import Path
import random
import resource
import subprocess
import sys
import time

ROOT = Path('/sys/fs/cgroup')
LOAD = ['lib/ld-linux-x86-64.so.2', '--library-path']
NUMA = LOAD + ['lib', 'bin/numactl']
BIND = NUMA + ['--physcpubind=12', '--membind=0']


def cpu(path):
    fields = dict(line.split() for line in (path / 'cpu.stat').read_text().splitlines())
    return int(fields['usage_usec'])


def snapshot():
    # Root also accounts for transient cgroups. Top-level slices provide finer granularity.
    groups = {p: cpu(p) for p in ROOT.iterdir() if p.is_dir() and (p / 'cpu.stat').exists()}
    if ROOT / 'user.slice' not in groups:
        raise RuntimeError('host cgroup hierarchy required')
    return cpu(ROOT), groups


def child_us():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return round((usage.ru_utime + usage.ru_stime) * 1e6)


def measure(action):
    root, groups = snapshot()
    start = time.monotonic_ns()
    measured = action()
    elapsed = time.monotonic_ns() - start
    end, after = snapshot()
    if groups.keys() != after.keys() or end < root or any(after[g] < groups[g] for g in groups):
        raise RuntimeError('CPU accounting discontinuity')
    total = end - root
    slices = sum(after[g] - groups[g] for g in groups)
    # Charge all other work, including the controller, against one core's 10% allowance.
    other = max(total, slices) - measured
    return elapsed, total, slices, measured, int(0 <= other and other * 10000 < elapsed)


def await_idle():
    # Do not burn the retry budget when another workload is still winding down.
    deadline = time.monotonic() + 900
    while time.monotonic() < deadline:
        if measure(lambda: time.sleep(1) or 0)[-1]:
            return
    raise RuntimeError('no idle host')

def exited_competitor():
    # Reaped before the second snapshot, never counted as a benchmark child.
    subprocess.run([sys.executable, '-c', 'import time\nt=time.process_time()\nwhile time.process_time()-t < 0.25: pass'],
                   check=True, timeout=10)
    return 0


def workloads():
    if sys.argv[1:] == ['--short-iterators']:
        yield ['terminal2', 'empty'], 14
        yield ['terminal2', 'one'], 14
        return
    for size in ('empty', 'one', 'scan'):
        yield ['terminal2', size], 14
    for size in ('first', 'steady', 'active', 'grow'):
        yield ['state2', size], 35
    yield ['point2'], 108
    for name, count in [('linked-hash-map', 24), ('linked-hash-set', 24), ('bi-map', 48)]:
        yield ['bench2', 'collection', 'inproc', name, 'oros', str(count)], 7


def sample(arm, rows, reference):
    charged = 0
    for cmd, expected in workloads():
        before = child_us()
        data = subprocess.check_output(BIND + LOAD + [arm + ':lib', arm + '/' + cmd[0]] + cmd[1:],
                                       text=True, timeout=35)
        charged += child_us() - before
        lines = data.splitlines()
        if len(lines) != expected:
            raise RuntimeError(cmd)
        for i, line in enumerate(lines):
            fields = line.split('\t')
            if cmd[0] == 'bench2':
                mode, name, variant, count, step, ns, value = fields
                if [mode, name, variant, count] != cmd[2:] or int(step) != i + 1:
                    raise RuntimeError(line)
            else:
                name, step, ns, value = fields[:4]
                if cmd[0] == 'point2':
                    name = ('i64-' if name == 'pq-toggle' else 'i32-') + name
                index = {'point2': i % 6, 'terminal2': i % 7, 'state2': i // 5}[cmd[0]]
                if int(step) != index:
                    raise RuntimeError(line)
            if int(ns) <= 0 or reference[name] != value:
                raise RuntimeError(line)
            rows.append((arm, name, step, ns, value, *fields[4:6]) if len(fields) == 6 else
                        (arm, name, step, ns, value, '', ''))
    return charged


def main():
    out = Path('run')
    out.mkdir()
    os.sched_setaffinity(0, {12})
    policy = subprocess.check_output(BIND + NUMA + ['--show'], timeout=10, text=True)
    if not {'policy: bind', 'physcpubind: 12', 'membind: 0'} <= set(map(str.strip, policy.splitlines())):
        raise RuntimeError(policy)
    (out / 'policy.txt').write_text(policy)
    control = measure(exited_competitor)
    (out / 'control.tsv').write_text('\t'.join(map(str, control)) + '\n')
    if control[-1] or min(control[1:3]) < 200000 or max(control[1:3]) * 10000 < control[0]:
        raise RuntimeError('exited competitor not detected')
    print('PASS exited competitor rejected', control, flush=True)
    with open('reference.tsv') as f:
        reference = dict(csv.reader(f, delimiter='\t'))
    short = sys.argv[1:] == ['--short-iterators']
    if len(sys.argv) > 1 and not short:
        raise ValueError('expected no arguments or --short-iterators')
    rounds = 512 if short else 81
    rng = random.Random(7207 if short else 7206)
    with (out / 'windows.tsv').open('w') as windows, (out / 'raw.tsv').open('w') as raw:
        for index in range(rounds):
            if index % 2 == 0:
                order = ['fixed', 'retained']
                rng.shuffle(order)
            else:
                order.reverse()
            for attempt in range(1, 13):
                if (index == 0 and attempt == 1) or attempt % 4 == 0:
                    await_idle()
                rows = []
                result = measure(lambda: sum(sample(arm, rows, reference) for arm in order))
                print(index, attempt, ','.join(order), *result, sep='\t', file=windows, flush=True)
                for row in rows:
                    print(index, attempt, *row, sep='\t', file=raw)
                raw.flush()
                if result[-1]:
                    break
            else:
                raise RuntimeError('no idle window')
    print('PASS', rounds, 'paired windows')


if __name__ == '__main__':
    main()
