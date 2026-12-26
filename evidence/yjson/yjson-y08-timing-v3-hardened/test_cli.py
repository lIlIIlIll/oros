"""End-to-end CLI tests for the hardened verifier; no workload or container runs.

These drive the documented five-argument command line against an archive built
from the real design/inputs bytes, so dispatch, the host-start-failure branch and
the formal-pass admission gate are exercised as the operator would invoke them.
"""
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
V3 = HERE.parent / 'yjson-y08-timing-v3'
sys.path.insert(0, str(HERE))
import recovery

REFERENCE = HERE.parent / 'yjson-y08-normal-gc-timing'
DESIGN = '33231be77436b7a4799b9a120f4eb75402782c18756cd88e74f8799cff6dccee'
WORKLOAD = '6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8'
IMAGE = '5d7d4095befb7be2b30678f87d9717b0bacc5b21e0564dac8dbfc521df645aed'
CONTAINER = 'ol-y08-h-' + DESIGN[:24]
REFERENCES = ('value-samples.tsv', 'typed-dom-samples.tsv', 'native-samples.tsv',
              'exact-samples.tsv', 'allocation.tsv')


def digest_bytes(data):
    return hashlib.sha256(data).hexdigest()


def digest(path):
    return digest_bytes(Path(path).read_bytes())


def build_control(root):
    """A control tree with the real design bytes and the frozen reference tables."""
    control = Path(root) / 'control'
    (control / 'reference').mkdir(parents=True)
    files = {
        'design.sha256': (HERE / 'design.sha256').read_bytes(),
        'inputs.tsv': (HERE / 'inputs.tsv').read_bytes(),
        'protocol.md': (HERE / 'protocol.md').read_bytes(),
        'sources.tsv': (HERE / 'sources.tsv').read_bytes(),
        'clock-sites.tsv': (V3 / 'clock-sites.tsv').read_bytes(),
    }
    for name in ('runner.py', 'gate.py', 'warm', 'observer', 'clock.so', 'slot.h',
                 'warm.c', 'observer.c', 'clock.c', 'test_synthetic.py'):
        files[name] = f'synthetic {name}\n'.encode()
    for name, payload in files.items():
        (control / name).write_bytes(payload)
    for name in REFERENCES:
        (control / 'reference' / name).write_bytes((REFERENCE / name).read_bytes())
    lines = [f'{digest(control / name)}  {name}' for name in sorted(files)]
    lines += [f'{digest(control / "reference" / name)}  reference/{name}'
              for name in REFERENCES]
    (control / 'SHA256SUMS').write_text('\n'.join(lines) + '\n')
    assert digest(control / 'design.sha256') == DESIGN
    return control


def build_archive(root, control, executable, control_sha, with_verdict):
    """A sealed host-start failure, or the same prefix plus a claimed pass."""
    tree = Path(root) / 'out'
    tree.mkdir()
    (tree / 'design-manifest').write_bytes((HERE / 'design.sha256').read_bytes())
    (tree / 'execution-approval.tsv').write_text(
        'scope\tvalue\n'
        f'design-manifest\t{DESIGN}\n'
        f'executable-manifest\t{executable}\n'
        f'control-archive\t{control_sha}\n'
        'clock-correctness\tapproved\n'
        'evidence-custody\tapproved\n'
        'authorization\tpreflight-then-formal\n')
    (tree / 'input-admitted.tsv').write_text(
        'scope\tvalue\n'
        f'design-manifest\t{DESIGN}\n'
        f'executable-manifest\t{executable}\n'
        f'control-archive\t{control_sha}\n'
        f'container-image\tsha256:{IMAGE}\n'
        f'workload-tar\t{WORKLOAD}\n'
        f'container-name\t{CONTAINER}\n')
    (tree / 'runner.log').write_text('podman: image not found\n')
    (tree / 'runner-exit').write_text('125\n')
    # A claimed pass carries no container evidence: the host record still says
    # Podman never started one, which contradicts runner-exit=0.
    (tree / 'host-launch.json').write_text(
        '{"container-name":"%s","container-started":false,"podman-exit":%d,'
        '"schema":"oros-y08-timing-hardened-host-launch-v1"}\n'
        % (CONTAINER, 0 if with_verdict else 125))
    if with_verdict:
        (tree / 'runner-exit').write_text('0\n')
        (tree / 'campaign.json').write_text(
            '{"detail":"preflight pass; formal pass","phase":"formal","status":"pass"}\n')
    return pack_tree(tree)


def _normalize(member):
    member.uid = member.gid = 0
    member.uname = member.gname = ''
    member.mtime = 0
    return member


def pack_tree(tree):
    result = tree.parent / 'result.tar'
    with tarfile.open(result, 'w', format=tarfile.USTAR_FORMAT) as archive:
        for path in sorted(tree.rglob('*')):
            archive.add(path, arcname=f'./{path.relative_to(tree)}',
                        recursive=False, filter=_normalize)
    return result


def add_container_archive(root, control, executable, control_sha, admitted, marker):
    """An exit-2 archive that records a container-side refusal truthfully."""
    tree = Path(root) / 'out'
    tree.mkdir()
    (tree / 'design-manifest').write_bytes((HERE / 'design.sha256').read_bytes())
    approval = ('scope\tvalue\n'
                f'design-manifest\t{DESIGN}\n'
                f'executable-manifest\t{executable}\n'
                f'control-archive\t{control_sha}\n'
                'clock-correctness\tapproved\n'
                'evidence-custody\tapproved\n'
                'authorization\tpreflight-then-formal\n')
    (tree / 'execution-approval.tsv').write_text(approval)
    (tree / 'input-admitted.tsv').write_text(
        'scope\tvalue\n'
        f'design-manifest\t{DESIGN}\n'
        f'executable-manifest\t{executable}\n'
        f'control-archive\t{control_sha}\n'
        f'container-image\tsha256:{IMAGE}\n'
        f'workload-tar\t{WORKLOAD}\n'
        f'container-name\t{CONTAINER}\n')
    facts = {'schema': 'oros-y08-timing-hardened-container-v1',
             'containerenv': True, 'environment': 'canonical', 'admitted': admitted,
             'detail': 'read-only mounts and runtime evidence verified' if admitted
             else '/bench/approval.tsv is not mounted read-only in the container',
             'mounts': {name: {'options': ['ro' if readonly else 'rw'],
                               'read_only': readonly, 'mounted': True}
                        for name, readonly in (('/bench/control', True), ('/bench/bundle', True),
                                               ('/bench/approval.tsv', admitted))}}
    detail = 'workload manifest mismatch' if admitted else facts['detail']
    (tree / 'container.json').write_text(json.dumps(facts, sort_keys=True) + '\n')
    if marker:
        (tree / 'container-started').write_text('admitted\n')
    (tree / 'runner.log').write_text(f'invalid: {detail}\n')
    (tree / 'runner-exit').write_text('2\n')
    (tree / 'campaign.json').write_text(
        json.dumps({'detail': detail, 'phase': 'preflight', 'status': 'invalid'}) + '\n')
    (tree / 'host-launch.json').write_text(
        '{"container-name":"%s","container-started":%s,"podman-exit":2,'
        '"schema":"oros-y08-timing-hardened-host-launch-v1"}\n'
        % (CONTAINER, str(marker).lower()))
    return pack_tree(tree)


def build_post_start(root, control, executable, control_sha, verdict=None,
                     marker=True):
    """Podman started the container, then it was killed before normal shutdown."""
    tree = Path(root) / 'out'
    tree.mkdir()
    (tree / 'design-manifest').write_bytes((HERE / 'design.sha256').read_bytes())
    (tree / 'execution-approval.tsv').write_text(
        'scope\tvalue\n'
        f'design-manifest\t{DESIGN}\n'
        f'executable-manifest\t{executable}\n'
        f'control-archive\t{control_sha}\n'
        'clock-correctness\tapproved\n'
        'evidence-custody\tapproved\n'
        'authorization\tpreflight-then-formal\n')
    (tree / 'input-admitted.tsv').write_text(
        'scope\tvalue\n'
        f'design-manifest\t{DESIGN}\n'
        f'executable-manifest\t{executable}\n'
        f'control-archive\t{control_sha}\n'
        f'container-image\tsha256:{IMAGE}\n'
        f'workload-tar\t{WORKLOAD}\n'
        f'container-name\t{CONTAINER}\n')
    (tree / 'container.json').write_text(
        '{"admitted":true,"containerenv":true,"detail":"verified","environment":"canonical",'
        '"mounts":{"/bench/approval.tsv":{"options":["ro"],"read_only":true,"mounted":true},'
        '"/bench/bundle":{"options":["ro"],"read_only":true,"mounted":true},'
        '"/bench/control":{"options":["ro"],"read_only":true,"mounted":true}},'
        '"schema":"oros-y08-timing-hardened-container-v1"}\n')
    if marker:
        (tree / 'container-started').write_text('admitted\n')
    (tree / 'runner.log').write_text('killed during preflight\n')
    if verdict is not None:
        (tree / 'campaign.json').write_text(
            '{"detail":"%s","phase":"preflight","status":"%s"}\n' % (verdict, verdict))
        (tree / 'input-verified.tsv.part').write_text('scope\tvalue\n')
    (tree / 'runner-exit').write_text('137\n')
    (tree / 'host-launch.json').write_text(
        '{"container-name":"%s","container-started":%s,"podman-exit":137,'
        '"schema":"oros-y08-timing-hardened-host-launch-v1"}\n'
        % (CONTAINER, str(marker).lower()))
    return pack_tree(tree)


class Cli(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.control = build_control(self.root)
        self.executable = digest(self.control / 'SHA256SUMS')
        self.control_sha = 'c' * 64

    def tearDown(self):
        self.tmp.cleanup()

    def verify(self, result, extracted):
        return subprocess.run(
            [sys.executable, '-I', '-B', str(HERE / 'verify.py'), '--schema', 'hardened',
             str(result), self.executable, self.control_sha, str(self.control),
             str(extracted)],
            capture_output=True, text=True, timeout=120)

    def test_documented_five_arguments_reach_the_archive(self):
        result = build_archive(self.root, self.control, self.executable,
                               self.control_sha, with_verdict=False)
        completed = self.verify(result, self.root / 'extract')
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertNotIn('usage:', completed.stderr)
        self.assertIn('PASS host start failure', completed.stdout)

    def test_host_start_failure_needs_no_container_verdict(self):
        result = build_archive(self.root, self.control, self.executable,
                               self.control_sha, with_verdict=False)
        completed = self.verify(result, self.root / 'extract')
        self.assertIn('raw archive sha256', completed.stdout)

    def test_claimed_pass_without_container_admission_is_rejected(self):
        result = build_archive(self.root, self.control, self.executable,
                               self.control_sha, with_verdict=True)
        completed = self.verify(result, self.root / 'extract')
        self.assertNotEqual(completed.returncode, 0)
        self.assertNotIn('PASS formal pass', completed.stdout)
        self.assertIn('verdict requires committed container admission', completed.stderr)

    def test_post_start_termination_is_accepted_as_failure(self):
        result = build_post_start(self.root, self.control, self.executable,
                                  self.control_sha)
        completed = self.verify(result, self.root / 'extract-post-start')
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn('PASS post-start termination', completed.stdout)

    def test_post_start_keeps_verdict_and_follows_exit_137(self):
        result = build_post_start(self.root, self.control, self.executable,
                                  self.control_sha, verdict='invalid')
        completed = self.verify(result, self.root / 'extract-verdict-137')
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn('PASS post-start termination', completed.stdout)
        self.assertIn('retained runner verdict invalid', completed.stdout)
        self.assertNotIn('PASS preflight', completed.stdout)

    def test_post_start_before_marker_keeps_admitted_facts(self):
        # `container.json` says admitted; the kill landed before the marker.
        result = build_post_start(self.root, self.control, self.executable,
                                  self.control_sha, verdict=None, marker=False)
        completed = self.verify(result, self.root / 'extract-no-marker')
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn('PASS post-start termination', completed.stdout)

    def test_recovery_cannot_retain_a_formal_verdict_before_admission(self):
        build_post_start(self.root, self.control, self.executable, self.control_sha, marker=False)
        tree = self.root / 'out'
        (tree / 'recovery.json').write_text(recovery.render(
            recovery.attestation(DESIGN, 'present', '137', 'present', 'present')))
        (tree / 'campaign.json').write_text(
            '{"detail":"claimed pass","phase":"formal","status":"pass"}\n')
        completed = self.verify(pack_tree(tree), self.root / 'extract-impossible-recovered-verdict')
        self.assertNotIn('PASS recovered failure', completed.stdout)
        self.assertIn('verdict requires committed container admission', completed.stderr)

    def test_recovery_keeps_early_container_and_scheduled_prefix(self):
        build_post_start(self.root, self.control, self.executable,
                         self.control_sha, marker=False)
        tree = self.root / 'out'
        (tree / 'recovery.json').write_text(recovery.render(
            recovery.attestation(DESIGN, 'present', '137', 'present', 'present')))
        (tree / 'input-verified.tsv.part').write_text('scope\tvalue\n')
        (tree / 'timing/attempt-01/value/001').mkdir(parents=True)
        (tree / 'synthetic/hold').mkdir(parents=True)
        (tree / 'synthetic/hold/stdout').write_text('start\n')
        for number, timestamp in ((1, 100), (3, 200)):
            window = tree / 'preflight' / '01' / f'{number:02d}'
            window.mkdir(parents=True)
            (window / 'slot.bin').write_bytes(struct.pack('<16Q', 0, 0, timestamp, *[0] * 13))
            (window / 'exit.json').write_text(
                '{"status":-9,"eof_ns":null,"reap_ns":400,"retired":true,'
                '"timed_out":true,"error":"TimeoutError"}\n')
        completed = self.verify(pack_tree(tree), self.root / 'extract-recovery-without-marker')
        self.assertNotIn('PASS recovered failure', completed.stdout)
        self.assertIn('exists without committed container admission', completed.stderr)
        # The killed client recorded false before the original container wrote
        # its marker. Retirement then sealed both truthful observations.
        (tree / 'container-started').write_text('admitted\n')
        completed = self.verify(pack_tree(tree), self.root / 'extract-recovery-without-ledger')
        self.assertNotIn('PASS recovered failure', completed.stdout)
        self.assertIn('preflight: item started before its ledger', completed.stderr)
        (tree / 'preflight/items.tsv').write_text('item\telf\tfixture\tmode\tratio\tstatus\n')
        result = pack_tree(tree)
        completed = self.verify(result, self.root / 'extract-recovery-with-gap')
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn('PASS recovered failure 70', completed.stdout)
        self.assertIn('0 complete and 3 incomplete retained windows', completed.stdout)
        self.assertNotIn('PASS formal pass', completed.stdout)
        lane = tree / 'timing/attempt-01/value'
        (lane / '001').rename(lane / '1')
        completed = self.verify(pack_tree(tree), self.root / 'extract-recovery-renamed')
        self.assertNotIn('PASS recovered failure', completed.stdout)
        self.assertIn("off-schedule directory '1'", completed.stderr)
        (lane / '1').rename(lane / '001')
        (tree / 'preflight/01/03').rename(tree / 'preflight/01/02')
        completed = self.verify(pack_tree(tree), self.root / 'extract-recovery-overlap')
        self.assertNotIn('PASS recovered failure', completed.stdout)
        self.assertIn('idle start precedes the previous window close', completed.stderr)
        for number, reap in (('01', 400), ('02', 300)):
            window = tree / 'preflight/01' / number
            (window / 'slot.bin').unlink()
            (window / 'exit.json').write_text(json.dumps(
                {'status': -9, 'eof_ns': None, 'reap_ns': reap,
                 'retired': True, 'timed_out': True, 'error': 'TimeoutError'}))
        completed = self.verify(pack_tree(tree), self.root / 'extract-reap-only-overlap')
        self.assertNotIn('PASS recovered failure', completed.stdout)
        self.assertIn('retained timestamp precedes the previous window close', completed.stderr)

    def test_normal_failure_without_fixtures_cannot_hide_preflight_windows(self):
        add_container_archive(self.root, self.control, self.executable,
                              self.control_sha, admitted=True, marker=True)
        tree = self.root / 'out'
        (tree / 'campaign.json').write_text(
            '{"detail":"fixture copy failed","phase":"preflight","status":"invalid"}\n')
        (tree / 'input-verified.tsv').write_text(
            'scope\tvalue\n'
            f'workload-tar\t{WORKLOAD}\n'
            f'control-manifest\t{self.executable}\n'
            f'container-image\tsha256:{IMAGE}\n'
            f'design-manifest\t{DESIGN}\n'
            f'container-context\t{digest(tree / "container.json")}\n')
        completed = self.verify(pack_tree(tree), self.root / 'extract-before-fixtures')
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn('PASS preflight invalid before fixtures', completed.stdout)
        (tree / 'preflight/01/01').mkdir(parents=True)
        completed = self.verify(pack_tree(tree), self.root / 'extract-no-fixtures-no-ledger')
        self.assertIn('preflight: item started before its ledger', completed.stderr)
        (tree / 'preflight/items.tsv').write_text('item\telf\tfixture\tmode\tratio\tstatus\n')
        completed = self.verify(pack_tree(tree), self.root / 'extract-no-fixtures-with-ledger')
        self.assertNotIn('PASS preflight', completed.stdout)
        self.assertIn('preflight: evidence exists without frozen fixtures', completed.stderr)

    def test_refused_mount_is_accepted_as_failure_evidence(self):
        result = add_container_archive(self.root, self.control, self.executable,
                                       self.control_sha, admitted=False, marker=False)
        completed = self.verify(result, self.root / 'extract-refused')
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn('preflight invalid', completed.stdout)
        self.assertNotIn('PASS formal pass', completed.stdout)
        tree = self.root / 'out'
        verdict_path = tree / 'campaign.json'
        verdict = json.loads(verdict_path.read_text())
        verdict['detail'] = 'workload manifest mismatch'
        verdict_path.write_text(json.dumps(verdict))
        completed = self.verify(pack_tree(tree), self.root / 'extract-refusal-verdict-mismatch')
        self.assertIn('verdict disagrees with container admission refusal', completed.stderr)
        facts_path = tree / 'container.json'
        facts = json.loads(facts_path.read_text())
        facts['detail'] = verdict['detail']
        facts_path.write_text(json.dumps(facts))
        completed = self.verify(pack_tree(tree), self.root / 'extract-refusal-predicate-mismatch')
        self.assertIn('refusal detail disagrees with observed predicates', completed.stderr)

    def test_admitted_then_workload_failure_is_accepted(self):
        result = add_container_archive(self.root, self.control, self.executable,
                                       self.control_sha, admitted=True, marker=True)
        completed = self.verify(result, self.root / 'extract-admitted')
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIn('preflight invalid', completed.stdout)

    def test_preflight_cannot_claim_a_terminal_noisy_result(self):
        add_container_archive(self.root, self.control, self.executable,
                              self.control_sha, admitted=True, marker=True)
        tree = self.root / 'out'
        (tree / 'campaign.json').write_text(
            '{"detail":"noisy","phase":"preflight","status":"noisy"}\n')
        completed = self.verify(pack_tree(tree), self.root / 'extract-preflight-noise')
        self.assertNotIn('PASS preflight', completed.stdout)
        self.assertIn('bad status for preflight phase', completed.stderr)

    def test_retained_v3_control_is_rejected(self):
        # A v3 design manifest cannot be verified under the hardened schema, even
        # when the supplied manifest is re-signed to match it.
        v3 = HERE.parent / 'yjson-y08-timing-v3'
        (self.control / 'design.sha256').write_bytes((v3 / 'design.sha256').read_bytes())
        sums = self.control / 'SHA256SUMS'
        lines = [line for line in sums.read_text().splitlines()
                 if not line.endswith('  design.sha256')]
        lines.append(f'{digest(self.control / "design.sha256")}  design.sha256')
        sums.write_text('\n'.join(sorted(lines)) + '\n')
        self.executable = digest(sums)
        result = build_archive(self.root, self.control, self.executable,
                               self.control_sha, with_verdict=False)
        completed = self.verify(result, self.root / 'extract-v3-control')
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn('design.sha256 is not the frozen design', completed.stderr)

    def test_schema_selector_default_is_the_hardened_schema(self):
        result = build_archive(self.root, self.control, self.executable,
                               self.control_sha, with_verdict=False)
        completed = subprocess.run(
            [sys.executable, '-I', '-B', str(HERE / 'verify.py'), str(result),
             self.executable, self.control_sha, str(self.control),
             str(self.root / 'extract2')],
            capture_output=True, text=True, timeout=120)
        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertIn('PASS host start failure', completed.stdout)

    def test_host_start_failure_rejects_runner_fixtures(self):
        result = build_archive(self.root, self.control, self.executable,
                               self.control_sha, with_verdict=False)
        tree = self.root / 'out'
        (tree / 'input-fixtures').mkdir()
        (tree / 'input-fixtures' / 'small.json').write_text('[]')
        pack_tree(tree)
        completed = self.verify(result, self.root / 'extract-fixtures')
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn('input-fixtures exists without a container run', completed.stderr)
        (tree / 'input-fixtures/small.json').unlink()
        (tree / 'input-fixtures').rmdir()
        (tree / 'topology.json.part').write_text('{')
        completed = self.verify(pack_tree(tree), self.root / 'extract-staged-topology')
        self.assertNotIn('PASS host start failure', completed.stdout)
        self.assertIn('topology.json.part exists without a container run', completed.stderr)

    def test_historical_schema_delegates_to_the_retained_verifier(self):
        completed = subprocess.run(
            [sys.executable, '-I', '-B', str(HERE / 'verify.py'), '--schema', 'v3',
             str(self.root / 'missing.tar'), self.executable, self.control_sha,
             str(self.control), str(self.root / 'x')],
            capture_output=True, text=True, timeout=120)
        self.assertNotEqual(completed.returncode, 0)
        self.assertIn('result archive missing', completed.stderr)


if __name__ == '__main__':
    unittest.main(exit=True)
