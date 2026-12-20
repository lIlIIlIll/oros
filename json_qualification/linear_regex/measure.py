"""Linux Pure consumer. Bind the parent to the selected CPU and NUMA node before sampling."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import time


EXPECTED = {
    'basic': 'valid', 'self': 'valid', 'unicode': 'valid', 'short64': 'valid',
    'missing': 'violation= #/required/12 missing required property declarations',
    'version': 'violation=/schemaVersion #/properties/schemaVersion/const',
    'type': 'violation=/assets #/properties/assets/type',
    'invalid64': 'violation=/assets/0/base64 ',
    'bad': 'exception=parse_error ', 'deep': 'exception=max_depth ',
    'long': 'exception=string_too_large ', 'duplicate': 'exception=duplicate_key ',
    'limit': 'exception=work_limit_exceeded JSON algorithm JSON Schema regex steps budget exceeded: '
             'limit=35913728, consumed=35913729',
}
SELF = '495608926866e0377d5afc6a92dff67db9577984a02cd04edaad71eb1f1d1167'


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def snapshot():
    return {name: Path('/proc', name).read_text() for name in
            ('loadavg', 'pressure/cpu', 'pressure/memory', 'meminfo')}


def execute(binary, args, log):
    with log.open('xb') as out:
        start = time.monotonic_ns()
        pid = os.posix_spawn(str(binary), [str(binary), *map(str, args)], dict(os.environ, cjHeapSize='2GB'),
                             file_actions=[(os.POSIX_SPAWN_DUP2, out.fileno(), fd) for fd in (1, 2)])
        signal.signal(signal.SIGALRM, lambda *_: os.kill(pid, signal.SIGKILL))
        signal.alarm(90)
        try:
            _, status, stats = os.wait4(pid, 0)
        finally:
            signal.alarm(0)
        wall = time.monotonic_ns() - start
    text = log.read_text()
    phases = {key: int(value) for key, value in re.findall(r'^(\w+_ns)=(\d+)$', text, re.M)}
    return dict(rc=os.waitstatus_to_exitcode(status), wall_ns=wall, peak_kib=stats.ru_maxrss,
                cpu_s=stats.ru_utime + stats.ru_stime, output=text, **phases)


def outcome_matches(row, code, expected):
    lines = [s for s in row['output'].splitlines() if not re.fullmatch(r'\w+_ns=\d+', s)]
    if row['rc'] != code or len(lines) != 1:
        return False
    if code == 0 or expected.startswith('exception=work_limit_exceeded '):
        return lines[0] == expected
    return lines[0].startswith(expected)


def sample(binary, inputs, name, dest, side):
    data = inputs / (name + '.json')
    args = [data, inputs / 'schema.json']
    emit = dest.with_suffix('.json')
    if name == 'self':
        args.append(emit)
    row = dict(case=name, size=data.stat().st_size, pressure=snapshot())
    row.update(execute(binary, args, dest.with_suffix('.log')))
    expected = 'valid' if name == 'limit' and side == 'B' else EXPECTED[name]
    code = 0 if expected == 'valid' else 2 if expected.startswith('violation=') else 3
    ok = outcome_matches(row, code, expected)
    if code != 3 or name == 'limit':
        ok = ok and all(f'{stage}_ns' in row for stage in
                        ('read', 'parse', 'schema', 'compile', 'validator', 'validate'))
    if name == 'invalid64':
        ok = ok and '/properties/base64/pattern ' in row['output']
    if name == 'self' and emit.exists():
        row['sha256'] = digest(emit)
        emit.unlink()
    if name == 'self':
        ok = ok and row.get('sha256') == SELF
    row['expected'] = ok
    return row


def check_inputs(inputs):
    manifest = Path(__file__).with_name('inputs.sha256')
    for line in manifest.read_text().splitlines():
        sha, filename = line.split()
        if digest(inputs / filename) != sha:
            raise SystemExit('input mismatch: ' + filename)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('inputs', 'before', 'after', 'out'):
        parser.add_argument(key, type=Path)
    parser.add_argument('--check', action='store_true', help='one correctness pair, no timing claim')
    ns = parser.parse_args()
    check_inputs(ns.inputs)
    ns.out.mkdir()
    binaries = {'A': ns.before.resolve(), 'B': ns.after.resolve()}
    results = ns.out / 'samples.jsonl'
    good = True
    with results.open('x') as stream:
        for name in EXPECTED:
            # The old engine rejects the image. Its partial work is not comparable to validation.
            timed = not ns.check and name in ('basic', 'self')
            for i, tag in enumerate('AB' + ('ABBA' * 3 if timed else '')):
                binary = binaries[tag]
                row = sample(binary, ns.inputs, name, ns.out / f'{name}-{i}-{tag}', tag)
                row.update(side=tag, order=i, measured=timed and i >= 2, exe_sha256=digest(binary),
                           exe_bytes=binary.stat().st_size)
                print(json.dumps(row), file=stream, flush=True)
                good &= row['expected']
    if not good:
        raise SystemExit('unexpected consumer result; see samples.jsonl')


if __name__ == '__main__':
    main()
