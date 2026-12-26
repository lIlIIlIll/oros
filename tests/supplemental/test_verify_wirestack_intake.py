#!/usr/bin/env python3
"""Scoped tests for historical manifest-key and layout-path handling in verify_wirestack_intake."""

import shutil
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT))

import scripts.verify_wirestack_intake as verifier
from tests.supplemental.wirestack_receipts import (
    EVIDENCE, PEER_COMPANIONS, live_name, receipt_key, repo_path, resolve_path,
)


class WirestackIntakePathTests(unittest.TestCase):
    def test_receipt_key_and_repo_path_round_trip(self):
        cases = (
            ('scripts/validate_wirestack_protocols.sh', 'validate_wirestack_protocols.sh'),
            ('scripts/validate.sh', 'validate.sh'),
            ('scripts/release_gate.sh', 'release_gate.sh'),
            ('scripts/release_inputs.py', 'release_inputs.py'),
            ('scripts/matrix.py', 'matrix.py'),
            ('scripts/daily_scenarios.tsv', 'daily_scenarios.tsv'),
            ('scripts/verify_delivery.py', 'verify_delivery.py'),
            ('consumer/interop/tls_provider_material.py', 'consumer/tls_provider_material.py'),
            ('consumer/interop/dns_interop.py', 'consumer/dns_interop.py'),
        )
        for logical, frozen in cases:
            with self.subTest(logical=logical):
                self.assertEqual(receipt_key(logical), frozen)
                self.assertEqual(repo_path(frozen), logical)
                self.assertEqual(receipt_key(frozen), frozen)
                self.assertEqual(repo_path(logical), logical)

        unchanged = (
            'LICENSE',
            'core/src/tls/context.cj',
            'consumer/validate_udp_namespace.sh',
            'consumer/qualification/resolver_queue_test.cj',
            'examples/https_loopback/src/tls_provider_test.cj',
        )
        for path in unchanged:
            with self.subTest(unchanged=path):
                self.assertEqual(receipt_key(path), path)
                self.assertEqual(repo_path(path), path)

    def test_resolve_path_separates_live_root_and_replay_root(self):
        self.assertEqual(
            resolve_path(verifier.ROOT, 'validate.sh'),
            verifier.ROOT / 'scripts/validate.sh',
        )
        self.assertEqual(
            resolve_path(verifier.ROOT, 'consumer/tls_provider_material.py'),
            verifier.ROOT / 'tests/consumer/interop/tls_provider_material.py',
        )
        self.assertEqual(
            resolve_path(verifier.ROOT, 'core/src/http/pool_partition_test.cj'),
            verifier.ROOT / 'src/core/src/http/pool_partition_test.cj',
        )

        with tempfile.TemporaryDirectory() as tmp:
            replay = Path(tmp)
            pre_layout = replay / 'core/src/http/pool_partition_test.cj'
            pre_layout.parent.mkdir(parents=True)
            pre_layout.write_text('pre-layout\n', encoding='utf-8')
            self.assertEqual(
                resolve_path(replay, 'core/src/http/pool_partition_test.cj'),
                pre_layout,
            )

            self.assertEqual(resolve_path(replay, 'consumer/interop/dns_interop.py'),
                             replay / 'consumer/dns_interop.py')
            (replay / 'scripts').mkdir()
            pre_interop = replay / 'consumer/interop/tls_provider_material.py'
            pre_interop.parent.mkdir(parents=True)
            pre_interop.write_text('pre-interop\n', encoding='utf-8')
            self.assertEqual(
                resolve_path(replay, 'consumer/tls_provider_material.py'),
                pre_interop,
            )

            (replay / 'src/core').mkdir(parents=True)
            post_layout = replay / 'tests/consumer/interop/dns_interop.py'
            post_layout.parent.mkdir(parents=True)
            post_layout.write_text('post-layout\n', encoding='utf-8')
            self.assertEqual(
                resolve_path(replay, 'consumer/dns_interop.py'),
                post_layout,
            )

    def test_peer_companions_map_to_live_files_and_manifest_keys(self):
        for receipt, items in sorted(PEER_COMPANIONS.items()):
            if receipt not in EVIDENCE:
                continue
            digests = verifier.receipt_hashes(receipt)
            for item in items:
                with self.subTest(receipt=receipt, item=item):
                    self.assertTrue((verifier.ROOT / live_name(item)).is_file())
                    self.assertIn(receipt_key(item), digests)

    def test_provider_cases_use_frozen_manifest_keys(self):
        inputs = verifier.receipt_hashes('D011-wire-provider')
        self.assertIn(receipt_key('consumer/interop/tls_provider_material.py'), inputs)
        self.assertIn(receipt_key('scripts/validate_wirestack_protocols.sh'), inputs)
        self.assertNotIn('consumer/interop/tls_provider_material.py', inputs)
        self.assertNotIn('scripts/validate_wirestack_protocols.sh', inputs)

    def test_scoped_inputs_pass_unchanged_and_reject_changed_content(self):
        for receipt in ('D011-w5-terminal', 'D011-w6-terminal'):
            with self.subTest(receipt=receipt):
                verifier.verify_scoped_inputs(receipt, verifier.CANDIDATE_REVIEWS[receipt])

        receipt = 'D011-w5-terminal'
        pin = verifier.CANDIDATE_REVIEWS[receipt]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            roots = verifier.ReplayRoots(candidate=root)
            for name in verifier.receipt_hashes(receipt):
                dest = root / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / live_name(name), dest)
            verifier.verify_scoped_inputs(receipt, pin, roots)
            dest.write_bytes(b'tampered bytes\n')
            with self.assertRaisesRegex(ValueError, 'tested source differs'):
                verifier.verify_scoped_inputs(receipt, pin, roots)

    def test_network_target_resolves_bare_script_keys(self):
        digests = verifier.receipt_hashes('D048-network')
        self.assertIn(receipt_key('scripts/matrix.py'), digests)
        self.assertIn(receipt_key('scripts/daily_scenarios.tsv'), digests)


if __name__ == '__main__':
    unittest.main()
