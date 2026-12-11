"""Mock end-to-end recovery tests for the hardened worker and transport.

No Podman image, SSH host or workload process is used: a fake `podman` reports
container presence and a fake `ssh` runs the remote script locally against a
disposable HOME. This exercises the real shell scripts, not a reimplementation.
"""
import fcntl
import hashlib
import os
import json
from pathlib import Path
import subprocess
import shutil
import sys
import tempfile
import textwrap
import time
import unittest

HERE = Path(__file__).resolve().parent
DESIGN = '33231be77436b7a4799b9a120f4eb75402782c18756cd88e74f8799cff6dccee'
WORKLOAD = '6a3f6bc7872ba27d7eac1fef908b9bcf650b2036f28a9160ee275c3bbe2aaaf8'
IMAGE = '5d7d4095befb7be2b30678f87d9717b0bacc5b21e0564dac8dbfc521df645aed'
CONTAINER = 'ol-y08-h-' + DESIGN[:24]


def digest_bytes(data):
    return hashlib.sha256(data).hexdigest()


def digest(path):
    return digest_bytes(Path(path).read_bytes())


class Campaign:
    """A disposable campaign registry shaped exactly as the scripts expect."""

    def __init__(self, home):
        self.home = Path(home)
        self.root = self.home / '.cache' / 'oros-y08-timing-hardened-campaigns' / DESIGN
        self.control = self.root / 'control'
        self.out = self.root / 'out'
        self.bin = self.home / 'bin'
        self.bin.mkdir(parents=True)
        self.write_podman()
        self.write_ssh()

    def write_podman(self):
        script = self.bin / 'podman'
        script.write_text(textwrap.dedent('''\
            #!/usr/bin/env bash
            set -euo pipefail
            case ${1-} in
                container)
                    [[ ${2-} == exists ]] || exit 64
                    [[ -n ${3-} ]] || exit 64
                    if [[ -f $FAKE_PROBE_EXIT ]]; then
                        exit "$(<"$FAKE_PROBE_EXIT")"
                    fi
                    [[ $(<"$FAKE_CONTAINER_PRESENT") == 1 ]] && exit 0
                    exit 1 ;;
                image)
                    printf 'sha256:%s\\n' "$FAKE_IMAGE" ;;
                *) exit 64 ;;
            esac
        '''))
        script.chmod(0o755)

    def write_ssh(self):
        """Run the requested remote command locally, dropping options and host."""
        script = self.bin / 'ssh'
        script.write_text(textwrap.dedent('''\
            #!/usr/bin/env bash
            set -euo pipefail
            while [[ ${1-} == -* ]]; do
                case $1 in
                    -o) shift 2 ;;
                    *) shift ;;
                esac
            done
            [[ $# -ge 1 ]] || exit 64
            shift
            if [[ $# -eq 1 ]]; then
                exec bash -c "$1"
            fi
            exec "$@"
        '''))
        script.chmod(0o755)

    def prepare(self, container_present=False):
        for directory in (self.control / 'reference', self.out, self.root / 'executing',
                          self.root / 'started'):
            directory.mkdir(parents=True, exist_ok=True)
        # The design manifest must hash to the pinned design, so the design triple
        # and every script are the real successor bytes, not stubs.
        for name in ('protocol.md', 'inputs.tsv', 'sources.tsv', 'design.sha256',
                     'worker.sh', 'probe.sh', 'runner.py', 'verify.py', 'recovery.py',
                     'transport.sh'):
            source = HERE / name
            target = self.control / name
            target.write_bytes(source.read_bytes())
            target.chmod(0o755 if name.endswith('.sh') else 0o644)
        for name in ('warm', 'observer', 'clock.so'):
            (self.control / name).write_bytes(f'pinned {name}\n'.encode())
            (self.control / name).chmod(0o755)
        (self.control / 'clock-sites.tsv').write_bytes(
            (HERE.parent / 'yjson-y08-timing-v3' / 'clock-sites.tsv').read_bytes())
        (self.control / 'reference' / 'value-samples.tsv').write_text('frozen\n')
        # The manifest pins this exact worker and every required member.
        sums = ''.join(f'{digest(self.control / name)}  {name}\n'
                       for name in sorted(p.name for p in self.control.iterdir()
                                          if p.is_file() and p.name != 'SHA256SUMS'))
        sums += ''.join(f'{digest(self.control / "reference" / name)}  reference/{name}\n'
                        for name in sorted(p.name for p in (self.control / 'reference').iterdir()))
        (self.control / 'SHA256SUMS').write_text(sums)
        (self.root / 'control.tgz').write_bytes(b'control archive bytes\n')
        self.control_sha = digest(self.root / 'control.tgz')
        self.approved = digest(self.control / 'SHA256SUMS')
        approval = ('scope\tvalue\n'
                    f'design-manifest\t{digest(self.control / "design.sha256")}\n'
                    f'executable-manifest\t{self.approved}\n'
                    f'control-archive\t{self.control_sha}\n'
                    'clock-correctness\tapproved\n'
                    'evidence-custody\tapproved\n'
                    'authorization\tpreflight-then-formal\n')
        (self.root / 'approval.tsv').write_text(approval)
        (self.root / 'approval.tsv').chmod(0o444)
        (self.root / 'approval').write_text(self.approved + '\n')
        # Host-side facts the seal re-checks.
        (self.out / 'design-manifest').write_bytes((self.control / 'design.sha256').read_bytes())
        (self.out / 'execution-approval.tsv').write_text(approval)
        (self.out / 'input-admitted.tsv').write_text(self.host_admission())
        (self.out / 'host-launch.json').write_text('{}\n')
        (self.out / 'runner.log').write_text('partial run\n')
        (self.out / 'runner-exit').write_text('125\n')
        self.present = self.home / 'container-present'
        self.present.write_text('1\n' if container_present else '0\n')
        return self

    def host_admission(self):
        return ('scope\tvalue\n'
                f'design-manifest\t{DESIGN}\n'
                f'executable-manifest\t{self.approved}\n'
                f'control-archive\t{self.control_sha}\n'
                f'container-image\tsha256:{IMAGE}\n'
                f'workload-tar\t{WORKLOAD}\n'
                f'container-name\t{CONTAINER}\n')

    def env(self):
        return {**os.environ, 'HOME': str(self.home), 'PATH': f'{self.bin}:{os.environ["PATH"]}',
                'FAKE_CONTAINER_PRESENT': str(self.present), 'FAKE_IMAGE': IMAGE,
                'FAKE_PROBE_EXIT': str(self.home / 'probe-exit')}

    def run(self, *args, script='worker.sh'):
        return subprocess.run([str(self.control / script), *args], env=self.env(),
                              cwd=self.root, capture_output=True, text=True, timeout=120)


class RecoveryFlow(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.campaign = Campaign(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_recover_seals_retained_prefix_as_failure(self):
        campaign = self.campaign.prepare()
        result = campaign.run('recover', campaign.approved)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((campaign.root / 'recovery.json').is_file())
        self.assertTrue((campaign.root / 'terminal').is_file())
        rc, archive = (campaign.root / 'terminal').read_text().split()
        self.assertEqual(rc, '70')
        self.assertEqual(digest(campaign.root / 'result.tar'), archive)
        record = (campaign.root / 'recovery.json').read_text()
        self.assertIn('"container-presence":"absent"', record)
        self.assertIn('"supervisor-lock":"free"', record)
        # Never replayed: no second admission, no new output tree, no closure.
        self.assertFalse((campaign.root / 'execution-complete').exists())
        self.assertEqual((campaign.out / 'runner.log').read_text(), 'partial run\n')

    def test_launch_refuses_an_indeterminate_probe(self):
        campaign = self.campaign.prepare()
        # Admission must refuse an ambiguous probe before reading the workload.
        (campaign.root / 'started').rmdir()
        (campaign.out / 'input-admitted.tsv').unlink()
        (campaign.root / 'executing').rmdir()
        (campaign.home / 'probe-exit').write_text('125\n')
        result = campaign.run('launch', campaign.approved, campaign.control_sha)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('named campaign container state is not absent (indeterminate:125)', result.stderr)
        self.assertFalse((campaign.root / 'started').exists())

    def test_recover_refuses_a_live_container(self):
        campaign = self.campaign.prepare(container_present=True)
        result = campaign.run('recover', campaign.approved)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('container retirement unproven', result.stderr)
        self.assertFalse((campaign.root / 'recovery.json').exists())
        self.assertFalse((campaign.root / 'terminal').exists())

    def test_recover_refuses_an_indeterminate_probe(self):
        campaign = self.campaign.prepare()
        (campaign.home / 'probe-exit').write_text('125\n')
        result = campaign.run('recover', campaign.approved)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('container retirement unproven', result.stderr)
        self.assertFalse((campaign.root / 'recovery.json').exists())

    def test_recover_refuses_a_held_supervisor_lock(self):
        campaign = self.campaign.prepare()
        with (campaign.root / 'exec.lock').open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = campaign.run('recover', campaign.approved)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('supervisor still running', result.stderr)
        self.assertFalse((campaign.root / 'terminal').exists())

    def test_seal_refuses_recovery_and_closure_together(self):
        campaign = self.campaign.prepare()
        self.assertEqual(campaign.run('recover', campaign.approved).returncode, 0)
        (campaign.root / 'execution-complete').write_text('0\n')
        (campaign.root / 'terminal').unlink()
        result = campaign.run('seal', campaign.approved)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('both a normal closure and a recovery record', result.stderr)

    def test_transport_recovery_returns_the_sealed_failure(self):
        campaign = self.campaign.prepare()
        work = Path(self.tmp.name) / 'work'
        work.mkdir()
        manifest = campaign.control / 'SHA256SUMS'
        result = subprocess.run(
            [str(HERE / 'transport.sh'), 'recover', str(work), 'mock-host', str(manifest)],
            env=campaign.env(), capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 70, result.stderr)
        receipt = (work / 'campaign' / 'terminal.tsv').read_text().split()
        self.assertEqual(receipt[0], '70')
        self.assertTrue((work / 'campaign' / 'result.tar').is_file())
        self.assertTrue((work / 'campaign' / 'recovery.json').is_file())
        self.assertFalse((work / 'campaign' / 'input-verified.tsv').exists())

    def test_second_launch_waiting_on_lock_preserves_the_first_run(self):
        campaign = self.campaign.prepare()
        started = campaign.root / 'started'
        started.rmdir()
        admitted = campaign.out / 'input-admitted.tsv'
        before = admitted.read_bytes()
        reached = campaign.root / 'flock-reached'
        flock = campaign.bin / 'flock'
        flock.write_text('#!/usr/bin/env bash\n'
                         '[[ $* != "-x 8" ]] || touch flock-reached\n'
                         f'exec {shutil.which("flock")} "$@"\n')
        flock.chmod(0o755)
        with (campaign.root / 'exec.lock').open('w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with subprocess.Popen(
                    [str(campaign.control / 'worker.sh'), 'launch',
                     campaign.approved, campaign.control_sha],
                    env=campaign.env(), cwd=campaign.root, text=True,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE) as contender:
                try:
                    deadline = time.monotonic() + 3
                    while not reached.exists() and contender.poll() is None and time.monotonic() < deadline:
                        time.sleep(0.01)
                    self.assertTrue(reached.is_file(), 'contender never reached the lock')
                    started.mkdir()
                finally:
                    fcntl.flock(lock, fcntl.LOCK_UN)
                _, stderr = contender.communicate(timeout=3)
        self.assertNotEqual(contender.returncode, 0)
        self.assertIn('campaign already started', stderr)
        self.assertEqual(admitted.read_bytes(), before)

    def test_seal_preserves_an_interrupted_receipt_without_qualifying_it(self):
        import tarfile
        campaign = self.campaign.prepare()
        (campaign.root / 'execution-complete').write_text('137\n')
        (campaign.out / 'runner-exit').write_text('137\n')
        (campaign.out / 'input-verified.tsv.part').write_text('scope\tvalue\n')
        result = campaign.run('seal', campaign.approved)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((campaign.root / 'terminal').read_text().split()[0], '137')
        with tarfile.open(campaign.root / 'result.tar') as archive:
            self.assertIn('./input-verified.tsv.part', archive.getnames())
            self.assertNotIn('./input-verified.tsv', archive.getnames())

    def test_transport_publishes_a_normal_archive(self):
        campaign = self.campaign.prepare()
        import hashlib
        import io
        import tarfile
        files = {
            'runner.log': b'COHORT 1 pass\n',
            'design-manifest': (campaign.control / 'design.sha256').read_bytes(),
            'execution-approval.tsv': (campaign.root / 'approval.tsv').read_bytes(),
            'input-admitted.tsv': (campaign.out / 'input-admitted.tsv').read_bytes(),
        }
        facts = {'schema': 'oros-y08-timing-hardened-container-v1',
                 'containerenv': True, 'environment': 'canonical', 'admitted': True,
                 'detail': 'read-only mounts and runtime evidence verified',
                 'mounts': {name: {'options': ['ro'], 'read_only': True}
                            for name in ('/bench/control', '/bench/bundle',
                                         '/bench/approval.tsv')}}
        facts_bytes = (json.dumps(facts, sort_keys=True) + '\n').encode()
        files['container.json'] = facts_bytes
        files['container-started'] = b'admitted\n'
        files['input-verified.tsv'] = (
            'scope\tvalue\n'
            f'workload-tar\t{WORKLOAD}\n'
            f'control-manifest\t{campaign.approved}\n'
            f'container-image\tsha256:{IMAGE}\n'
            f'design-manifest\t{DESIGN}\n'
            f'container-context\t{hashlib.sha256(facts_bytes).hexdigest()}\n').encode()
        result = campaign.root / 'result.tar'
        with tarfile.open(result, 'w', format=tarfile.USTAR_FORMAT) as archive:
            for name, payload in files.items():
                member = tarfile.TarInfo(f'./{name}')
                member.size = len(payload)
                member.mode = 0o600
                archive.addfile(member, io.BytesIO(payload))
        digest_value = digest(result)
        (campaign.root / 'terminal').write_text(f'0\t{digest_value}\n')
        work = Path(self.tmp.name) / 'work-normal'
        work.mkdir()
        stale = work / 'campaign'
        stale.mkdir()
        for name in ('runner.log.part', 'input-admitted.tsv.part', 'design-manifest.part'):
            (stale / name).write_text('stale\n')
        manifest = campaign.control / 'SHA256SUMS'
        completed = subprocess.run(
            [str(HERE / 'transport.sh'), 'recover', str(work), 'mock-host', str(manifest)],
            env=campaign.env(), capture_output=True, text=True, timeout=120)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        campaign_dir = work / 'campaign'
        for name in ('result.tar', 'terminal.tsv', 'runner.log', 'design-manifest',
                     'execution-approval.tsv', 'input-admitted.tsv', 'container.json',
                     'container-started', 'input-verified.tsv'):
            self.assertTrue((campaign_dir / name).is_file(), name)
        leftovers = [path.name for path in campaign_dir.glob('*.part')]
        self.assertEqual(leftovers, [])

    def test_transport_refuses_an_unstarted_campaign(self):
        campaign = self.campaign.prepare()
        (campaign.root / 'started').rmdir()
        work = Path(self.tmp.name) / 'work2'
        work.mkdir()
        manifest = campaign.control / 'SHA256SUMS'
        result = subprocess.run(
            [str(HERE / 'transport.sh'), 'recover', str(work), 'mock-host', str(manifest)],
            env=campaign.env(), capture_output=True, text=True, timeout=120)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('never started', result.stderr)


if __name__ == '__main__':
    unittest.main(exit=True)
