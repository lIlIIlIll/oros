#!/usr/bin/env python3
"""Regression tests for the hardened v3 follow-on; no workload is ever launched."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import recovery
import verify

DESIGN = 'b' * 64
GATE = HERE.parent / 'yjson-y08-preregistered-timing' / 'run_timing.py'
GATE_SHA256 = '6caafd8e6194a8a4bfd5cf634e3a3365839526c8154831a461af06e9b39cbdec'


def load_pinned_gate():
    """The exact reviewed gate is the runner's build input; tests use the same bytes."""
    import hashlib
    import importlib.util
    data = GATE.read_bytes()
    if hashlib.sha256(data).hexdigest() != GATE_SHA256:
        raise RuntimeError('pinned gate bytes changed')
    spec = importlib.util.spec_from_file_location('gate', GATE)
    module = importlib.util.module_from_spec(spec)
    sys.modules['gate'] = module
    spec.loader.exec_module(module)
    return module


GATE_MODULE = load_pinned_gate()
import runner  # after the pinned gate is importable

verify.DESIGN = DESIGN


def fixture_tree(root):
    root = Path(root)
    for name in ('control', 'bundle', 'approval.tsv'):
        (root / name).mkdir()
    (root / 'out').mkdir()
    (root / 'bundle.tgz').write_bytes(b'bundle')
    (root / 'control.tgz').write_bytes(b'control')
    (root / 'approval.tsv').write_text('approval')
    (root / 'control/SHA256SUMS').write_text('manifest')
    return root


class HardenedTest(unittest.TestCase):
    def setUp(self):
        # The verifier binds DESIGN at entry; tests pin it deterministically.
        verify.DESIGN = DESIGN


class RecoveryAttestation(HardenedTest):
    def test_named_container_is_design_bound(self):
        self.assertEqual(recovery.container_name(DESIGN), 'ol-y08-h-' + DESIGN[:24])
        with self.assertRaises(ValueError):
            recovery.container_name('B' * 64)

    def test_present_tree_keeps_observed_exit(self):
        text = recovery.render(recovery.attestation(DESIGN, 'present', '3'))
        record = recovery.parse(text, DESIGN)
        self.assertEqual(record['runner-exit'], '3')
        self.assertEqual(record['terminal-rc'], 70)

    def test_missing_tree_cannot_carry_exit(self):
        with self.assertRaises(ValueError):
            recovery.attestation(DESIGN, 'absent-at-recovery', '0')

    def test_host_artifacts_are_recorded_independently(self):
        text = recovery.render(recovery.attestation(
            DESIGN, 'present', '125', 'absent-at-recovery', 'absent-at-recovery'))
        record = recovery.parse(text, DESIGN)
        self.assertEqual(record['host-admission'], 'absent-at-recovery')
        self.assertEqual(record['host-launch'], 'absent-at-recovery')
        forged = dict(record, **{'host-launch': 'bogus'})
        with self.assertRaises(ValueError):
            recovery.parse(recovery.render(forged), DESIGN)
        with self.assertRaises(ValueError):
            recovery.attestation(DESIGN, 'present', '1', 'present', 'bogus')

    def test_replay_or_wrong_container_is_rejected(self):
        base = recovery.attestation(DESIGN, 'present', None)
        for key, value in (('container-presence', 'present'), ('supervisor-lock', 'held'),
                           ('container', recovery.container_name('c' * 64)),
                           ('terminal-rc', 0), ('reason', 'pass')):
            forged = dict(base)
            forged[key] = value
            with self.assertRaises(ValueError):
                recovery.parse(recovery.render(forged), DESIGN)

    def test_noncanonical_bytes_are_rejected(self):
        text = recovery.render(recovery.attestation(DESIGN, 'present', '5'))
        spaced = json.dumps(json.loads(text), indent=2) + '\n'
        with self.assertRaises(ValueError):
            recovery.parse(spaced, DESIGN)
        with self.assertRaises(ValueError):
            recovery.parse(text + '\n', DESIGN)

    def test_absent_tree_attestation_round_trips(self):
        text = recovery.render(recovery.attestation(DESIGN, 'absent-at-recovery', None))
        self.assertEqual(recovery.parse(text, DESIGN)['output-tree'], 'absent-at-recovery')


class AbortPersistence(HardenedTest):
    def test_abort_writes_reaped_status_and_observed_eof(self):
        with tempfile.TemporaryDirectory() as directory:
            window = Path(directory)

            class Error:
                pass

            runner.save_abort(window, TimeoutError('child deadline'), 9, True,
                              {'status': 9, 'eof_ns': 1234, 'reap_ns': 5678})
            record = json.loads((window / 'exit.json').read_text())
            self.assertEqual(record, {'status': 9, 'retired': True, 'eof_ns': 1234,
                                      'reap_ns': 5678, 'timed_out': True,
                                      'error': 'TimeoutError'})

    def test_unobserved_eof_is_recorded_as_null(self):
        with tempfile.TemporaryDirectory() as directory:
            window = Path(directory)
            runner.save_abort(window, RuntimeError('boom'), None, False, {})
            record = json.loads((window / 'exit.json').read_text())
            self.assertIsNone(record['eof_ns'])
            self.assertIsNone(record['reap_ns'])
            self.assertFalse(record['retired'])
            self.assertFalse(record['timed_out'])

    def test_failing_drain_cannot_destroy_reaped_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            window = Path(directory)
            r, w = os.pipe2(0)
            os.write(w, b'queued output\n')
            os.close(w)
            source = os.fdopen(r, 'rb')
            sink = Mock()
            sink.closed = False
            sink.write.side_effect = OSError('disk full')
            child = subprocess.Popen([sys.executable, '-c', 'pass'])
            child.wait()
            observed = {'status': 0, 'eof_ns': 11, 'reap_ns': 12}
            error = RuntimeError('drain')
            try:
                runner.retire_and_record(window, error, child, observed, [(source, sink)])
            finally:
                source.close()
            record = json.loads((window / 'exit.json').read_text())
            self.assertEqual(record['reap_ns'], 12)
            self.assertEqual(record['eof_ns'], 11)
            self.assertEqual(record['error'], 'RuntimeError')
            self.assertIn('Output drain failed: disk full', error.__notes__)

    def test_existing_exit_record_is_not_overwritten_on_retry(self):
        with tempfile.TemporaryDirectory() as directory:
            window = Path(directory)
            (window / 'exit.json').write_text('{"status":0,"eof_ns":1,"reap_ns":2}\n')
            runner.save_abort(window, RuntimeError('x'), 9, True, {})
            self.assertEqual(json.loads((window / 'exit.json').read_text())['status'], 0)

    def test_terminate_reports_the_real_wait_status(self):
        child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'],
                                 start_new_session=True)
        self.assertEqual(runner.terminate(child), -9)
        self.assertIsNotNone(child.returncode)

    def test_pending_sigint_reaps_child_before_propagating(self):
        import signal
        launch = subprocess.Popen
        children = []

        def interrupted_launch(*args, **kwargs):
            child = launch([sys.executable, '-I', '-c', 'import time; time.sleep(30)'],
                           **kwargs)
            children.append(child)
            signal.raise_signal(signal.SIGINT)
            return child

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            window = root / 'work'
            with patch.object(runner, 'BUNDLE', root), \
                    patch.object(runner.subprocess, 'Popen', interrupted_launch):
                with self.assertRaises(KeyboardInterrupt):
                    runner.scope_window(window, {'elf': 'child', 'mode': 'parse'},
                                        (0, 0), root / 'fixture.json', False,
                                        runner.now() + 3 * runner.SECOND)
            self.assertEqual(len(children), 1)
            self.assertEqual(children[0].returncode, -signal.SIGKILL)
            record = json.loads((window / 'exit.json').read_text())
            self.assertEqual(record['status'], -signal.SIGKILL)
            self.assertEqual(record['error'], 'KeyboardInterrupt')
            self.assertTrue(record['retired'])
            self.assertIsInstance(record['reap_ns'], int)

    def test_collecting_pipe_evidence_survives_interrupt_between_read_and_update(self):
        import errno
        import signal
        collect = runner.collect_child
        read = os.read
        for trigger in ('stdout', 'eof', 'epipe'):
            with self.subTest(trigger=trigger), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                children = []
                injected = False

                def launch(_):
                    child = subprocess.Popen(
                        [sys.executable, '-I', '-c', 'import os; os.write(1, b"start\\n")'],
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
                    children.append(child)
                    if not select.select([child.stdout], [], [], 2)[0]:
                        runner.terminate(child)
                        child.stdout.close()
                        child.stderr.close()
                        self.fail('local fixture did not produce stdout')
                    return child

                def inject(process, deadline, sinks, handoff, observed):
                    fd = handoff if trigger == 'eof' else process.stdout.fileno()

                    def interrupt_after_read(source, size):
                        nonlocal injected
                        payload = read(source, size)
                        if source == fd and not injected and (payload or trigger == 'eof'):
                            injected = True
                            signal.raise_signal(signal.SIGINT)
                        return payload

                    with patch.object(runner.os, 'read', interrupt_after_read):
                        return collect(process, deadline, sinks, handoff, observed)

                if trigger == 'epipe':
                    writer = Mock(side_effect=BrokenPipeError(errno.EPIPE, 'sink closed'))
                    expected = BrokenPipeError
                else:
                    writer = runner.write_pipe_output
                    expected = KeyboardInterrupt
                with patch.object(runner, 'collect_child', inject), \
                        patch.object(runner, 'write_pipe_output', writer), \
                        self.assertRaises(expected) as caught:
                    runner.run_tracked_child(root, runner.now() + 3 * runner.SECOND, launch)
                self.assertTrue(injected)
                evidence = json.loads((root / 'exit.json').read_text())
                self.assertEqual(evidence['status'], children[0].returncode)
                self.assertTrue(evidence['retired'])
                self.assertIsInstance(evidence['eof_ns'], int)
                self.assertLessEqual(evidence['eof_ns'], evidence['reap_ns'])
                if trigger == 'epipe':
                    self.assertEqual(caught.exception.errno, errno.EPIPE)
                    self.assertEqual(evidence['error'], 'BrokenPipeError')
                    self.assertTrue(any('KeyboardInterrupt' in note for note in caught.exception.__notes__))
                else:
                    self.assertEqual((root / 'stdout').read_text(), 'start\n')


class Chronology(HardenedTest):
    def facts(self, idle_start, end=None, eof=None, reap=None):
        return {'idle_start': idle_start,
                'eof_ns': idle_start - 10 if eof is None else eof,
                'reap_ns': (idle_start + 900 if end is None else end) if reap is None else reap,
                'measured_end': end,
                'exec_mark_ns': idle_start + 40}

    def test_disjoint_windows_pass(self):
        segments = [('a', self.facts(100, 200)), ('b', self.facts(300, 400))]
        self.assertEqual(verify.check_chronology(segments), 2)

    def test_window_cannot_open_before_previous_close(self):
        with self.assertRaisesRegex(SystemExit, 'precedes the previous window close'):
            verify.check_chronology([('a', self.facts(100, 400)), ('b', self.facts(300, 500))])

    def test_post_exit_witness_closes_the_window(self):
        # The measured end is early, but the collector reaped the child later.
        with self.assertRaisesRegex(SystemExit, 'precedes the previous window close'):
            verify.check_chronology([('a', self.facts(100, end=150, reap=500)),
                                     ('b', self.facts(300, 600))])

    def test_stock_window_uses_the_post_exit_witness(self):
        # No measured end at all: the post-exit witness alone must order the run.
        with self.assertRaisesRegex(SystemExit, 'precedes the previous window close'):
            verify.check_chronology([('a', self.facts(100, reap=500)), ('b', self.facts(450, 600))])

    def test_exec_handoff_before_begin_is_not_an_end(self):
        # eof precedes idle_start; it must not be treated as an end-of-run time.
        segments = [('a', self.facts(100, 200, eof=90)), ('b', self.facts(210, 300, eof=205))]
        self.assertEqual(verify.check_chronology(segments), 2)

    def test_gap_restarts_the_chain(self):
        segments = [('a', self.facts(100, 400)), ('missing', None), ('b', self.facts(300, 500))]
        self.assertEqual(verify.check_chronology(segments), 2)


class SyntheticHold(HardenedTest):
    def test_hold_timeout_keeps_real_output_and_reap(self):
        import test_synthetic as synthetic
        launch = subprocess.Popen
        ready_r, ready_w = os.pipe2(os.O_CLOEXEC)
        source = ('import os, signal, sys\n'
                  'os.write(1, b"start\\n")\n'
                  'os.write(2, b"diagnostic\\n")\n'
                  'os.write(int(sys.argv[1]), b"ready")\n'
                  'while True: signal.pause()\n')

        def start_child(*args, **kwargs):
            kwargs['pass_fds'] = (ready_w,)
            child = launch([sys.executable, '-I', '-c', source, str(ready_w)], **kwargs)
            if not select.select([ready_r], [], [], 2)[0] or os.read(ready_r, 5) != b'ready':
                child.kill()
                child.wait(timeout=2)
                self.fail('hold fixture did not produce its output')
            return child

        try:
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                with (path / 'slot.bin').open('w+b') as storage, \
                        patch.object(synthetic.subprocess, 'Popen', start_child):
                    status = synthetic.run_hold(path, path, storage, synthetic.v3.now() + 3 * synthetic.v3.SECOND)
                record = json.loads((path / 'exit.json').read_text())
                self.assertEqual(record['status'], status)
                self.assertLess(status, 0)
                self.assertTrue(record['retired'])
                self.assertTrue(record['timed_out'])
                self.assertIsInstance(record['reap_ns'], int)
                self.assertEqual((path / 'stdout').read_bytes(), b'start\n')
                self.assertEqual((path / 'stderr').read_bytes(), b'diagnostic\n')
        finally:
            os.close(ready_w)
            os.close(ready_r)

    def test_hold_early_exit_is_rejected_but_records_real_status(self):
        import test_synthetic as synthetic
        launch = subprocess.Popen

        def start_child(command, **kwargs):
            return launch([sys.executable, '-I', '-c', 'raise SystemExit(120)'], **kwargs)

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            with (path / 'slot.bin').open('w+b') as storage, \
                    patch.object(synthetic.subprocess, 'Popen', start_child):
                with self.assertRaisesRegex(RuntimeError, 'did not time out'):
                    synthetic.run_hold(path, path, storage, synthetic.v3.now() + 3 * synthetic.v3.SECOND)
            record = json.loads((path / 'exit.json').read_text())
            self.assertEqual(record['status'], 120)
            self.assertGreater(record['eof_ns'], 0)
            self.assertGreaterEqual(record['reap_ns'], record['eof_ns'])

    def test_hold_timeout_does_not_consume_a_concurrent_interrupt(self):
        import signal
        import test_synthetic as synthetic
        launch = subprocess.Popen
        terminate = runner.terminate

        def start_child(command, **kwargs):
            return launch([sys.executable, '-I', '-c', 'import time; time.sleep(30)'], **kwargs)

        def interrupt_after_wait(child):
            status = terminate(child)
            signal.raise_signal(signal.SIGINT)
            return status

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            with (path / 'slot.bin').open('w+b') as storage, \
                    patch.object(synthetic.subprocess, 'Popen', start_child), \
                    patch.object(runner, 'terminate', interrupt_after_wait):
                with self.assertRaises(KeyboardInterrupt):
                    synthetic.run_hold(path, path, storage, runner.now())
            record = json.loads((path / 'exit.json').read_text())
            self.assertEqual(record['status'], -signal.SIGKILL)
            self.assertTrue(record['timed_out'])
            self.assertTrue(record['retired'])
            self.assertIsInstance(record['reap_ns'], int)


class CleanupEvidence(HardenedTest):
    def test_cleanup_wait_records_reap_time(self):
        with tempfile.TemporaryDirectory() as directory:
            window = Path(directory)
            child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'],
                                     start_new_session=True)
            observed = {}
            runner.retire_and_record(window, TimeoutError('child deadline'), child,
                                     observed, ())
            record = json.loads((window / 'exit.json').read_text())
            self.assertEqual(record['status'], -9)
            self.assertTrue(record['retired'])
            self.assertIsInstance(record['reap_ns'], int)

    def test_partial_exit_write_is_not_a_record(self):
        with tempfile.TemporaryDirectory() as directory:
            window = Path(directory)
            (window / 'exit.json.part').write_text('')
            self.assertFalse((window / 'exit.json').exists())
            runner.save_abort(window, RuntimeError('x'), 1, True, {'reap_ns': 2})
            self.assertEqual(json.loads((window / 'exit.json').read_text())['status'], 1)


class FormalAbort(HardenedTest):
    def test_formal_invalid_accepts_abort_before_exec(self):
        with tempfile.TemporaryDirectory() as directory:
            timing = Path(directory)
            attempt = timing / 'attempt-01'
            lane = attempt / 'value'
            lane.mkdir(parents=True)
            job = dict(lane='value', fixture='small', mode='parse-memory', input_sha256='x',
                       pair='1', position='1', variant='baseline', elf='value-base',
                       input_checksum='0', work_checksum='0')
            window = lane / '001'
            window.mkdir()
            (window / 'request.json').write_text(json.dumps(
                {**job, 'instrumented': True, 'argv': verify.expected_argv(job),
                 'env': {**verify.ENV_ALLOWLIST, 'LD_PRELOAD': '/bench/control/clock.so'}}))
            (window / 'slot.bin').write_bytes(verify.SLOT.pack(*([0, 0, 100] + [0] * 13)))
            (window / 'exit.json').write_text(json.dumps(
                {'status': -9, 'retired': True, 'eof_ns': None, 'reap_ns': 140,
                 'timed_out': True, 'error': 'TimeoutError'}) + '\n')
            (timing / 'attempts.tsv').write_text(
                '\t'.join(verify.LEDGER_HEADER) + '\n1\t0\tinvalid\t-\t-\t-\n')
            self.assertEqual(verify.check_formal(
                timing, {'value': [job]}, {'value-base': (1, 2)},
                {'status': 'invalid', 'phase': 'formal'}, timing), ('invalid', None))
            for field in ('pair', 'position'):
                with self.subTest(field=field):
                    request = window / 'request.json'
                    original = json.loads(request.read_text())
                    request.write_text(json.dumps({**original, field: '2'}))
                    with self.assertRaisesRegex(SystemExit, f'{field} mismatch'):
                        verify.check_formal(
                            timing, {'value': [job]}, {'value-base': (1, 2)},
                            {'status': 'invalid', 'phase': 'formal'}, timing)
                    request.write_text(json.dumps(original))


class ScheduleBinding(HardenedTest):
    def test_missing_position_stays_a_gap(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'preflight').mkdir()
            for item, index, start in (('01', '01', 100), ('01', '03', 300)):
                window = root / 'preflight' / item / index
                window.mkdir(parents=True)
                (window / 'slot.bin').write_bytes(
                    verify.SLOT.pack(*([0, 0, start] + [0] * 13)))
                (window / 'exit.json').write_text(json.dumps(
                    {'status': -9, 'retired': True, 'eof_ns': None,
                     'reap_ns': start + 400, 'timed_out': True,
                     'error': 'TimeoutError'}) + '\n')
            segments = verify.collect_preflight_chronology(root)
            # 01/01 closes at 501 and 01/03 opens at 300; only the retained 01/02
            # gap can legitimately separate them.
            self.assertEqual(len(segments), 128)
            self.assertIsNone(segments[1][1])
            verify.check_chronology(segments)

    def test_slot_end_alone_closes_a_window(self):
        with tempfile.TemporaryDirectory() as directory:
            window = Path(directory)
            # index 2 is idle_start, index 13 the recorder's committed end.
            fields = [0, 0, 100] + [0] * 8 + [2, 200, 400, 0, 0]
            (window / 'slot.bin').write_bytes(verify.SLOT.pack(*fields))
            facts = verify.raw_boundaries(window)
            self.assertEqual(facts['slot_end'], 400)
            self.assertIsNone(facts['reap_ns'])
            next_window = dict(facts, idle_start=300, slot_end=None)
            with self.assertRaisesRegex(SystemExit, 'previous window close'):
                verify.check_chronology([('slot-only', facts), ('next', next_window)])

    def test_reap_without_idle_start_closes_a_window(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            (path / 'exit.json').write_text('{"status":-9,"reap_ns":400,"eof_ns":null}\n')
            facts = verify.raw_boundaries(path)
            self.assertIsNone(facts['idle_start'])
            with self.assertRaisesRegex(SystemExit, 'previous window close'):
                verify.check_chronology(
                    [('reap-only', facts), ('next', dict(facts, idle_start=300))])


class SyntheticVerifier(HardenedTest):
    def test_staged_hold_receipt_is_inert_and_cannot_prove_synthetic_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            synthetic = root / 'synthetic'
            ms = verify.MS
            (root / 'synthetic-sites.tsv').write_text('1 2\n')
            for mode in ('same', 'different', 'delay', 'hold'):
                window = synthetic / mode
                window.mkdir(parents=True)
                (window / 'stdout').write_text('start\n' if mode == 'hold' else f'{ms}\n')
                (window / 'stderr').touch()
                fields = (1, 2, ms, 41*ms, 41*ms, 81*ms, ms, 41*ms, 82*ms, 1, 1,
                          1 if mode == 'hold' else 2, 90*ms, 0 if mode == 'hold' else 91*ms, 1, 2)
                (window / 'slot.bin').write_bytes(verify.SLOT.pack(*fields))
                if mode != 'hold':
                    (window / 'exit.json').write_text(json.dumps(
                        {'status': 0, 'eof_ns': 89*ms, 'reap_ns': 92*ms}))
            (synthetic / 'delay/rejection').write_text('handoff bounds\n')
            hold = synthetic / 'hold'
            (hold / 'exit.json.part').write_text('{"status":')
            invalid = {'status': 'invalid', 'phase': 'preflight'}
            verify.check_synthetic(root, invalid, root)
            (synthetic / 'verdict').write_text('pass\n')
            campaign = {'status': 'pass', 'phase': 'formal'}
            with self.assertRaisesRegex(SystemExit, 'hold retirement not recorded'):
                verify.check_synthetic(root, campaign, root)
            (synthetic / 'verdict').unlink()
            receipt = {'status': -9, 'retired': True, 'eof_ns': 89*ms,
                       'reap_ns': 93*ms, 'timed_out': False, 'error': 'KeyboardInterrupt'}
            (hold / 'exit.json').write_text(json.dumps(receipt))
            verify.check_synthetic(root, invalid, root)
            (synthetic / 'verdict').write_text('pass\n')
            with self.assertRaisesRegex(SystemExit, 'not retired on timeout'):
                verify.check_synthetic(root, campaign, root)
            receipt.update(timed_out=True, error='TimeoutError')
            (hold / 'exit.json').write_text(json.dumps(receipt))
            verify.check_synthetic(root, campaign, root)
            fields = list(verify.SLOT.unpack((hold / 'slot.bin').read_bytes()))
            fields[8] = 91*ms
            receipt['eof_ns'] = 92*ms
            (hold / 'slot.bin').write_bytes(verify.SLOT.pack(*fields))
            (hold / 'exit.json').write_text(json.dumps(receipt))
            with self.assertRaisesRegex(SystemExit, 'hold window lost its committed start boundary'):
                verify.check_synthetic(root, campaign, root)

    def test_pre_spawn_synthetic_failure_needs_no_child_witness(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            hold = root / 'synthetic' / 'hold'
            hold.mkdir(parents=True)
            (hold / 'slot.bin').write_bytes(verify.SLOT.pack(1, 1, *[0] * 14))
            (hold / 'stdout').touch()
            (hold / 'stderr').touch()
            verify.check_synthetic(root, {'status': 'invalid', 'phase': 'preflight'}, root)

    def test_hold_with_retirement_record_passes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            synthetic = root / 'synthetic'
            hold = synthetic / 'hold'
            hold.mkdir(parents=True)
            (hold / 'stdout').write_text('start\n')
            fields = [1, 1, 10, 50, 50, 90, 1, 40, 90, 1, 1, 1, 91, 0, 10, 0]
            (hold / 'slot.bin').write_bytes(verify.SLOT.pack(*fields))
            (hold / 'exit.json').write_text(
                '{"status":-9,"retired":true,"eof_ns":95,"reap_ns":100,'
                '"timed_out":true,"error":"TimeoutError"}\n')
            verify.check_synthetic(root, {'status': 'invalid', 'phase': 'preflight'},
                                   HERE.parent / 'yjson-y08-timing-v3')
            for eof, reap, message in ((90, 90, 'reap precedes'),
                                       (89, 100, 'EOF witness'),
                                       (101, 100, 'EOF witness')):
                (hold / 'exit.json').write_text(json.dumps(
                    {'status': -9, 'retired': True, 'eof_ns': eof, 'reap_ns': reap,
                     'timed_out': True, 'error': 'TimeoutError'}))
                with self.subTest(eof=eof, reap=reap), self.assertRaisesRegex(SystemExit, message):
                    verify.check_synthetic(root, {'status': 'invalid', 'phase': 'preflight'},
                                           HERE.parent / 'yjson-y08-timing-v3')


class RetainedWindows(HardenedTest):
    def window(self, root, record, exit_record):
        path = Path(root) / 'w'
        path.mkdir()
        if record is not None:
            (path / 'record.json').write_text(json.dumps(record) + '\n')
        (path / 'exit.json').write_text(json.dumps(exit_record) + '\n')
        return path

    def test_timeout_before_exec_is_aborted_not_missing(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.window(directory, None,
                               {'status': -9, 'retired': True, 'eof_ns': None,
                                'reap_ns': 5, 'timed_out': True,
                                'error': 'TimeoutError'})
            self.assertEqual(verify.window_state(path), 'aborted')
            facts = verify.raw_boundaries(path)
            self.assertIsNone(facts['eof_ns'])
            self.assertEqual(facts['reap_ns'], 5)

    def test_surviving_reap_orders_without_a_summary_or_eof(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'slot.bin').write_bytes(verify.SLOT.pack(1, 1, *([0] * 13), 100))
            for name, idle in (('a', 100), ('b', 150)):
                window = root / name
                window.mkdir()
                (window / 'slot.bin').write_bytes(verify.SLOT.pack(*([0, 0, idle] + [0] * 13)))
                (window / 'exit.json').write_text(
                    json.dumps({'status': -9, 'retired': True, 'eof_ns': None,
                                'reap_ns': idle + 40, 'timed_out': True,
                                'error': 'TimeoutError'}) + '\n')
            segments = [(str(root / name), verify.raw_boundaries(root / name))
                        for name in ('a', 'b')]
            self.assertEqual(verify.check_chronology(segments), 2)
            # Same open at 150 but the previous close is 140: not an overlap.
            self.assertEqual(verify.check_chronology(
                [(str(root / name), verify.raw_boundaries(root / name))
                 for name in ('a', 'b')]), 2)
            # A genuinely earlier open than the previous close must fail.
            (root / 'b' / 'slot.bin').write_bytes(
                verify.SLOT.pack(*([0, 0, 130] + [0] * 13)))
            segments = [(str(root / name), verify.raw_boundaries(root / name))
                        for name in ('a', 'b')]
            with self.assertRaisesRegex(SystemExit, 'precedes the previous window close'):
                verify.check_chronology(segments)


class TerminalNoisy(HardenedTest):
    def ledger(self, root, number, status, cv):
        rows = ['\t'.join(verify.LEDGER_HEADER)]
        for i in range(1, number + 1):
            (root / f'attempt-{i:02}').mkdir()
            rows.append(f'{i}\t462\t{status}\t1.000000000000\t{cv:.12f}\t{int(cv > 0.05)}')
        (root / 'attempts.tsv').write_text('\n'.join(rows) + '\n')

    def check_formal(self, root, status):
        return verify.check_formal(root, {}, {}, {'phase': 'formal', 'status': status}, root)

    def raw_summary(self, status, cv):
        return {'status': status, 'observations': 462, 'max_ratio': 1,
                'max_cv': cv, 'noisy': int(cv > 0.05)}

    def test_fifth_noisy_is_terminal(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.ledger(root, 5, 'noisy', 0.08)
            with patch.object(verify, 'check_attempt', return_value=self.raw_summary('noisy', 0.08)) as raw:
                self.assertEqual(self.check_formal(root, 'noisy'), ('noisy', None))
                self.assertEqual(raw.call_count, 5)

    def test_early_noisy_is_a_stop_failure(self):
        for number in (1, 3):
            with self.subTest(number=number), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                self.ledger(root, number, 'noisy', 0.08)
                with self.assertRaisesRegex(SystemExit, 'terminal noisy before the fifth'):
                    self.check_formal(root, 'noisy')

    def test_a_passing_terminal_is_unaffected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.ledger(root, 1, 'pass', 0.02)
            with patch.object(verify, 'check_attempt', return_value=self.raw_summary('pass', 0.02)), \
                    patch.object(verify, 'check_allocation'):
                self.assertEqual(self.check_formal(root, 'pass'), ('pass', 1))

    def test_hard_failure_between_attempts_does_not_claim_terminal_noise(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.ledger(root, 1, 'noisy', 0.08)
            with patch.object(verify, 'check_attempt', return_value=self.raw_summary('noisy', 0.08)) as raw:
                self.assertEqual(self.check_formal(root, 'invalid'), ('invalid', None))
                raw.assert_called_once_with(root / 'attempt-01', {}, {})
                (root / 'attempt-02').mkdir()
                self.assertEqual(self.check_formal(root, 'invalid'), ('invalid', None))
                (root / 'attempt-03').mkdir()
                with self.assertRaisesRegex(SystemExit, 'directories do not match'):
                    self.check_formal(root, 'invalid')

    def test_partial_formal_attempt_cannot_hide_an_off_schedule_window(self):
        with tempfile.TemporaryDirectory() as directory:
            attempt = Path(directory)
            (attempt / 'value/1').mkdir(parents=True)
            with self.assertRaisesRegex(SystemExit, "off-schedule directory '1'"):
                verify.check_partial_attempt(attempt, {'value': [{}]}, {})



class ContainerReceipts(HardenedTest):
    def write_facts(self, root, admitted=True, read_only=True):
        facts = {'schema': 'oros-y08-timing-hardened-container-v1',
                 'containerenv': True, 'environment': 'canonical',
                 'admitted': admitted,
                 'detail': 'read-only mounts and runtime evidence verified',
                 'mounts': {'/bench/control': {'options': ['ro'], 'read_only': read_only,
                                               'mounted': True},
                            '/bench/bundle': {'options': ['ro'], 'read_only': True,
                                              'mounted': True},
                            '/bench/approval.tsv': {'options': ['ro'], 'read_only': True,
                                                    'mounted': True}}}
        path = Path(root) / 'container.json'
        path.write_text(json.dumps(facts, sort_keys=True) + '\n')
        if admitted:
            (Path(root) / 'container-started').write_text('admitted\n')
        return facts

    def test_admitted_container_passes(self):
        with tempfile.TemporaryDirectory() as directory:
            self.write_facts(directory)
            self.assertTrue(verify.check_container(directory, True)['admitted'])

    def test_writable_mount_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            self.write_facts(directory, read_only=False)
            with self.assertRaises(SystemExit):
                verify.check_container(directory, True)

    def test_missing_mount_is_a_truthful_refusal(self):
        with tempfile.TemporaryDirectory() as directory:
            facts = self.write_facts(directory, admitted=False)
            del facts['mounts']['/bench/control']
            facts['detail'] = 'container mount inventory'
            path = Path(directory) / 'container.json'
            path.write_text(json.dumps(facts))
            self.assertFalse(verify.check_container(directory, False)['admitted'])
            facts['containerenv'] = False
            facts['detail'] = 'container runtime evidence missing'
            path.write_text(json.dumps(facts))
            self.assertFalse(verify.check_container(directory, False)['admitted'])

    def test_runner_rejects_a_replacement_manifest_and_member_after_approval(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            facts = self.write_facts(root)
            output = root / 'out'
            output.mkdir()
            control = root / 'control'
            control.mkdir()
            member = control / 'helper'
            design = control / 'design.sha256'
            member.write_text('approved helper\n')
            design.write_text('approved design\n')
            manifest = control / 'SHA256SUMS'
            manifest.write_text(f'{runner.digest(member)}  helper\n')
            executable = runner.digest(manifest)
            archive = 'a' * 64
            approval = root / 'approval.tsv'
            approval.write_text(
                'scope\tvalue\n'
                f'design-manifest\t{runner.digest(design)}\n'
                f'executable-manifest\t{executable}\n'
                f'control-archive\t{archive}\n'
                'clock-correctness\tapproved\n'
                'evidence-custody\tapproved\n'
                'authorization\tpreflight-then-formal\n')
            read_bytes = Path.read_bytes

            def swap_after_manifest_read(path):
                content = read_bytes(path)
                if path == approval:
                    member.write_text('substituted helper\n')
                    manifest.write_text(f'{runner.digest(member)}  helper\n')
                return content

            with patch.multiple(runner, CONTROL=control, OUT=output, APPROVAL=approval,
                                ENV=dict(os.environ)), \
                    patch.object(Path, 'read_bytes', swap_after_manifest_read), \
                    patch.object(runner, 'container_facts', return_value=facts), \
                    patch.object(runner.os, 'statvfs', return_value=Mock(f_flag=os.ST_RDONLY)), \
                    patch.object(runner.gate, 'check_bundle') as bundle:
                self.assertEqual(runner.main(['campaign', executable, archive]), 2)
            bundle.assert_not_called()
            verdict = json.loads((output / 'campaign.json').read_text())
            self.assertEqual(verdict, {'detail': 'mounted control member changed: helper',
                                       'phase': 'preflight', 'status': 'invalid'})
            self.assertTrue((output / 'container-started').is_file())
            self.assertFalse((output / 'input-verified.tsv').exists())

    def test_host_only_evidence_does_not_stand_in(self):
        with tempfile.TemporaryDirectory() as directory:
            facts = self.write_facts(directory)
            (Path(directory) / 'container-started').unlink()
            with self.assertRaises(SystemExit):
                verify.check_container(directory, True)
            Path(directory, 'container.json').unlink()
            (Path(directory) / 'container-started').write_text('admitted\n')
            with self.assertRaises(SystemExit):
                verify.check_container(directory, True)
            verify.DESIGN = DESIGN

    def test_receipt_requires_container_context(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            facts = self.write_facts(root)
            admitted = ('scope\tvalue\ndesign-manifest\t%s\nexecutable-manifest\t%s\n'
                        'control-archive\t%s\ncontainer-image\tsha256:%s\n'
                        'workload-tar\t%s\ncontainer-name\t%s\n' %
                        (DESIGN, 'd' * 64, 'e' * 64, verify.IMAGE, verify.WORKLOAD,
                         recovery.container_name(DESIGN)))
            (root / 'input-admitted.tsv').write_text(admitted)
            (root / 'design-manifest').write_text('design bytes\n')
            verify.DESIGN = verify.digest(root / 'design-manifest')
            admitted = admitted.replace(DESIGN, verify.DESIGN).replace(
                recovery.container_name(DESIGN), recovery.container_name(verify.DESIGN))
            (root / 'input-admitted.tsv').write_text(admitted)
            self.assertFalse(verify.check_receipts(root, 'd' * 64, None, 'e' * 64))
            verified = ('scope\tvalue\nworkload-tar\t%s\ncontrol-manifest\t%s\n'
                        'container-image\t%s\ndesign-manifest\t%s\ncontainer-context\t%s\n' %
                        (verify.WORKLOAD, 'd' * 64, verify.IMAGE_ID, DESIGN,
                         verify.digest(root / 'container.json')))
            verified = verified.replace(DESIGN, verify.DESIGN)
            (root / 'input-verified.tsv').write_text(verified)
            self.assertTrue(verify.check_receipts(root, 'd' * 64, None, 'e' * 64))
            (root / 'input-verified.tsv').write_text(verified.replace(
                verify.digest(root / 'container.json'), 'f' * 64))
            with self.assertRaisesRegex(SystemExit, 'container context'):
                verify.check_receipts(root, 'd' * 64, None, 'e' * 64)
            self.assertTrue(facts['containerenv'])

    def test_missing_container_facts_cannot_carry_a_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'input-admitted.tsv').write_text('scope\tvalue\n')
            (root / 'input-verified.tsv').write_text('scope\tvalue\n')
            with self.assertRaises(SystemExit):
                verify.check_receipts(root, 'd' * 64, None, 'e' * 64)


class HostLaunch(HardenedTest):
    def test_nonzero_launch_still_records_retirement_state(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, 'host-launch.json').write_text(json.dumps(
                {'schema': 'oros-y08-timing-hardened-host-launch-v1', 'podman-exit': 125,
                 'container-name': recovery.container_name(DESIGN),
                 'container-started': False}, sort_keys=True) + '\n')
            self.assertEqual(verify.check_host_launch(directory, None)['podman-exit'], 125)

    def test_recovery_states_must_match_the_archive(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            record = recovery.attestation(DESIGN, 'present', '125',
                                          'absent-at-recovery', 'present')
            (root / 'recovery.json').write_text(recovery.render(record))
            (root / 'host-launch.json').write_text('{}\n')
            (root / 'runner-exit').write_text('125\n')
            # Agreement first: no admission file and an attestation that says so.
            self.assertEqual(verify.check_recovery(root, 'd' * 64)['terminal-rc'], 70)
            # Then a file that contradicts the attestation must be refused.
            (root / 'input-admitted.tsv').write_text('scope\tvalue\n')
            with self.assertRaisesRegex(SystemExit, 'host admission state disagrees'):
                verify.check_recovery(root, 'd' * 64)
            (root / 'input-admitted.tsv').unlink()
            (root / 'runner-exit').write_text('7\n')
            with self.assertRaisesRegex(SystemExit, 'attested runner-exit disagrees'):
                verify.check_recovery(root, 'd' * 64)

    def test_truthful_runner_verdict_is_retained_not_promoted(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            record = recovery.attestation(DESIGN, 'present', '0', 'present', 'present')
            (root / 'recovery.json').write_text(recovery.render(record))
            (root / 'host-launch.json').write_text('{}\n')
            (root / 'input-admitted.tsv').write_text('scope\tvalue\n')
            (root / 'runner-exit').write_text('0\n')
            (root / 'campaign.json').write_text(
                '{"detail":"formal pass","phase":"formal","status":"pass"}\n')
            self.assertEqual(verify.check_recovery(root, 'd' * 64)['terminal-rc'], 70)
            (root / 'campaign.json').write_text('{"phase":"formal","status":"pass"}\n')
            with self.assertRaises(SystemExit):
                verify.check_recovery(root, 'd' * 64)

    def test_absent_host_artifacts_are_proven_absent(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.assertIsNone(verify.check_host_launch(root, {
                'host-launch': 'absent-at-recovery'}))
            (root / 'host-launch.json').write_text('{}\n')
            with self.assertRaises(SystemExit):
                verify.check_host_launch(root, {'host-launch': 'absent-at-recovery'})

    def test_other_container_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, 'host-launch.json').write_text(json.dumps(
                {'schema': 'oros-y08-timing-hardened-host-launch-v1', 'podman-exit': 0,
                 'container-name': recovery.container_name('c' * 64),
                 'container-started': True}, sort_keys=True) + '\n')
            with self.assertRaises(SystemExit):
                verify.check_host_launch(directory, None)


class Scripts(HardenedTest):
    def scripts(self):
        return [path for path in HERE.iterdir()
                if path.suffix in ('.sh', '.py') and path.is_file()]

    def test_shell_and_python_parse(self):
        for path in HERE.glob('*.sh'):
            subprocess.run(['bash', '-n', str(path)], check=True)
        for path in HERE.glob('*.py'):
            compile(path.read_text(), str(path), 'exec')

    def test_no_second_campaign_registry_or_v3_design(self):
        worker = (HERE / 'worker.sh').read_text()
        transport = (HERE / 'transport.sh').read_text()
        for text in (worker, transport):
            self.assertIn('oros-y08-timing-hardened-campaigns', text)
            self.assertNotIn('a2666bb08eeeb9748c005037542f0d7c02611891f3961deefe54650566ec88af', text)
        self.assertNotIn('oros-y08-timing-campaigns/', worker)

    def test_worker_refuses_replay_and_requires_retirement(self):
        worker = (HERE / 'worker.sh').read_text()
        self.assertIn('require_absent', worker)
        self.assertIn('container retirement unproven', (HERE / 'probe.sh').read_text())
        self.assertIn('supervisor still running', worker)
        self.assertIn('--name "$container"', worker)
        self.assertNotIn('execute)', worker)
        # Every entry point must carry the digest of the current design files,
        # and that digest must not be the historical v3 design.
        import hashlib
        design = hashlib.sha256((HERE / 'design.sha256').read_bytes()).hexdigest()
        for name in ('worker.sh', 'transport.sh', 'freeze.sh'):
            self.assertIn(f'design={design}', (HERE / name).read_text(), name)
        self.assertNotEqual(design,
                            'a2666bb08eeeb9748c005037542f0d7c02611891f3961deefe54650566ec88af')
        self.assertIn('HARDENED_DESIGN', (HERE / 'verify.py').read_text())

    def test_transport_recovery_is_lock_aware(self):
        transport = (HERE / 'transport.sh').read_text()
        self.assertIn('supervisor_retired', transport)
        self.assertIn('worker.sh" recover', transport)
        self.assertNotIn('input-verified.tsv.part\' ||', transport)

    def test_historical_schema_requires_pinned_verifier(self):
        source = (HERE / 'verify.py').read_text()
        self.assertIn('V3_VERIFIER_SHA256', source)
        self.assertIn('--schema', source)
        self.assertIn('yjson-y08-timing-v3', source)

    def test_claim_lock_is_held_until_started(self):
        worker = (HERE / 'worker.sh').read_text()
        started = worker.index('mkdir -m700 started')
        released = worker.index('exec 7>&-')
        self.assertLess(started, released)
        self.assertIn('runner-exit.part', worker)

    def test_synthetic_selfcheck_is_successor_owned(self):
        runner = (HERE / 'runner.py').read_text()
        sources = (HERE / 'sources.tsv').read_text()
        self.assertIn("CONTROL/'test_synthetic.py'", runner)
        self.assertNotIn('test_executor.py', sources)
        self.assertIn('control/test_synthetic.py', sources)
        verifier = (HERE / 'verify.py').read_text()
        self.assertIn("'test_synthetic.py'", verifier)

    def test_probe_is_a_control_member(self):
        worker = (HERE / 'worker.sh').read_text()
        freeze = (HERE / 'freeze.sh').read_text()
        self.assertIn('. ./control/probe.sh', worker)
        self.assertIn('probe.sh', worker)
        self.assertIn('probe.sh', freeze)
        sources = (HERE / 'sources.tsv').read_text()
        self.assertIn('control/probe.sh', sources)

    def test_receipt_is_written_only_after_input_checks(self):
        runner = (HERE / 'runner.py').read_text()
        self.assertIn('if inputs_verified and (OUT/\'container.json\').is_file():', runner)
        self.assertIn('inputs_verified=True', runner)

    def test_verifier_requires_container_admission_for_a_pass(self):
        source = (HERE / 'verify.py').read_text()
        self.assertIn('formal pass: the container never started', source)
        self.assertIn('formal pass: no container verification receipt', source)
        self.assertIn('formal pass: container admission was not verified', source)
        self.assertIn('check_host_start_failure', source)

    def test_sources_manifest_pins_every_import(self):
        rows = [line.split('\t') for line in (HERE / 'sources.tsv').read_text().splitlines()[1:]]
        roles = {row[0] for row in rows}
        self.assertEqual(roles, {'helper', 'reference', 'owned'})
        helpers = {row[2]: row[3] for row in rows if row[0] == 'helper'}
        self.assertEqual(len(helpers), 7)
        self.assertEqual(len({row[3] for row in rows if row[0] == 'reference'}), 5)
        for digest in list(helpers.values()):
            self.assertRegex(digest, r'^[a-f0-9]{64}$')


if __name__ == '__main__':
    unittest.main(exit=True)
