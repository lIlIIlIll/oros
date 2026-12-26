"""Synthetic clock/handoff self-check, owned by the hardened successor.

Replaces the pinned `test_executor.py` for this obligation so the intentional
`hold` timeout goes through a reaper-aware collector that records the real exit
status and observed EOF instead of discarding them. It never runs a benchmark
workload and is only invoked before any timing window.
"""
import json
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import runner as v3

MODES = ('same', 'different', 'delay', 'hold')


def launch_synthetic(control, storage, mode, handoff):
    warm = 'warm-delayed' if mode == 'delay' else 'warm'
    argument = 'different' if mode == 'delay' else mode
    return subprocess.Popen([control / warm, str(storage.fileno()), str(handoff),
                             control / 'clock.so', control / 'test-target', argument, 'unused', '48'],
                            pass_fds=(storage.fileno(), handoff),
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=v3.ENV, start_new_session=True)


def run_hold(control, path, storage, deadline):
    """Retire `hold` on the intentional timeout; otherwise keep the actual exit."""
    try:
        v3.run_tracked_child(path, deadline, lambda fd: launch_synthetic(control, storage, 'hold', fd))
    except TimeoutError:
        evidence = json.loads((path / 'exit.json').read_text())
        v3.require(evidence['status'] is not None and evidence['status'] < 0,
                   'synthetic hold was not terminated')
        return evidence['status']
    raise RuntimeError('synthetic hold did not time out')


def run_checked(control, path, storage, sites, mode):
    """Run one passing or rejected synthetic handoff and validate its slot."""
    code, eof = v3.run_tracked_child(path, v3.now() + v3.SECOND,
                                     lambda fd: launch_synthetic(control, storage, mode, fd))
    v3.require(code == 0, f'synthetic {mode} exit {code}')
    storage.seek(0)
    duration = int((path / 'stdout').read_text())
    payload = storage.read(v3.SLOT.size)
    if mode == 'delay':
        try:
            v3.read_slot(payload, sites, eof, duration, True)
        except ValueError as error:
            v3.require(str(error) == 'handoff bounds',
                       f'unexpected delayed-exec rejection: {error}')
            (path / 'rejection').write_text(str(error) + '\n')
        else:
            raise RuntimeError('delayed native exec accepted')
    else:
        v3.read_slot(payload, sites, eof, duration, True)


def actual_bound_tests(output):
    """Run the successor's synthetic checks before any benchmark process."""
    output.mkdir(mode=0o700, exist_ok=False)
    control = output.parent.parent / 'control'
    first, second = (int(x, 16) for x in
                     (control / 'synthetic-sites.tsv').read_text().split())
    for mode in MODES:
        path = output / mode
        path.mkdir(mode=0o700)
        sites = (first, first if mode in ('same', 'hold') else second)
        with (path / 'slot.bin').open('w+b') as storage:
            storage.write(v3.SLOT.pack(*sites, *([0] * 14)))
            storage.flush()
            if mode == 'hold':
                run_hold(control, path, storage, v3.now() + 3 * v3.SECOND)
                payload = v3.SLOT.unpack((path / 'slot.bin').read_bytes())
                v3.require(payload[11] == 1 and payload[12] > 0 and payload[13] == 0 and
                           payload[14] == first and
                           (path / 'stdout').read_text() == 'start\n',
                           'killed synthetic lost its start boundary')
                continue
            run_checked(control, path, storage, sites, mode)
    v3.publish_text(output / 'verdict', 'pass\n')


if __name__ == '__main__':
    raise SystemExit(actual_bound_tests(Path(sys.argv[1])))
