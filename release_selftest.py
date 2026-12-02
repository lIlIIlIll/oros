#!/usr/bin/env python3
"""Exercise the release runner and verifier against a controlled fixture.

The fixture is a tiny checkout whose gates are stubs: it proves the checks, not
the release.  Base evidence must pass; each mutation must be reported.  All
input, overlay, combined-tree and log rules come from release_inputs.py, so this
file builds evidence for the shared rules instead of restating them.
"""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import release_inputs as inputs  # noqa: E402
from verify_delivery import DAILY_RECEIPT, PACKAGING_RECEIPT  # noqa: E402

CROSS = tuple(name for name in inputs.PACKAGING_EXTRAS
              if name.startswith('consumer/negative/'))
STUB_MATRIX = '''"""Fixture matrix: retains one row per scenario."""
import csv
import sys
from pathlib import Path

root = Path(sys.argv[1])
with (root / 'scenarios.tsv').open() as source:
    runs = list(csv.DictReader(source, delimiter='\\t'))
with (root / 'matrix.tsv').open('w') as destination:
    out = csv.writer(destination, delimiter='\\t', lineterminator='\\n')
    out.writerow(('id', 'status', 'runtime_logs', 'evidence_or_gap'))
    for number, run in enumerate(runs, 1):
        out.writerow((f'F{number}', run['status'], run['log'], 'fixture'))
sys.exit(0 if runs and all(run['status'] == 'pass' for run in runs) else 1)
'''
GATE_STUB = '''#!/usr/bin/env bash
set -euo pipefail
if (($# != 1)); then exit 2; fi
if [[ -e $1 ]]; then echo "destination exists" >&2; exit 2; fi
exec python3 "$(dirname "$0")/fixture_gate.py" {kind} "$1"
'''
GATE_SHIM = '''"""Fixture gate: builds controlled evidence for release_selftest.py."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_selftest as selftest

raise SystemExit(selftest.gate_main(sys.argv[1:]))
'''
SDK = ('Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)\n'
       'Target: x86_64-unknown-linux-gnu\n')
PLATFORM = 'Linux x86_64\n'
MANIFEST = '[package]\n  name = "fixture"\n  compile-option = ""\n'


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)


def manifest(root, names, destination):
    Path(destination).write_text(''.join(
        f'{inputs.sha256_file(Path(root) / name)}  {name}\n' for name in sorted(names)))


def build_fixture(base):
    root = base / 'checkout'
    write(root / 'core/cjpm.toml', MANIFEST)
    write(root / 'core/src/x.cj', 'x\n')
    write(root / 'core/src/testing/t.cj', 'testing\n')
    write(root / 'core/src/io/completion_storage.cj', 'original storage\n')
    write(root / 'linux/cjpm.toml', MANIFEST)
    write(root / 'linux/native/x.h', 'x\n')
    write(root / 'linux/src/cfg.toml', 'cfg\n')
    write(root / 'linux/src/net/network_qualification.cj', 'original network\n')
    write(root / 'consumer/cjpm.toml', MANIFEST)
    write(root / 'consumer/src/extra.cj', '// fixture\n')
    write(root / 'examples/pipe/cjpm.toml', MANIFEST)
    write(root / 'examples/pipe/src/main.cj', '// fixture\n')
    for example in inputs.EXAMPLES:
        write(root / f'examples/{example}/cjpm.toml', MANIFEST)
        write(root / f'examples/{example}/src/main.cj', f'// {example}\n')
    for source, target in inputs.DAILY_OVERLAYS:
        existing = root / target
        if not existing.exists() and target != 'linux/src/probe_qualification.cj':
            write(existing, f'original {target}\n')
        write(root / source, f'substitution for {target}\n')
    for name in CROSS:
        write(root / name, '// fixture\n')
    for name in inputs.PACKAGING_EXTRAS:
        # The specification documents and licence are real inputs; the fixture
        # only stubs the ones it does not otherwise need.
        if not (root / name).exists():
            write(root / name, f'fixture {name}\n')
    write(root / 'verify_delivery.py', (HERE / 'verify_delivery.py').read_text())
    write(root / 'release_inputs.py', (HERE / 'release_inputs.py').read_text())
    write(root / 'release_runner.py', (HERE / 'release_runner.py').read_text())
    write(root / 'matrix.py', STUB_MATRIX)
    for kind, name in (('daily', 'validate.sh'), ('packaging', 'validate_packaging.sh')):
        write(root / name, GATE_STUB.format(kind=kind))
    write(root / 'release_selftest.py', (HERE / 'release_selftest.py').read_text())
    write(root / 'fixture_gate.py', GATE_SHIM)
    return root


def build_daily(root, destination, extra=()):
    destination = Path(destination)
    destination.mkdir(mode=0o700, parents=True, exist_ok=True)
    inventory = inputs.frozen_inventories(root)
    names = dict(inventory['common'])
    names.update(inventory['daily'])
    manifest(root, names, destination / 'sources.sha256')
    for name in names:
        target = destination / 'source' / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, target)
    # As in the real gate, a matrix scenario can cite a required build log.
    logs = {'beta.log': 'beta pass\n'}
    for name in inputs.DAILY_FIXED_LOGS:
        write(destination / name, f'{name} fixture output\n')
    for name, data in logs.items():
        (destination / name).write_text(data)
    (destination / 'scenarios.tsv').write_text(
        'scenario\tstatus\tlog\ncore-lifecycle-tests\tpass\tcore-tests.log\n' + ''.join(
            f'{name[:-4]}\tpass\t{name}\n' for name in logs))
    subprocess.run([sys.executable, str(destination / 'source/matrix.py'), str(destination)],
                   check=True, capture_output=True)
    inputs.write_log_manifest(destination, 'daily')
    (destination / 'sdk.txt').write_text(SDK)
    (destination / 'platform.txt').write_text(PLATFORM)
    (destination / 'cjpm.txt').write_text('cjpm fixture\n')
    (destination / 'cc.txt').write_text('C compiler fixture\n')
    qualification = destination / 'qualification'
    for top in inputs.QUALIFICATION_ROOTS:
        shutil.copytree(destination / 'source' / top, qualification / top)
    for target, source in inputs.declared_overlays(extra).items():
        target_path = qualification / target
        target_path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(destination / 'source' / source, target_path)
    write_receipt(destination, 'daily-pass.sha256', sorted(DAILY_RECEIPT))


def build_packaging(root, destination):
    destination = Path(destination)
    destination.mkdir(mode=0o700, parents=True, exist_ok=True)
    inventory = inputs.frozen_inventories(root)
    names = dict(inventory['common'])
    names.update(inventory['packaging'])
    manifest(root, names, destination / 'sources.sha256')
    for name in names:
        target = destination / 'inputs' / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, target)
    shutil.copytree(destination / 'inputs', destination / 'source')
    patched = inputs.apply_trimpath(destination / 'source')
    option = f'--trimpath={destination.resolve()}/source'
    (destination / 'trimpath.log').write_text(inputs.trimpath_record(patched, option) + '\n')

    build = destination / 'source/combined-build'
    selected = inputs.combined_sources(destination / 'inputs')
    for name, path in selected.items():
        target = build / 'core/src' / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
    manifest_text, _ = inputs.trimpath_rewrite(
        (destination / 'inputs/core/cjpm.toml').read_text(), option)
    write(build / 'core/cjpm.toml',
          manifest_text + '\n[profile.build.combined]\n  oros = "dynamic"\n')
    write(build / 'core/cjpm.lock', 'lock\n')

    provider = destination / 'source/combined-delivery/oros'
    target = destination / 'combined-target/release/oros'
    for name in ('liboros.so', 'oros.cjo', 'oros.bytes.cjo'):
        write(provider / name, f'{name}\n')
        write(target / name, f'{name}\n')
    delivery = destination / 'source/combined-delivery'
    for name in ('LICENSE', 'THIRD_PARTY_NOTICES.md'):
        shutil.copyfile(destination / 'inputs' / name, delivery / name)
    for example in inputs.COMBINED_EXAMPLES:
        consumer = delivery / example
        for name, path in inputs.selected_example_sources(destination, example).items():
            write(consumer / 'src' / name, path.read_text())
        write(consumer / 'cjpm.toml', inputs.combined_manifest(example, option))
        write(consumer / 'cjpm.lock', 'lock\n')

    for name in inputs.required_logs('production'):
        # Logs the gate writes itself (trimpath, source/specification checks)
        # already exist; the rest stand in for build and run output.
        if not (destination / name).exists():
            write(destination / name, f'{name} fixture output\n')
    inputs.write_log_manifest(destination, 'production')
    (destination / 'sdk.txt').write_text(SDK)
    (destination / 'platform.txt').write_text(PLATFORM)
    (destination / 'cjpm.txt').write_text('cjpm fixture\n')
    (destination / 'cc.txt').write_text('C compiler fixture\n')

    for name in required_artifacts():
        # Artifacts the gate really produces stay byte-identical to what built
        # them; only stand-ins for binaries that were never built are stubbed.
        if not (destination / name).exists():
            write(destination / name, f'{name}\n')
    manifest(destination, required_artifacts(), destination / 'artifacts.sha256')
    write_receipt(destination, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))


def required_artifacts():
    from verify_delivery import REQUIRED_ARTIFACTS, REQUIRED_LOCKS
    names = set(REQUIRED_ARTIFACTS) | set(REQUIRED_LOCKS)
    names.update(('source/combined-delivery/oros/oros.cjo',
                  'source/combined-delivery/oros/oros.bytes.cjo'))
    return sorted(names)


def write_receipt(directory, name, keys):
    directory = Path(directory)
    (directory / name).write_text(''.join(
        f'{inputs.sha256_file(directory / key)}  {key}\n' for key in keys))


def reanchor(work, gate):
    """Refresh one receipt digest after a deliberate, sanctioned mutation."""
    path = work / 'release-anchor.json'
    data = json.loads(path.read_text())
    for record in data['gates']:
        if record['gate'] == gate:
            record['receipt_sha256'] = inputs.sha256_file(work / gate / record['receipt'])
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + '\n')


def anchor(root, work, extra=()):
    gates = []
    for gate, entrypoint, receipt in (
            ('daily', 'validate.sh', 'daily-pass.sha256'),
            ('packaging-a', 'validate_packaging.sh', 'packaging-pass.sha256'),
            ('packaging-b', 'validate_packaging.sh', 'packaging-pass.sha256')):
        destination = work / gate
        gates.append({
            'gate': gate,
            'destination': gate,
            'receipt': receipt,
            'receipt_sha256': inputs.sha256_file(destination / receipt),
            'entrypoint': entrypoint,
            'entrypoint_sha256': inputs.sha256_file(root / entrypoint),
            'exit_code': 0,
            'finished': '2026-01-01T00:00:00Z',
        })
    path = work / 'release-anchor.json'
    # Every declared substitution, defaults plus the caller's, is anchored.
    overlays = [{'source': source, 'target': target}
                for target, source in sorted(inputs.declared_overlays(extra).items())]
    path.write_text(json.dumps({'schema': 'oros-release-anchor/1',
                                'inventories': inputs.frozen_inventories(root),
                                'overlays': overlays,
                                'gates': gates}, indent=2, sort_keys=True) + '\n')
    return path


def build_evidence(root, work, extra=()):
    work.mkdir()
    build_daily(root, work / 'daily', extra)
    build_packaging(root, work / 'packaging-a')
    build_packaging(root, work / 'packaging-b')
    return anchor(root, work, extra)


def verify(work):
    import verify_delivery
    return verify_delivery.verify(work / 'daily', work / 'packaging-a', work / 'packaging-b',
                                  work / 'release-anchor.json')


def gate_main(argv):
    kind, destination = argv[0], Path(argv[1])
    if destination.exists():
        raise SystemExit('destination exists')
    if os.environ.get('FIXTURE_FAIL') == destination.name:
        destination.mkdir(mode=0o700)
        (destination / 'partial.log').write_text('incomplete\n')
        return 1
    if kind == 'daily':
        build_daily(Path.cwd(), destination)
    else:
        build_packaging(Path.cwd(), destination)
    if os.environ.get('FIXTURE_EDIT') == destination.name:
        (Path.cwd() / 'core/src/x.cj').write_text('edited mid-run\n')
    return 0


def expect_failure(work, label, mutate, contains=None):
    try:
        mutate()
    except FileNotFoundError:
        pass
    try:
        verify(work)
    except (ValueError, OSError) as error:
        if contains and contains not in str(error):
            raise AssertionError(f'{label}: unexpected report: {error}') from error
        print(f'rejected {label}: {error}')
        return
    raise AssertionError(f'{label}: verification accepted mutated evidence')


def drop_row(path):
    path.write_text('\n'.join(path.read_text().splitlines()[:-1]) + '\n')


def selftest(tmp):
    root = build_fixture(tmp)
    work = tmp / 'run'
    build_evidence(root, work)
    verify(work)
    print('accepted controlled evidence')

    snapshot = tmp / 'snapshot'
    shutil.copytree(work, snapshot)

    def restore():
        shutil.rmtree(work)
        shutil.copytree(snapshot, work)

    expect_failure(work, 'modified treatment of a receipt',
                   lambda: (work / 'daily/daily-pass.sha256').write_text(
                       (work / 'daily/daily-pass.sha256').read_text() + '\n'),
                   'not the anchored one')
    restore()
    expect_failure(work, 'changed toolchain version',
                   lambda: (work / 'packaging-b/cc.txt').write_text('unrecorded compiler\n'),
                   'cc.txt')
    restore()
    expect_failure(work, 'raw log removal',
                   lambda: (work / 'daily/events.sha256').write_text(
                       '\n'.join((work / 'daily/events.sha256').read_text().splitlines()[:-1])
                       + '\n'), 'events.sha256')
    restore()
    expect_failure(work, 'shipping log removal',
                   lambda: (work / 'packaging-a/qualification-surface.log').unlink(),
                   'required log missing')
    restore()
    expect_failure(work, 'scenario log removal', lambda: (work / 'daily/beta.log').unlink(),
                   'required log missing')
    restore()
    expect_failure(work, 'matrix row removal',
                   lambda: drop_row(work / 'daily/matrix.tsv'), 'matrix.tsv')
    restore()

    altered = tmp / 'altered'
    shutil.copytree(work / 'daily', altered)
    drop_row(altered / 'matrix.tsv')
    try:
        import verify_delivery
        verify_delivery.verify_matrix(altered, inputs.verify_manifest(
            altered / 'source', altered / 'sources.sha256'))
    except ValueError as error:
        if 'does not match' not in str(error):
            raise AssertionError(f'matrix recomputation: unexpected report: {error}') from error
        print(f'rejected matrix row removal against recomputation: {error}')
    else:
        raise AssertionError('matrix recomputation accepted a modified matrix')
    shutil.rmtree(altered)

    def copy_dir():
        shutil.rmtree(work / 'packaging-b')
        shutil.copytree(work / 'packaging-a', work / 'packaging-b')
    expect_failure(work, 'copied packaging directory', copy_dir, 'anchored one')
    restore()

    expect_failure(work, 'mismatched artifact',
                   lambda: (work / 'packaging-b/source/combined-delivery/oros/liboros.so')
                   .write_text('tampered\n'), 'liboros.so')
    restore()
    expect_failure(work, 'removed compile input',
                   lambda: (work / 'packaging-b/inputs/core/src/x.cj').unlink(), 'missing file')
    restore()
    expect_failure(work, 'mismatched compiled tree',
                   lambda: (work / 'packaging-b/source/core/src/x.cj').write_text('different\n'),
                   'compiled tree differs')
    restore()
    expect_failure(work, 'rewritten trimpath log',
                   lambda: (work / 'packaging-b/trimpath.log').write_text(
                       'patched 9 manifests with --trimpath=/elsewhere/source\n'), 'trimpath')
    restore()

    def overlay_drift():
        (work / 'daily/qualification/core/src/io/completion_storage.cj').write_text('tampered\n')
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'overlay substitution drift', overlay_drift, 'qualification')
    restore()

    def extra_file():
        (work / 'daily/qualification/core/src/extra.cj').write_text('sneaky\n')
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'undeclared qualification file', extra_file, 'qualification')
    restore()

    # Two different gaps: a qualification-only target that was never copied,
    # and a substitution of an original that the overlay tree dropped.
    expect_failure(work, 'missing qualification-only compilation unit',
                   lambda: (work / 'daily/qualification/linux/src/probe_qualification.cj').unlink(),
                   'missing declared overlay target')
    restore()
    expect_failure(work, 'missing substituted original',
                   lambda: (work / 'daily/qualification/linux/src/net/network_qualification.cj')
                   .unlink(), 'missing copied input')
    restore()

    def overlay_recorded_not_applied():
        # The anchor claims a substitution the gate never copied.
        path = work / 'release-anchor.json'
        data = json.loads(path.read_text())
        data['overlays'].append({'source': 'consumer/qualification/m23_completion_storage.cj',
                                 'target': 'core/src/io/never_applied.cj'})
        path.write_text(json.dumps(data))
    expect_failure(work, 'anchor records a substitution the gate never applied',
                   overlay_recorded_not_applied, 'missing declared overlay target')
    restore()

    def overlay_outside_roots():
        # Substitutions may only land under the roots the overlay tree copies.
        path = work / 'release-anchor.json'
        data = json.loads(path.read_text())
        data['overlays'].append({'source': 'consumer/qualification/m23_completion_storage.cj',
                                 'target': 'docs/oros/elsewhere.cj'})
        path.write_text(json.dumps(data))
    expect_failure(work, 'overlay target outside the qualification roots',
                   overlay_outside_roots, 'outside the qualification roots')
    restore()

    def overlay_top_level():
        (work / 'daily/qualification/docs').mkdir()
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'unexpected qualification top-level entry', overlay_top_level,
                   'top-level entries')
    restore()

    def combined_drift():
        (work / 'packaging-b/source/combined-build/core/src/testing/t.cj').parent.mkdir(
            parents=True, exist_ok=True)
        (work / 'packaging-b/source/combined-build/core/src/testing/t.cj').write_text('sneaky\n')
        write_receipt(work / 'packaging-b', 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
    expect_failure(work, 'testing package in combined build', combined_drift, 'combined')
    restore()

    def undeclared_negative():
        name = 'consumer/negative/undeclared_surface.cj'
        for gate in ('packaging-a', 'packaging-b'):
            run = work / gate
            (run / 'inputs' / name).write_text('// new negative\n')
            (run / 'source' / name).write_text('// new negative\n')
            entries = dict(inputs.verify_manifest(run / 'inputs', run / 'sources.sha256'))
            entries[name] = inputs.sha256_file(run / 'inputs' / name)
            manifest(run / 'inputs', entries, run / 'sources.sha256')
            write_receipt(run, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
            reanchor(work, gate)
    expect_failure(work, 'negative fixture absent from the declarations', undeclared_negative,
                   'undeclared negative fixture')
    restore()

    def overlay_undeclared():
        # Record nothing extra, but substitute a different retained file.
        (work / 'daily/qualification/core/src/x.cj').write_text('elsewhere\n')
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'undeclared substitution of an original', overlay_undeclared,
                   'qualification')
    restore()

    def anchor_overlay_drift():
        path = work / 'release-anchor.json'
        data = json.loads(path.read_text())
        data['overlays'].append({'source': 'consumer/qualification/m23_completion_storage.cj',
                                 'target': 'core/src/io/completion_storage.cj'})
        path.write_text(json.dumps(data))
    expect_failure(work, 'duplicate overlay in the anchor', anchor_overlay_drift, 'overlay')
    restore()

    # A runner-declared extra overlay is accepted, and tampering with it is not.
    extra_root = build_fixture(tmp / 'extra')
    extra_source = 'consumer/qualification/shipping_probe.cj'
    extra_target = 'linux/src/shipping_probe.cj'
    write(extra_root / extra_source, 'shipping probe substitution\n')
    extra_work = tmp / 'extra-run'
    build_evidence(extra_root, extra_work, [f'{extra_source}:{extra_target}'])
    verify(extra_work)
    print('accepted a runner-declared extra overlay')
    (extra_work / 'daily/qualification' / extra_target).write_text('tampered\n')
    write_receipt(extra_work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    try:
        verify(extra_work)
    except ValueError as error:
        if 'qualification' not in str(error):
            raise AssertionError(f'extra overlay tamper: unexpected report: {error}') from error
        print(f'rejected tampered extra overlay: {error}')
    else:
        raise AssertionError('verification accepted a tampered extra overlay')

    def forged_receipt():
        (work / 'packaging-b/inputs/core/src/x.cj').write_text('forged\n')
        manifest(work / 'packaging-b/inputs',
                 sorted(inputs.frozen_inventories(root)['packaging']
                        | inputs.frozen_inventories(root)['common']),
                 work / 'packaging-b/sources.sha256')
        write_receipt(work / 'packaging-b', 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
    expect_failure(work, 're-hashed receipt after input swap', forged_receipt,
                   'not the anchored one')
    restore()

    nested = work / 'daily/release-anchor.json'
    shutil.copyfile(work / 'release-anchor.json', nested)
    try:
        import verify_delivery
        verify_delivery.verify(work / 'daily', work / 'packaging-a', work / 'packaging-b', nested)
    except ValueError as error:
        print(f'rejected anchor inside a run directory: {error}')
    else:
        raise AssertionError('anchor inside a run directory was accepted')
    nested.unlink()

    def drop_artifact_entry():
        target = work / 'packaging-a/artifacts.sha256'
        target.write_text('\n'.join(line for line in target.read_text().splitlines()
                                    if 'liboros_linux_native.a' not in line) + '\n')
        write_receipt(work / 'packaging-a', 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
    expect_failure(work, 'removed artifact entry after re-hash', drop_artifact_entry,
                   'not the anchored one')
    restore()

    def omit_from_both(name):
        for gate in ('packaging-a', 'packaging-b'):
            run = work / gate
            inventory = inputs.verify_manifest(run, run / 'artifacts.sha256')
            del inventory[name]
            manifest(run, inventory, run / 'artifacts.sha256')
            write_receipt(run, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
            reanchor(work, gate)

    for name in ('source/examples/process/cjpm.lock', 'source/combined-delivery/oros/oros.bytes.cjo'):
        expect_failure(work, f'one shared omitted artifact: {name}',
                       lambda: omit_from_both(name), 'omits required artifacts')
        restore()

    return root


def runner_test(tmp):
    root = build_fixture(tmp / 'runner')
    failed = tmp / 'runner-failed'
    environment = dict(os.environ, FIXTURE_FAIL='packaging-b')
    completed = subprocess.run(
        [sys.executable, str(root / 'release_runner.py'), '--work', failed.name],
        cwd=tmp, env=environment, capture_output=True, text=True)
    if completed.returncode == 0:
        raise AssertionError('runner accepted a failing gate')
    gates = json.loads((failed / 'release-anchor.json').read_text())['gates']
    if len(gates) != 2 or gates[-1]['gate'] != 'packaging-a':
        raise AssertionError(f'runner anchored a failed gate: {gates}')
    if not (failed / 'packaging-b').exists():
        raise AssertionError('failed gate destination was removed; partial evidence must stay')
    print('rejected failing runner gate without anchoring it')

    work = tmp / 'runner-run'
    completed = subprocess.run(
        [sys.executable, str(root / 'release_runner.py'), '--work', str(work)],
        cwd=tmp, capture_output=True, text=True)
    if completed.returncode != 0:
        raise AssertionError('runner failed: ' + (completed.stdout + completed.stderr))
    data = json.loads((work / 'release-anchor.json').read_text())
    if [gate['gate'] for gate in data['gates']] != ['daily', 'packaging-a', 'packaging-b']:
        raise AssertionError(f'runner did not anchor all three gates: {data["gates"]}')
    if data['inventories'] != inputs.frozen_inventories(root):
        raise AssertionError('anchor did not freeze the pre-run inventories')
    print('runner anchored and verified all three gates')

    drifted = tmp / 'runner-drift'
    completed = subprocess.run(
        [sys.executable, str(root / 'release_runner.py'), '--work', str(drifted)],
        cwd=tmp, env=dict(os.environ, FIXTURE_EDIT='packaging-a'),
        capture_output=True, text=True)
    if completed.returncode == 0:
        raise AssertionError('runner accepted inputs that changed during the run')
    data = json.loads((drifted / 'release-anchor.json').read_text())
    if any(gate['gate'] == 'packaging-a' for gate in data['gates']):
        raise AssertionError('runner anchored a gate after the inventory drifted')
    if inputs.sha256_file(root / 'core/src/x.cj') == \
            data['inventories']['common']['core/src/x.cj']:
        raise AssertionError('fixture gate did not actually edit the checkout')
    print('rejected mid-run inventory drift without anchoring it')


def main():
    base = Path.home() / '.cache/agent-tmp'
    if not base.is_dir():
        base = Path(tempfile.gettempdir())
    with tempfile.TemporaryDirectory(prefix='oros-release-selftest.', dir=base) as tmp:
        tmp = Path(tmp)
        tmp.chmod(0o700)
        selftest(tmp)
        runner_test(tmp)
    print('PASS release self-test')


if __name__ == '__main__':
    main()
