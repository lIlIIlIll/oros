#!/usr/bin/env python3
"""Run the pinned release gates once and verify the retained evidence.

Sequence
--------
1. Freeze the common source inventory from the checkout (validate.sh and
   validate_packaging.sh must snapshot every entry).
2. Run `validate.sh` into a previously nonexistent directory.
3. Run `validate_packaging.sh` twice into two more nonexistent directories.
4. Record each gate in `release-anchor.json` only after that invocation exits
   successfully, and only for a pass receipt that invocation just wrote.

The anchor lives beside the three run directories, never inside one, and is
replaced atomically.  A gate that exits nonzero writes no anchor record; the
partial directory it leaves behind is therefore never authorisation, and
verification rejects it.

Trust boundary: this runner is the trusted evidence issuer for `verify_delivery.py`.
It binds destinations, entry-point digests, receipts and the frozen inventory.
Nothing here defends against an operator who rewrites the anchor.
"""
import argparse
import datetime
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_inputs as inputs  # noqa: E402  (shared rules and schema)
import verify_delivery as delivery  # noqa: E402

GATES = (
    ('daily', 'scripts/validate.sh', 'daily-pass.sha256'),
    ('packaging-a', 'scripts/validate_packaging.sh', 'packaging-pass.sha256'),
    ('packaging-b', 'scripts/validate_packaging.sh', 'packaging-pass.sha256'),
)


def atomic_write(path, data):
    handle, temporary = tempfile.mkstemp(prefix=path.name + '.', dir=path.parent)
    try:
        with os.fdopen(handle, 'w') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def record_anchor(anchor, inventories, overlays, gates):
    """Anchor the inventories frozen before the first gate.

    Re-scanning here would let a mid-run edit become the frozen source simply
    because it happened before the next gate; `require_unchanged` is the only
    thing allowed to look at the checkout after freezing.
    """
    payload = {'schema': delivery.ANCHOR_SCHEMA,
               'inventories': inventories,
               'overlays': [{'source': source, 'target': target}
                            for source, target in overlays],
               'gates': gates}
    atomic_write(anchor, json.dumps(payload, indent=2, sort_keys=True) + '\n')


def require_unchanged(root, inventories):
    current = inputs.frozen_inventories(root)
    if current != inventories:
        changed = set()
        for group in inventories:
            frozen, now = inventories[group], current.get(group, {})
            changed.update(set(frozen) ^ set(now))
            changed.update(name for name in frozen if now.get(name) != frozen[name])
        raise SystemExit('source inputs changed while the release ran: '
                         + ', '.join(sorted(changed)[:8]))


def run_gate(root, gate, entrypoint, receipt, destination):
    if destination.exists() or destination.is_symlink():
        raise SystemExit(f'gate {gate}: destination already exists: {destination}')
    try:
        completed = subprocess.run(['bash', str(root / entrypoint), str(destination)], cwd=root)
    except OSError as error:
        raise SystemExit(f'gate {gate}: cannot start {entrypoint}: {error}') from error
    if completed.returncode != 0:
        raise SystemExit(f'gate {gate}: {entrypoint} exited {completed.returncode}; '
                         'this gate was not anchored')
    receipt_path = destination / receipt
    if receipt_path.is_symlink() or not receipt_path.is_file():
        raise SystemExit(f'gate {gate}: {entrypoint} exited successfully without {receipt}')
    digest = inputs.sha256_file(receipt_path)
    return {
        'gate': gate,
        'destination': destination.name,
        'receipt': receipt,
        'receipt_sha256': digest,
        'entrypoint': entrypoint,
        'entrypoint_sha256': inputs.sha256_file(root / entrypoint),
        'exit_code': 0,
        'finished': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--work', required=True, type=Path,
                        help='new directory receiving the three runs and the anchor')
    args = parser.parse_args(argv)
    root = Path(__file__).resolve().parent.parent
    overlays = [(source, target) for target, source in sorted(inputs.declared_overlays().items())]
    # The gates run with cwd=root, so a relative --work would create evidence
    # under the checkout instead of where the caller asked.
    work = args.work
    if work.is_symlink():
        parser.error(f'work directory is a symlink: {work}')
    work = work.resolve()
    if work.exists():
        parser.error(f'work directory already exists: {work}')
    if not work.parent.is_dir():
        parser.error(f'work parent does not exist: {work.parent}')
    work.mkdir(mode=0o700)
    anchor = work / 'release-anchor.json'
    inventories = inputs.frozen_inventories(root)
    record_anchor(anchor, inventories, overlays, [])
    gates = []
    runs = {}
    for gate, entrypoint, receipt in GATES:
        require_unchanged(root, inventories)
        destination = work / gate
        gates.append(run_gate(root, gate, entrypoint, receipt, destination))
        require_unchanged(root, inventories)
        record_anchor(anchor, inventories, overlays, gates)
        runs[gate] = destination
    delivery.verify(runs['daily'], runs['packaging-a'], runs['packaging-b'], anchor)
    print(f'anchor {anchor}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
