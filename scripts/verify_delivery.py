"""Verify a retained release run against the anchor written by release_runner.py.

`release_runner.py` executes the pinned Daily gate once and the production
packaging gate twice, each into a previously nonexistent directory, and rewrites
`release-anchor.json` beside those directories after every successful
invocation.  This module verifies only evidence named by such an anchor.

Trust boundary
--------------
The runner is the trusted evidence issuer on the machine that ran the gates.  It
binds, per gate, the sibling destination name, the entry-point digest and the
digest of the pass receipt that invocation wrote, together with source
inventories frozen before the first gate ran.  Verification proves that the
directories presented are the ones the runner recorded and that their internal
evidence is consistent.

It does not resist an adversary who can rewrite the anchor or the runner.
Whoever controls the trusted evidence issuer can mint arbitrary evidence; no
digest scheme changes that.  What this check rejects is unanchored evidence: a
receipt that is not the anchored one, a second packaging directory copied from
the first, an input manifest that no longer matches the compiled tree, a missing
required input or log, or a retained matrix that disagrees with its own logs.

Input, overlay, combined-tree and required-log rules live in `release_inputs.py`
so the issuer and the verifier apply one copy.  This module owns the anchor, the
receipt sets, package/configuration agreement, artifacts and the independent
matrix recomputation.

Anchor schema (ANCHOR_SCHEMA)::

    {"schema": "oros-release-anchor/1",
     "inventories": {"common": {"<repo-relative path>": "<sha256>"},
                     "daily": {...}, "packaging": {...}},
     "overlays": [{"source": "tests/consumer/qualification/<file>.cj",
                   "target": "src/core|src/platforms/linux|tests/consumer/<path>.cj"}, ...],
     "gates": [{"gate": "daily" | "packaging-a" | "packaging-b",
                "destination": "daily" | "packaging-a" | "packaging-b",
                "receipt": "daily-pass.sha256" | "packaging-pass.sha256",
                "receipt_sha256": "<sha256>",
                "entrypoint": "validate.sh" | "validate_packaging.sh",
                "entrypoint_sha256": "<sha256>",
                "exit_code": 0,
                "finished": "<UTC timestamp>"}]}
"""
import argparse
import csv
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_inputs as inputs  # noqa: E402  (single copy of the input rules)

ANCHOR_SCHEMA = 'oros-release-anchor/1'
GATE_RECEIPTS = {
    'daily': 'daily-pass.sha256',
    'packaging-a': 'packaging-pass.sha256',
    'packaging-b': 'packaging-pass.sha256',
}
GATE_ENTRYPOINTS = {
    'daily': 'scripts/validate.sh',
    'packaging-a': 'scripts/validate_packaging.sh',
    'packaging-b': 'scripts/validate_packaging.sh',
}
GATE_INVENTORY = {'daily': 'daily', 'packaging-a': 'packaging', 'packaging-b': 'packaging'}
DAILY_RECEIPT = {'sources.sha256', 'scenarios.tsv', 'matrix.tsv', 'events.sha256',
                 'sdk.txt', 'platform.txt', 'cjpm.txt', 'cc.txt', *inputs.replay_inputs('daily')}
# The packaging receipt must also cover the log manifest: without it a shipping
# log can vanish while the receipt still verifies.
PACKAGING_RECEIPT = {'sources.sha256', 'artifacts.sha256', 'sdk.txt', 'platform.txt',
                     'cjpm.txt', 'cc.txt', 'trimpath.log', 'events.sha256', *inputs.replay_inputs('packaging')}
# Artifacts the production gate claims to ship.  Names come from the declared
# selections, so a new example cannot drop out of the digest silently.
REQUIRED_ARTIFACTS = (
    'oros-specification.tar',
    'native/liboros_linux_native.a',
    'native/LICENSE',
    'linux-target/release/bin/main',
    'linux-process-target/release/bin/main',
    'process-tool-target/release/bin/main',
    'http-loopback-target/release/bin/main',
    'config-http-target/release/bin/main',
    'resolver-target/release/bin/main',
    'source/combined-delivery/LICENSE',
    'source/combined-delivery/THIRD_PARTY_NOTICES.md',
    'source/combined-delivery/third_party/rfc7541/LICENSE',
    *(f'source/combined-delivery/{name}' for name in inputs.JSON_LICENSES[:2]),
    *(f'source/json-delivery/{name}' for name in inputs.json_delivery_members()),
    *(f'source/combined-delivery/mpl-source/{name}' for name in inputs.PSL_SOURCE),
    'source/combined-delivery/oros/liboros.so',
    *[example.replace('_', '-') + '-target/release/bin/main' for example in inputs.EXAMPLES],
    *['combined-' + example.replace('_', '-') + '-target/release/bin/main'
      for example in inputs.COMBINED_EXAMPLES],
)
REQUIRED_LOCKS = (
    'source/combined-build/src/core/cjpm.lock',
    *(f'source/examples/{name}/cjpm.lock' for name in
      (*inputs.EXAMPLES, 'linux_file', 'process', 'process_tool', 'http_loopback', 'config_http', 'resolver')),
    *(f'source/combined-delivery/{name}/cjpm.lock' for name in inputs.COMBINED_EXAMPLES),
)
HEX = inputs.HEX


def load_anchor(path):
    anchor = Path(path)
    if anchor.is_symlink() or not anchor.is_file():
        raise ValueError('trusted anchor missing; only release_runner.py writes it')
    try:
        data = json.loads(anchor.read_text())
    except json.JSONDecodeError as error:
        raise ValueError(f'anchor is not JSON: {error.msg}') from error
    if not isinstance(data, dict) or data.get('schema') != ANCHOR_SCHEMA:
        raise ValueError('anchor schema is not the release anchor schema')
    inventories = data.get('inventories')
    if not isinstance(inventories, dict) or set(inventories) != {'common', 'daily', 'packaging'}:
        raise ValueError('anchor has no frozen input inventories')
    for group, entries in inventories.items():
        if not isinstance(entries, dict) or not entries:
            raise ValueError(f'anchor inventory {group} is empty')
        for name, digest in entries.items():
            inputs.require_relative(name, f'anchor inventory {group}')
            if not isinstance(digest, str) or not HEX.match(digest):
                raise ValueError(f'anchor inventory {group}: malformed digest')
    overlays = data.get('overlays')
    if not isinstance(overlays, list):
        raise ValueError('anchor does not declare the qualification overlays')
    declared = []
    for entry in overlays:
        if not isinstance(entry, dict):
            raise ValueError('anchor overlay entry is malformed')
        source = inputs.require_relative(entry.get('source'), 'anchor overlay source').as_posix()
        target = inputs.require_relative(entry.get('target'), 'anchor overlay target').as_posix()
        declared.append((source, target))
    if len({target for _, target in declared}) != len(declared):
        raise ValueError('anchor declares a duplicate overlay target')
    # The anchor names the substitutions the release authorises.  A gate that
    # applies more (or fewer) than the declarations is not rejected here but by
    # `verify_daily`, which checks the qualification tree against this set.
    defaults = inputs.declared_overlays()
    try:
        extras = [f'{source}:{target}' for source, target in declared
                  if defaults.get(target) != source]
        if inputs.declared_overlays(extras) != {target: source for source, target in declared}:
            raise ValueError('anchor overlay declarations do not match release_inputs')
    except ValueError as error:
        raise ValueError(f'anchor overlay declarations are invalid: {error}') from error
    gates = data.get('gates')
    if not isinstance(gates, list) or len(gates) != len(GATE_RECEIPTS):
        raise ValueError('anchor must record exactly three gates')
    records = {}
    for record in gates:
        if not isinstance(record, dict):
            raise ValueError('anchor gate record is malformed')
        gate = record.get('gate')
        if gate not in GATE_RECEIPTS or gate in records:
            raise ValueError('anchor names an unknown or duplicate gate')
        if record.get('receipt') != GATE_RECEIPTS[gate] or \
                record.get('entrypoint') != GATE_ENTRYPOINTS[gate]:
            raise ValueError(f'anchor gate {gate}: wrong receipt or entry point')
        if record.get('exit_code') != 0:
            raise ValueError(f'anchor gate {gate}: invocation did not succeed')
        for key in ('receipt_sha256', 'entrypoint_sha256'):
            if not isinstance(record.get(key), str) or not HEX.match(record[key]):
                raise ValueError(f'anchor gate {gate}: malformed {key}')
        destination = record.get('destination')
        if not isinstance(destination, str) or \
                Path(destination).name != destination or destination in ('', '.', '..'):
            raise ValueError(f'anchor gate {gate}: destination is not a sibling name')
        records[gate] = record
    if set(records) != set(GATE_RECEIPTS):
        raise ValueError('anchor does not record all three gates')
    return data


def check_gates(records, directories, anchor):
    resolved = {gate: Path(directory).resolve(strict=True)
                for gate, directory in directories.items()}
    if len({str(path) for path in resolved.values()}) != len(resolved):
        raise ValueError('the three gates must be distinct directories')
    anchor = Path(anchor).resolve(strict=True)
    for path in resolved.values():
        try:
            anchor.relative_to(path)
        except ValueError:
            continue
        raise ValueError('the trusted anchor must live outside the run directories')
    anchor_dirs = {gate: (anchor.parent / record['destination']).resolve(strict=True)
                   for gate, record in records.items()}
    for gate, path in resolved.items():
        if path != anchor_dirs[gate]:
            raise ValueError(f'anchor gate {gate}: destination does not match this directory')
        receipt = path / records[gate]['receipt']
        if receipt.is_symlink() or not receipt.is_file():
            raise ValueError(f'anchor gate {gate}: receipt is missing')
        if inputs.sha256_file(receipt) != records[gate]['receipt_sha256']:
            raise ValueError(f'anchor gate {gate}: receipt is not the anchored one')
    if records['packaging-a']['receipt_sha256'] == records['packaging-b']['receipt_sha256']:
        raise ValueError('packaging gates share one receipt; a copied directory is not a build')
    return resolved


def require_gate_inputs(inventories, records, manifests):
    """Every frozen input for a gate must be present with the frozen digest."""
    problems = []
    for gate, entries in manifests.items():
        groups = ('common', GATE_INVENTORY[gate])
        for group in groups:
            for name, digest in inventories[group].items():
                if entries.get(name) != digest:
                    problems.append(f'{gate}:{name}')
    if problems:
        shown = ', '.join(problems[:8])
        if len(problems) > 8:
            shown += f', ... ({len(problems)} total)'
        raise ValueError('frozen input missing or changed: ' + shown)
    for gate, record in records.items():
        if manifests[gate].get(record['entrypoint']) != record['entrypoint_sha256']:
            raise ValueError(f'anchor gate {gate}: entry point is not the snapshotted one')


def require_declared_negatives(manifests, inventories):
    """Every negative fixture a gate compiled must be a declared input.

    The declarations live in `release_inputs.py`; this catches the case where a
    new negative is added to a gate script but not to the declarations, which
    would otherwise let its log and rejection disappear unnoticed.
    """
    declared = set(inventories['common']) | set(inventories['packaging'])
    problems = []
    for gate, entries in manifests.items():
        if gate == 'daily':
            continue
        for name in entries:
            if name.startswith('tests/consumer/negative/') and name not in declared:
                problems.append(f'{gate}:{name}')
    if problems:
        raise ValueError('undeclared negative fixture compiled: ' + ', '.join(problems[:8]))


def verify_matrix(daily, receipt):
    """Recompute the matrix from the source-bound matrix.py and mirrored logs."""
    source = daily / 'source'
    if 'scripts/matrix.py' not in receipt:
        raise ValueError('sources.sha256 does not bind scripts/matrix.py')
    matrix = source / 'scripts/matrix.py'
    if matrix.is_symlink() or not matrix.is_file():
        raise ValueError('source-bound scripts/matrix.py is missing')
    if inputs.sha256_file(matrix) != receipt['scripts/matrix.py']:
        raise ValueError('source-bound scripts/matrix.py does not match its manifest')
    logs = inputs.required_logs('daily', daily)
    inputs.verify_logs(daily, logs, daily / 'events.sha256')
    with (daily / 'scenarios.tsv').open(newline='') as handle:
        scenarios = list(csv.DictReader(handle, delimiter='\t'))
    names = {row.get('scenario') for row in scenarios}
    if not names or None in names or '' in names or len(names) != len(scenarios):
        raise ValueError('scenarios.tsv has missing or duplicate scenario names')
    if any(row.get('status') != 'pass' for row in scenarios):
        raise ValueError('scenarios.tsv is not all-pass')
    with tempfile.TemporaryDirectory(prefix='oros-matrix-') as temporary:
        mirror = Path(temporary)
        shutil.copyfile(daily / 'scenarios.tsv', mirror / 'scenarios.tsv')
        for name in logs:
            shutil.copyfile(daily / name, mirror / name)
        shutil.copyfile(matrix, mirror / 'matrix.py')
        if inputs.sha256_file(mirror / 'matrix.py') != receipt['scripts/matrix.py']:
            raise ValueError('scripts/matrix.py changed while the mirror was prepared')
        environment = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                       'LC_ALL': 'C', 'TMPDIR': str(mirror)}
        try:
            completed = subprocess.run(
                [sys.executable, '-I', 'matrix.py', str(mirror)],
                cwd=mirror, env=environment, capture_output=True, text=True, timeout=300)
        except subprocess.TimeoutExpired as error:
            raise ValueError('independent matrix recomputation timed out') from error
        if completed.returncode != 0:
            detail = (completed.stdout + completed.stderr).strip().splitlines()
            raise ValueError('independent matrix recomputation failed: '
                             + (detail[-1] if detail else f'exit={completed.returncode}'))
        recomputed = mirror / 'matrix.tsv'
        if recomputed.is_symlink() or not recomputed.is_file():
            raise ValueError('independent matrix recomputation wrote no matrix')
        retained = daily / 'matrix.tsv'
        if retained.is_symlink() or not retained.is_file():
            raise ValueError('matrix.tsv: missing')
        if recomputed.read_bytes() != retained.read_bytes():
            raise ValueError('matrix.tsv does not match its independent recomputation')
        with recomputed.open(newline='') as handle:
            table = list(csv.DictReader(handle, delimiter='\t'))
        if not table or any(row.get('status') != 'pass' for row in table):
            raise ValueError('independent recomputation is not all-pass')
    return len(scenarios), len(table)


def check_artifacts(first, second):
    a = inputs.verify_manifest(first, first / 'artifacts.sha256')
    b = inputs.verify_manifest(second, second / 'artifacts.sha256')
    inputs.require_equal(a, b, 'release artifact mismatch')
    required = set(REQUIRED_ARTIFACTS) | set(REQUIRED_LOCKS)
    for run in (first, second):
        classes = (run / 'combined-target/release/oros').glob('*.cjo')
        names = {f'source/combined-delivery/oros/{p.name}' for p in classes}
        if not names:
            raise ValueError('combined target has no class files')
        required.update(names)
        for example in inputs.COMBINED_EXAMPLES:
            base = f'source/combined-delivery/{example}'
            required.add(f'{base}/cjpm.toml')
            required.update(f'{base}/src/{name}' for name in inputs.selected_example_sources(run, example))
    missing = sorted(required - a.keys())
    if missing:
        raise ValueError('artifacts.sha256 omits required artifacts: ' + ', '.join(missing[:8]))
    extras = sorted(a.keys() - required)
    if extras:
        raise ValueError('artifacts.sha256 includes undeclared artifacts: ' + ', '.join(extras[:8]))
    return len(a)


def verify(daily, first, second, anchor):
    data = load_anchor(anchor)
    records = {record['gate']: record for record in data['gates']}
    directories = {'daily': daily, 'packaging-a': first, 'packaging-b': second}
    check_gates(records, directories, anchor)
    daily = Path(daily)
    first = Path(first)
    second = Path(second)
    inventories = data['inventories']

    daily_receipt = inputs.verify_manifest(daily, daily / 'daily-pass.sha256')
    if set(daily_receipt) != DAILY_RECEIPT:
        raise ValueError('daily-pass.sha256: incomplete gate receipt')
    for label, directory in (('packaging-a', first), ('packaging-b', second)):
        receipt = inputs.verify_manifest(directory, directory / 'packaging-pass.sha256')
        if set(receipt) != PACKAGING_RECEIPT:
            raise ValueError(f'{label}: incomplete gate receipt')

    a_entries = inputs.verify_manifest(first / 'inputs', first / 'sources.sha256')
    daily_inputs = inputs.verify_manifest(daily / 'source', daily / 'sources.sha256')
    # A rewritten checker must not pronounce on an older run.  Both gates record
    # these modules, and the overlay and log rules are read from the live module,
    # so the live code must be the code the run snapshotted — on both gates.
    for module, path in (('scripts/release_inputs.py', inputs.__file__),
                         ('scripts/verify_delivery.py', __file__)):
        digest = inputs.sha256_file(path)
        for label, entries in (('daily', daily_inputs), ('packaging', a_entries)):
            if entries.get(module) != digest:
                raise ValueError(f'{module} is not the module the {label} run snapshotted')

    b_inputs = inputs.verify_manifest(second / 'inputs', second / 'sources.sha256')
    require_gate_inputs(inventories, records,
                        {'daily': daily_inputs, 'packaging-a': a_entries,
                         'packaging-b': b_inputs})
    # Report a compiled-but-undeclared negative before the equality complaint:
    # an omission in the declarations is the defect, not the difference.
    require_declared_negatives({'packaging-a': a_entries, 'packaging-b': b_inputs},
                               inventories)
    inputs.require_equal(a_entries, b_inputs, 'packaging input mismatch')

    for name in ('sdk.txt', 'platform.txt', 'cjpm.txt', 'cc.txt'):
        expected = (daily / name).read_bytes()
        if expected != (first / name).read_bytes() or expected != (second / name).read_bytes():
            raise ValueError(f'{name}: different build configurations')
    json_toolchain = 'json-packaging/toolchain.log'
    if (first / json_toolchain).read_bytes() != (second / json_toolchain).read_bytes():
        raise ValueError('JSON native build toolchain differs between runs')

    # The log manifest is part of each receipt, so a shipping log cannot vanish
    # while the receipt still verifies.
    extra_overlays = [f"{entry['source']}:{entry['target']}" for entry in data['overlays']
                      if (entry['source'], entry['target']) not in inputs.DAILY_OVERLAYS]
    daily_counts = inputs.verify_daily(daily, extra_overlays, require_log_manifest=True)
    for label, directory in (('packaging-a', first), ('packaging-b', second)):
        inputs.verify_production(directory, require_log_manifest=True)

    artifacts = check_artifacts(first, second)
    scenarios, matrix = verify_matrix(daily, daily_inputs)
    print(f'PASS delivery common={len(inventories["common"])} '
          f'daily={len(inventories["daily"])} packaging={len(inventories["packaging"])} '
          f'scenarios={scenarios} matrix={matrix} artifacts={artifacts} '
          f'overlays={daily_counts["overlays"]} logs={daily_counts["logs"]}')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--anchor', required=True, type=Path,
                        help='release-anchor.json written by release_runner.py')
    for argument in ('daily', 'first', 'second'):
        parser.add_argument(argument, type=Path)
    args = parser.parse_args(argv)
    try:
        verify(args.daily, args.first, args.second, args.anchor)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, f'Cannot verify delivery: {error}\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
