"""Installation identity checks independent of TLS and benchmark execution."""
import hashlib
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

from tests.supplemental import assemble_signoff, signoff_check, wirestack_sources


class DeliveryInputs(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.run = self.root / 'daily'
        self.base = self.root / 'installed'
        self.run.mkdir()
        self.sdk = self.run / 'sdk.txt'
        self.sdk.write_text('Cangjie Compiler: 1.3.0-alpha.15 (cjnative)\nTarget: x86_64-unknown-linux-gnu\n')

    def test_target_is_versioned(self):
        self.assertEqual(signoff_check.release_target(self.root, False)[0],
                         'Linux x86_64 / Cangjie Daily 1.3.0-alpha.20261126001016')
        self.assertEqual(signoff_check.release_target(self.root, True)[0], 'Linux x86_64 / Cangjie Daily 1.3.0-alpha.15')
        self.sdk.write_text(self.sdk.read_text().replace('x86_64', 'aarch64'))
        with self.assertRaisesRegex(ValueError, 'compiler or target'):
            signoff_check.release_target(self.root, True)

    def test_probe_reports_missing_phase_locator_without_signing(self):
        inputs = (Path(__file__).resolve().parents[2] /
                  'evidence/daily/oros-linux-x86_64-daily-11baa5ca/signoff/inputs')
        items, _ = assemble_signoff.sources(signoff_check, inputs / 'original', inputs / 'markers', inputs / 'plans')
        (self.run / 'matrix.tsv').write_text('id\tstatus\truntime_logs\tevidence_or_gap\nM1\tfail\tm1.log\tmissing\n')
        cfg = SimpleNamespace(run=self.root, checkout=self.root, receipt_sha256='0' * 64)
        release = assemble_signoff.Release(cfg, ({}, {}, (), {}), {}, {})
        files, derived, counts, code, _ = assemble_signoff.assess(signoff_check, release, items)
        self.assertEqual(code, 3)
        self.assertIsNone(derived)
        self.assertEqual(sum(counts.values()), len(items))
        self.assertIn(b'MAN-P1-CLOSE-EXIT\tmanaged\tnot-run\tmissing source locator IMPLEMENTATION_PLAN.md',
                      files['rejected.tsv'])
        with self.assertRaisesRegex(ValueError, 'MAN-P1-CLOSE-EXIT'):
            assemble_signoff.assess(signoff_check, release, items, self.root)

    def stage(self, inputs, installed):
        for root, manifest, files in [(self.run / 'src', self.run / 'inputs.sha256', inputs),
                                      (self.base, self.base / 'SHA256SUMS', installed)]:
            rows = []
            for name, data in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                rows.append(f'{hashlib.sha256(data).hexdigest()}  {name}\n')
            manifest.write_text(''.join(rows))
        return wirestack_sources.verify(self.run, self.base)

    def test_individually_consistent_manifests_must_describe_same_install(self):
        source = {'src/core/src/x.cj': b'core', 'src/platforms/linux/src/y.cj': b'linux',
                  'src/platforms/linux/native/x.h': b'header', 'src/platforms/linux/native/x.c': b'native',
                  'src/core/cjpm.toml': b'core', 'src/platforms/linux/src/cfg.toml': b'config',
                  'src/platforms/linux/cjpm.toml': b'path = "../../core"',
                  'src/platforms/linux/build_native.sh': b'cp "$root/../../../LICENSE" .'}
        install = {'core/src/x.cj': b'core', 'linux/src/y.cj': b'linux', 'linux/native/x.h': b'header',
                   'linux/native/x.c': b'native', 'core/cjpm.toml': b'core', 'linux/src/cfg.toml': b'config',
                   'linux/cjpm.toml': b'path = "../core"', 'linux/build_native.sh': b'cp "$root/../LICENSE" .',
                   'README.txt': wirestack_sources.export.delivery_guide(self.sdk.read_bytes())}
        self.assertEqual(self.stage(source, install), 8)
        for name in ('linux/native/x.c', 'core/src/x.cj', 'linux/build_native.sh', 'README.txt'):
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.stage(source, {**install, name: b'different'})
        with self.assertRaisesRegex(ValueError, 'missing protocol'):
            self.stage({'unrelated.cj': b'x'}, install)
        del source['src/platforms/linux/native/x.h'], install['linux/native/x.h']
        with self.assertRaisesRegex(ValueError, 'empty protocol source group'):
            self.stage(source, install)
