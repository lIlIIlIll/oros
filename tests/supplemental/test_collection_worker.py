"""Run --host only under the NUMA lock in a delegated user scope."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from collection_worker import digest, isolated, require, tracked


def host_control():
    # A sibling is reaped by this controller, not charged to the sleeping worker.
    command = [sys.executable, '-c', 'import time; time.sleep(1.6)']
    busy = 'import time\ntime.sleep(.2)\nstart=time.process_time()\nwhile time.process_time()-start < .1: pass'
    with subprocess.Popen([sys.executable, '-c', busy]) as other:
        points = tracked(command, None)
        require(other.poll() == 0, 'competitor did not exit')
    print(json.dumps(points))
    require(not isolated(points), 'exited competitor accepted')
    for _ in range(6):
        quiet = tracked(command, None)
        print(json.dumps(quiet))
        if isolated(quiet):
            return
    raise RuntimeError('no quiet control')


class Replay(unittest.TestCase):
    def test_missing_penultimate_tick_in_real_int32_window(self):
        from collection_measure import verify_origins
        evidence = Path(__file__).resolve().parents[2] / 'evidence/p2/p2-01-collection-d076-r1'
        with (evidence / 'windows.jsonl').open() as rows:
            trace = next(r[6] for r in map(json.loads, rows) if r[:5] == ['Int32', 'multi-map', 'oros', 1, 0])
        points = [[t, root, {'user.slice': total}, own] for t, root, total, own in trace]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / 'run'
            (folder / 'oros').mkdir(parents=True)
            meta = folder / 'inputs.json'
            meta.write_text('{}')
            log = folder / 'oros/1.jsonl'
            log.write_text(json.dumps({'cpu': points}))
            manifest = root / 'origins.sha256'
            strict = root / 'strict.sha256'
            strict.write_text('frozen bundle')
            manifest.write_text(f'{digest(strict)}  Int32/strict.sha256\n'
                                f'{digest(meta)}  Int32/run/inputs.json\n'
                                f'{digest(log)}  Int32/run/oros/1.jsonl\n')
            origins = [manifest, digest(manifest), 'Int32/run']
            verify_origins(folder, origins, strict)
            points.pop(-2)
            self.assertTrue(isolated(points))
            log.write_text(json.dumps({'cpu': points}))
            with self.assertRaisesRegex(ValueError, 'origin mismatch: oros/1.jsonl'):
                verify_origins(folder, origins, strict)
            manifest.write_text('')
            with self.assertRaisesRegex(ValueError, 'untrusted origins'):
                verify_origins(folder, origins, strict)


class Windows(unittest.TestCase):
    def setUp(self):
        self.points = [[i * 250_000_000, i * 200000, {'user.slice': i * 200000}, i * 200000] for i in range(5)]

    def test_burst_below_average_limit(self):
        self.assertTrue(isolated(self.points))
        self.points[-1][2]['user.slice'] += 50000
        self.assertFalse(isolated(self.points))
        self.points[-1][2]['user.slice'] -= 1
        self.assertTrue(isolated(self.points))
        self.points[-1][1] += 50000
        self.assertFalse(isolated(self.points))

    def test_tail(self):
        self.points[-1][0] -= 240_000_000
        self.points[-1][1] += 26000
        self.assertFalse(isolated(self.points))

    def test_no_missing_or_reset_counters(self):
        self.points[2][1] = 100000
        with self.assertRaises(ValueError):
            isolated(self.points)
        self.points[2][1] = 400000
        for bad in (self.points[:1], self.points[:1] + self.points[2:], self.points[::-1]):
            with self.assertRaises(ValueError):
                isolated(bad)
        self.points[-1][2].clear()
        with self.assertRaises(ValueError):
            isolated(self.points)


if __name__ == '__main__':
    if sys.argv[1:] == ['--host']:
        host_control()
    else:
        unittest.main()
