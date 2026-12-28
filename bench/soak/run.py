#!/usr/bin/env python3
"""Supervise one installed Oros process. A preflight can never issue a 24 h result."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import statistics
import subprocess
import tempfile
import time

DAY = 86400
LIMITS = {'rssKiB': 65536, 'fds': 2, 'sockets': 2, 'timerfds': 2, 'processes': 0, 'threads': 2}
HEAP = {'heap': 32 * 1024**2, 'retiredClients': 2, 'retainedCancellations': 2}
FIELDS = set('ms cycles h1 h2 sse1 sse2 cancels resets peerResets churn reconnects accepted active '
             'spawned joined maxCancelNs'.split()) | HEAP.keys()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def certificate(directory):
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=directory, stdout=subprocess.DEVNULL,
                       stderr=subprocess.PIPE, timeout=15, check=True)
    # Generate in the execution environment: one-day test credentials expire mid-run.
    openssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '3', '-subj', '/CN=soak-root',
            '-keyout', 'ca.key', '-out', 'ca.pem', '-addext', 'basicConstraints=critical,CA:TRUE')
    openssl('req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=example.com', '-out', 'leaf.csr',
            '-keyout', 'leaf.key')
    (directory / 'extensions').write_text('subjectAltName=DNS:example.com\nbasicConstraints=CA:FALSE\n'
                                         'keyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n')
    openssl('x509', '-req', '-in', 'leaf.csr', '-CA', 'ca.pem', '-CAkey', 'ca.key', '-CAcreateserial',
            '-days', '3', '-extfile', 'extensions', '-outform', 'DER', '-out', 'leaf.der')
    openssl('x509', '-in', 'ca.pem', '-outform', 'DER', '-out', 'ca.der')
    openssl('pkcs8', '-topk8', '-nocrypt', '-in', 'leaf.key', '-outform', 'DER', '-out', 'key.der')
    return [directory / name for name in ('ca.der', 'leaf.der', 'key.der')]


def resources(pid):
    proc = Path('/proc') / str(pid)
    status = dict(line.split(':', 1) for line in (proc / 'status').read_text().splitlines())
    children = set()
    for path in (proc / 'task').glob('*/children'):
        try:
            children.update(path.read_text().split())
        except FileNotFoundError:  # thread retired during enumeration
            continue
    targets = []
    for fd in (proc / 'fd').iterdir():
        try:
            targets.append(os.readlink(fd))
        except FileNotFoundError:  # concurrent close
            continue
    require(not children, 'unexpected child process in single-process workload')
    return dict(rssKiB=int(status['VmRSS'].split()[0]), fds=len(targets), threads=int(status['Threads']),
                sockets=sum(t.startswith('socket:') for t in targets), timerfds=targets.count('anon_inode:[timerfd]'),
                processes=1 + len(children))


def trend(rows, limits):
    steady = rows[max(1, len(rows) // 5):]
    width = max(1, len(steady) // 5)
    measures = {}
    for name, limit in limits.items():
        values = [row[name] for row in steady]
        first = statistics.median(values[:width])
        last = statistics.median(values[-width:])
        deltas = [b - a for a, b in zip(values, values[1:])]
        rising = all(d >= 0 for d in deltas) and sum(d > 0 for d in deltas) >= 3
        ok = last - first <= limit and (name in ('rssKiB', 'heap') or not rising)
        measures[name] = dict(first=first, last=last, limit=limit, monotonicGrowth=rising, ok=ok)
    return measures


def parse(line):
    tag, *items = line.split()
    fields = {}
    for item in items:
        name, _, value = item.partition('=')
        require(name not in fields and re.fullmatch('[0-9]+', value), 'duplicate or malformed counter')
        fields[name] = int(value)
    require(fields.keys() == FIELDS, 'incomplete workload counters')
    cycles = fields['cycles']
    churn = (cycles + 3) // 4
    expected = dict(h1=4 * cycles + 2 * churn, h2=4 * cycles + churn, sse1=4 * cycles, sse2=4 * cycles,
                    cancels=cycles, resets=cycles, peerResets=cycles, churn=churn, reconnects=churn,
                    accepted=churn + 1)
    require(cycles > 0 and all(fields[k] == v for k, v in expected.items()), 'cycle counts disagree')
    require(fields['spawned'] >= fields['joined'] > 0 and fields['heap'] > 0, 'invalid owner counts')
    return tag, fields


def verify(output, seconds, system, wall):
    lines = output.read_text().splitlines()
    records = [parse(line) for line in lines]
    tags = [tag for tag, _ in records]
    require(tags == ['READY'] + ['SAMPLE'] * (len(tags) - 2) + ['FINAL'], 'missing or out-of-order records')
    rows = [fields for _, fields in records]
    require(rows[0]['cycles'] == 1, 'late readiness')
    for i, (a, b) in enumerate(zip(rows, rows[1:]), 1):
        require(all(b[k] >= a[k] for k in ('ms', 'cycles', 'spawned', 'joined', 'maxCancelNs')),
                'workload counter regression')
        if i < len(rows) - 1:
            require(b['cycles'] > a['cycles'], 'no application progress')
    interval = 300 if seconds == DAY else 2
    require(len(rows) - 2 == seconds // interval, 'wrong application sample count')
    for i, row in enumerate(rows[1:-1], 1):
        require(0 <= row['ms'] - i * interval * 1000 < 60000, 'application sample missed its window')
    require(len(system) >= seconds // (60 if seconds == DAY else 1), 'insufficient resource samples')
    final = rows[-1]
    require(wall >= seconds and final['ms'] >= seconds * 1000, 'short measurement')
    require(final['active'] == 0 and final['spawned'] == final['joined'], 'incomplete retirement')
    metrics = {**trend(system, LIMITS), **trend(rows[1:-1], HEAP)}
    ok = (max(row['maxCancelNs'] for row in rows) <= 50000000 and not final['retiredClients'] and
          not final['retainedCancellations'] and all(m['ok'] for m in metrics.values()))
    return dict(decision=('PASS' if seconds == DAY else 'PREFLIGHT') if ok else 'FAIL',
                seconds=seconds, final=final, systemSamples=len(system), appSamples=len(rows) - 2, metrics=metrics)


def monitor(command, work, seconds):
    samples = []
    period = 60 if seconds == DAY else 1
    start = time.monotonic()
    with (work / 'application.log').open('xb') as out, (work / 'resources.ndjson').open('x') as log:
        process = subprocess.Popen(command, cwd=work, start_new_session=True, stdout=out, stderr=subprocess.STDOUT)
        try:
            while True:
                due = start + (len(samples) + 1) * period
                try:
                    code = process.wait(timeout=max(0, due - time.monotonic()))
                    require(code == 0, f'workload exited {code}')
                    break
                except subprocess.TimeoutExpired:
                    elapsed = time.monotonic() - start
                    require(elapsed < seconds + 300, 'teardown deadline exceeded')
                    require(time.monotonic() - due < period, 'missed resource sample')
                    require(out.tell() < 2**20, 'unexpected log growth')
                    sample = dict(seconds=elapsed, **resources(process.pid))
                    samples.append(sample)
                    print(json.dumps(sample), file=log, flush=True)
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
    return verify(work / 'application.log', seconds, samples, time.monotonic() - start)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('binary', type=Path)
    cli.add_argument('sha256')
    cli.add_argument('output', type=Path)
    cli.add_argument('--seconds', type=int, default=10)
    cli.add_argument('--runtime', type=Path, help='private matched Linux loader and runtime directory')
    args = cli.parse_args()
    require(args.seconds == DAY or 10 <= args.seconds <= 300, 'invalid duration')
    binary = args.binary.absolute()
    with binary.open('rb') as src:
        sha = hashlib.sha256()
        for block in iter(lambda: src.read(1024 * 1024), b''):
            sha.update(block)
        require(sha.hexdigest() == args.sha256, 'untrusted binary')
    command = [binary]
    if args.runtime:
        lib = args.runtime.resolve(strict=True)
        command = [lib / 'ld-linux-x86-64.so.2', '--library-path', lib, binary]
    work = args.output.absolute()
    work.mkdir(mode=0o700)
    with (work.parent / '.oros-soak.lock').open('a') as lock, tempfile.TemporaryDirectory(dir=work) as temp:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        result = monitor([*command, *certificate(Path(temp)), str(args.seconds)], work, args.seconds)
    result['sha256'] = args.sha256
    (work / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    print(result['decision'], result['final'], flush=True)
    return int(result['decision'] == 'FAIL')


if __name__ == '__main__':
    raise SystemExit(main())
