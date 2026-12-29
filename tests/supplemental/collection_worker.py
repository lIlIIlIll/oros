#!/usr/bin/env python3
"""D076-R1 Linux pyperf --python launcher. Run inside a fresh delegated user scope."""
import hashlib
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time

from d072.paired import ROOT, cpu, snapshot


ATTEMPTS = 6
PERIOD = 250_000_000


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def point(group):
    root, groups = snapshot()
    return [time.monotonic_ns(), root, {p.name: n for p, n in groups.items()}, cpu(group)]


def window(first, last):
    start, root, groups, own = first
    end, total, after, used = last
    require(groups.keys() == after.keys() and 'user.slice' in groups, 'host groups changed')
    require(end > start and total >= root and used >= own, 'CPU counters reversed')
    require(all(after[g] >= groups[g] for g in groups), 'slice counter reversed')
    charge = max(total - root, sum(after[g] - groups[g] for g in groups)) - (used - own)
    return 0 <= charge and charge * 10000 < end - start


def isolated(points):
    require(len(points) >= 2, 'missing CPU window')
    for stamp, root, groups, own in points:
        require(all(type(v) is int and v >= 0 for v in (stamp, root, own, *groups.values())), 'bad counter')
    require(points[0][3] == 0 and points[-1][3] > 0, 'missing worker charge')
    ok = window(points[0], points[-1])
    for i, (a, b) in enumerate(zip(points, points[1:])):
        elapsed = b[0] - a[0]
        # Allow scheduler jitter, never a missed tick. Only the exit interval can be short.
        require(elapsed <= PERIOD + 50_000_000 and (i == len(points) - 2 or elapsed >= PERIOD), 'monitor gap')
        # Validate every counter transition, including the final partial tick.
        window(a, b)
        if i:
            ok &= window(points[i - 1], b)
    return ok


def monitor(proc, group, points):
    # pidfd signals exit without periodic PID scans or accounting only survivors.
    fd = os.pidfd_open(proc.pid)
    try:
        for _ in range(240):
            delay = max(0, points[-1][0] + PERIOD - time.monotonic_ns())
            done, _, _ = select.select([fd], [], [], delay / 1e9)
            points.append(point(group))
            if done:
                return
        raise TimeoutError('worker exceeded 60 seconds')
    finally:
        os.close(fd)


def tracked(command, output, pass_fds=()):
    relative = Path('/proc/self/cgroup').read_text().strip().removeprefix('0::/')
    require(relative.startswith('user.slice/') and relative.endswith('.scope'), 'delegated scope required')
    group = ROOT / relative / 'benchmark'
    group.mkdir()
    try:
        points = [point(group)]
        # Single-threaded launcher. Move before exec so every descendant inherits the charge.
        def enter():
            (group / 'cgroup.procs').write_text('0')

        with subprocess.Popen(command, stdout=output, pass_fds=pass_fds, preexec_fn=enter, start_new_session=True) as proc:
            try:
                monitor(proc, group, points)
            except BaseException:
                os.killpg(proc.pid, signal.SIGKILL)
                raise
            require(proc.wait() == 0, 'worker failed')
        require('populated 0' in (group / 'cgroup.events').read_text().splitlines(), 'live descendants')
        return points
    finally:
        group.rmdir()


def launch(args):
    require(args[:3] == ['-m', 'pyperf', 'command'] and '--worker' in args, 'unexpected worker')
    pos = args.index('--pipe') + 1
    manager = int(args[pos])
    folder = Path(os.environ['OROS_WORKERS'])
    # pyperf launches one worker at a time, including calibration. Never inspect times to select a run.
    index = len(list(folder.glob('*.jsonl')))
    with (folder / f'{index}.jsonl').open('x') as log:
        for attempt in range(ATTEMPTS):
            path = folder / f'{index}-{attempt}.json'
            with path.open('xb') as pipe:
                args[pos] = str(pipe.fileno())
                points = tracked([sys.executable, '-B', *args], None, (pipe.fileno(),))
            ok = isolated(points)
            record = {'attempt': attempt, 'cpu': points, 'accepted': ok, 'sha256': digest(path),
                      'elapsed_ns': points[-1][0] - points[0][0]}
            print(json.dumps(record), file=log, flush=True)
            if ok:
                with os.fdopen(manager, 'wb') as stream:
                    stream.write(path.read_bytes())
                return
    raise RuntimeError('worker retry budget exhausted')


if __name__ == '__main__':
    launch(sys.argv[1:])
