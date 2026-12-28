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
import tarfile
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import release_inputs as inputs  # noqa: E402
from verify_delivery import DAILY_RECEIPT, PACKAGING_RECEIPT  # noqa: E402

CROSS = tuple(name for name in inputs.PACKAGING_EXTRAS
              if name.startswith('tests/consumer/negative/'))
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
    for number, run in enumerate((row for row in runs if row['scenario'] != 'gamma'), 1):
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
MANIFEST = '[package]\n  name = "fixture"\n  compile-option = "-O2"\n'


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)


def manifest(root, names, destination):
    Path(destination).write_text(''.join(
        f'{inputs.sha256_file(Path(root) / name)}  {name}\n' for name in sorted(names)))


def build_fixture(base):
    root = base / 'checkout'
    write(root / 'src/core/cjpm.toml', MANIFEST)
    write(root / 'src/core/src/x.cj', 'x\n')
    write(root / 'src/core/src/http/public_suffix_data.cj', '// generated MPL fixture\n')
    write(root / 'src/core/src/testing/t.cj', 'testing\n')
    write(root / 'src/core/src/io/completion_storage.cj', 'original storage\n')
    write(root / 'src/platforms/linux/cjpm.toml', MANIFEST)
    write(root / 'src/platforms/linux/native/x.h', 'x\n')
    write(root / 'src/platforms/linux/src/cfg.toml', 'cfg\n')
    write(root / 'src/platforms/linux/src/net/network_qualification.cj', 'original network\n')
    write(root / 'tests/consumer/cjpm.toml', MANIFEST)
    write(root / 'tests/consumer/src/extra.cj', '// fixture\n')
    write(root / 'examples/pipe/cjpm.toml', MANIFEST)
    write(root / 'examples/pipe/src/main.cj', '// fixture\n')
    for module in inputs.JSON_MODULES:
        write(root / module / 'cjpm.toml', MANIFEST)
    for example in inputs.STATIC_EXAMPLES:
        write(root / f'examples/{example}/cjpm.toml', MANIFEST)
        write(root / f'examples/{example}/src/main.cj', f'// {example}\n')
    for source, target in inputs.DAILY_OVERLAYS:
        existing = root / target
        if not existing.exists() and target != 'src/platforms/linux/src/probe_qualification.cj':
            write(existing, f'original {target}\n')
        write(root / source, f'substitution for {target}\n')
    for name in CROSS:
        write(root / name, '// fixture\n')
    for name in inputs.PACKAGING_EXTRAS:
        # The specification documents and licence are real inputs; the fixture
        # only stubs the ones it does not otherwise need.
        if not (root / name).exists():
            write(root / name, f'fixture {name}\n')
    for path in (*inputs.JSON_PACKAGE_ROOTS, 'tests/consumer/json_native'):
        write(root / path / 'fixture.cj', '// inventory fixture\n')
    for name in inputs.JSON_HEADERS:
        write(root / name, f'/* installed header fixture {name} */\n')
    write(root / 'scripts/verify_delivery.py', (HERE / 'verify_delivery.py').read_text())
    write(root / 'scripts/release_inputs.py', (HERE / 'release_inputs.py').read_text())
    write(root / 'scripts/release_runner.py', (HERE / 'release_runner.py').read_text())
    write(root / 'scripts/matrix.py', STUB_MATRIX)
    write(root / 'scripts/release_gate.sh', (HERE / 'release_gate.sh').read_text())
    write(root / inputs.DAILY_SCENARIO_PLAN,
          'mode\tscenario\tlog\nconsumer\tbeta\tbeta.log\nconsumer\tgamma\tgamma.log\n'
          'gate\tcore-lifecycle-tests\tcore-tests.log\n')
    for kind, name in (('daily', 'scripts/validate.sh'), ('packaging', 'scripts/validate_packaging.sh')):
        write(root / name, GATE_STUB.format(kind=kind))
    write(root / 'scripts/release_selftest.py', (HERE / 'release_selftest.py').read_text())
    write(root / 'scripts/fixture_gate.py', GATE_SHIM)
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
    logs = {'beta.log': 'PASS beta\n', 'gamma.log': 'PASS gamma\n'}
    for name in inputs.DAILY_FIXED_LOGS:
        write(destination / name, f'{name} fixture output\n')
    for name, data in logs.items():
        (destination / name).write_text(data)
    (destination / 'scenarios.tsv').write_text(
        'scenario\tstatus\tlog\ncore-lifecycle-tests\tpass\tcore-tests.log\n' + ''.join(
            f'{name[:-4]}\tpass\t{name}\n' for name in logs))
    subprocess.run([sys.executable, str(destination / 'source/scripts/matrix.py'), str(destination)],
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
    for name in inputs.replay_inputs('daily'):
        write(destination / name, f'qualification fixture: {name}\n')
    write_receipt(destination, 'daily-pass.sha256', sorted(DAILY_RECEIPT))


def write_specification(run, changed=None, leaked=None):
    with tarfile.open(run / 'oros-specification.tar', 'w', format=tarfile.USTAR_FORMAT) as tar:
        for name in inputs.SPECIFICATION_MEMBERS:
            with (run / 'inputs' / name).open('rb') as source:
                member = tarfile.TarInfo(name)
                member.size = os.fstat(source.fileno()).st_size
                if name == changed:
                    member.size -= 1
                if name == leaked:
                    member.uname = 'example-user'
                tar.addfile(member, source)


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
    write_specification(destination)
    write(destination / 'native/LICENSE', (destination / 'inputs/LICENSE').read_text())
    shutil.copytree(destination / 'inputs', destination / 'source')
    patched = inputs.apply_trimpath(destination / 'source')
    option = f'--trimpath={destination.resolve()}/source'
    (destination / 'trimpath.log').write_text(inputs.trimpath_record(patched, option) + '\n')

    build = destination / 'source/combined-build'
    selected = inputs.combined_sources(destination / 'inputs')
    for name, path in selected.items():
        target = build / 'src/core/src' / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, target)
    manifest_text, _ = inputs.trimpath_rewrite(
        (destination / 'inputs/src/core/cjpm.toml').read_text(), option, combine=True)
    write(build / 'src/core/cjpm.toml',
          manifest_text + '\n[profile.build.combined]\n  oros = "dynamic"\n')
    write(build / 'src/core/cjpm.lock', 'lock\n')

    provider = destination / 'source/combined-delivery/oros'
    target = destination / 'combined-target/release/oros'
    for name in ('liboros.so', 'oros.cjo', 'oros.bytes.cjo'):
        write(provider / name, f'{name}\n')
        write(target / name, f'{name}\n')
    delivery = destination / 'source/combined-delivery'
    for name in ('LICENSE', 'THIRD_PARTY_NOTICES.md'):
        shutil.copyfile(destination / 'inputs' / name, delivery / name)
    write(delivery / 'third_party/rfc7541/LICENSE', (root / 'third_party/rfc7541/LICENSE').read_text())
    for name in inputs.JSON_LICENSES[:2]:
        write(delivery / name, (root / name).read_text())
    for name in inputs.PSL_SOURCE:
        target = delivery / 'mpl-source' / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(destination / 'inputs' / name, target)
    for example in inputs.COMBINED_EXAMPLES:
        consumer = delivery / example
        for name, path in inputs.selected_example_sources(destination, example).items():
            write(consumer / 'src' / name, path.read_text())
        write(consumer / 'cjpm.toml', inputs.combined_manifest(example))
        write(destination / 'combined-compile-manifests' / f'{example}.toml',
              inputs.combined_manifest(example, option))
        write(consumer / 'cjpm.lock', 'lock\n')

    choices = destination / 'source/json-delivery'
    produced = destination / 'json-packaging'
    relocation = produced / 'relocated'
    relocated = {'installed-c', *(f'{name}/target/release/bin/main' for name in inputs.JSON_CONSUMERS),
                 *(f'standalone-{name}/consumer/target/release/bin/main' for name in inputs.JSON_STANDALONE)}
    for name in sorted(relocated):
        write(relocation / name, f'{name} executable fixture\n')
    headers = {Path(name).name: name for name in inputs.JSON_HEADERS}
    for name in inputs.json_delivery_members():
        if name.startswith('include/'):
            value = (root / headers[Path(name).name]).read_text()
            write(choices / name, value)
            write(relocation / name, value)
            relocated.add(name)
            continue
        if not name.startswith('lib/'):
            write(choices / name, (root / name).read_text())
            continue
        basename = Path(name).name
        if basename.startswith('libol_json_'):
            producer = produced / 'native'
        else:
            package = Path(name).parent.name
            producer = produced / 'producer' / package
        write(producer / basename, f'{name}\n')
        write(choices / name, f'{name}\n')
        relative = f'choices/{name.removeprefix("lib/")}'
        write(relocation / relative, f'{name}\n')
        relocated.add(relative)
    manifest(relocation, sorted(relocated), produced / 'relocated.sha256')

    for name in inputs.required_logs('production'):
        # Logs the gate writes itself (trimpath, source/specification checks)
        # already exist; the rest stand in for build and run output.
        if not (destination / name).exists():
            text = f'{name} fixture output\n'
            if name.endswith('-build.log') or name in {f'json-packaging/{Path(m).name}.log' for m in inputs.JSON_MODULES}:
                packages = ['oros', 'oros.bytes', 'oros_linux', 'fixture']
                label = Path(name).stem.removesuffix('-build')
                if label.startswith('combined-'):
                    packages = [f'oros_{label.removeprefix("combined-")}_example']
                elif label.startswith('installed-'):
                    packages = [inputs.JSON_CONSUMERS[label.removeprefix('installed-')]]
                elif label.startswith('standalone-'):
                    packages = ['oros_installed_' + label.removeprefix('standalone-')]
                elif label.startswith('json_'):
                    packages = ['oros_' + label]
                text = ''.join(f'Compiling package `{pkg}`: cjc -p src -O2\n' for pkg in packages)
            write(destination / name, text)
    inputs.write_log_manifest(destination, 'production')
    (destination / 'sdk.txt').write_text(SDK)
    (destination / 'platform.txt').write_text(PLATFORM)
    (destination / 'cjpm.txt').write_text('cjpm fixture\n')
    (destination / 'cc.txt').write_text('C compiler fixture\n')

    names = required_artifacts(destination)
    for name in names:
        # Artifacts the gate really produces stay byte-identical to what built
        # them; only stand-ins for binaries that were never built are stubbed.
        if not (destination / name).exists():
            write(destination / name, f'{name}\n')
    manifest(destination, names, destination / 'artifacts.sha256')
    for name in inputs.replay_inputs('packaging'):
        write(destination / name, f'packaging observer fixture: {name}\n')
    write_receipt(destination, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))


def required_artifacts(run):
    from verify_delivery import REQUIRED_ARTIFACTS, REQUIRED_LOCKS
    names = set(REQUIRED_ARTIFACTS) | set(REQUIRED_LOCKS)
    names.update(('source/combined-delivery/oros/oros.cjo',
                  'source/combined-delivery/oros/oros.bytes.cjo'))
    for example in inputs.COMBINED_EXAMPLES:
        base = f'source/combined-delivery/{example}'
        names.add(f'{base}/cjpm.toml')
        names.update(f'{base}/src/{name}' for name in inputs.selected_example_sources(run, example))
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
            ('daily', 'scripts/validate.sh', 'daily-pass.sha256'),
            ('packaging-a', 'scripts/validate_packaging.sh', 'packaging-pass.sha256'),
            ('packaging-b', 'scripts/validate_packaging.sh', 'packaging-pass.sha256')):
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
        (Path.cwd() / 'src/core/src/x.cj').write_text('edited mid-run\n')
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
    for member in ('daily/target/release/bin/main', 'daily/native/liboros_linux_native.a',
                   'packaging-a/fs-target/release/oros/oros.fs.cjo',
                   'packaging-b/sync-target/release/oros/liboros.io.a'):
        expect_failure(work, f'substituted external replay input {member}',
                       lambda: (work / member).write_bytes(b'not the signed input'))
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
    expect_failure(work, 'retained archive symbol report removed',
                   lambda: (work / 'packaging-a/archive.undefined').unlink(),
                   'required log missing: archive.undefined')
    restore()
    expect_failure(work, 'retained combined ELF dependency report removed',
                   lambda: (work / 'packaging-b/combined-http_core.dynamic').unlink(),
                   'required log missing: combined-http_core.dynamic')
    restore()
    expect_failure(work, 'scenario log removal', lambda: (work / 'daily/beta.log').unlink(),
                   'required log missing')
    restore()
    def omit_unmapped_scenario():
        daily = work / 'daily'
        events = inputs.verify_manifest(daily, daily / 'events.sha256')
        rows = (daily / 'scenarios.tsv').read_text().splitlines()
        if not any(row.startswith('gamma\t') for row in rows):
            raise AssertionError('missing unmapped scenario from the fixture')
        write(daily / 'scenarios.tsv', '\n'.join(row for row in rows if not row.startswith('gamma\t')) + '\n')
        del events['gamma.log']
        (daily / 'gamma.log').unlink()
        manifest(daily, events, daily / 'events.sha256')
        write_receipt(daily, 'daily-pass.sha256', sorted(DAILY_RECEIPT))
        reanchor(work, 'daily')
    expect_failure(work, 'same matrix but an omitted planned scenario', omit_unmapped_scenario,
                   'scenario log inventory: gamma')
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

    def rehash_altered_json_install():
        run = work / 'packaging-b'
        names = inputs.verify_manifest(run, run / 'artifacts.sha256')
        write(run / 'source/json-delivery/lib/oros_json_macros/oros_json_macros.cjo', 'substituted macro CJO\n')
        manifest(run, names, run / 'artifacts.sha256')
        write_receipt(run, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
        reanchor(work, 'packaging-b')

    expect_failure(work, 'rehashed JSON install not from the declared producer',
                   rehash_altered_json_install, 'does not match the producer output')
    restore()
    expect_failure(work, 'changed executed relocated binary',
                   lambda: (work / 'packaging-b/json-packaging/relocated/smoke/target/release/bin/main')
                   .write_text('unrecorded installed executable\n'), 'relocated.sha256')
    restore()
    expect_failure(work, 'removed compile input',
                   lambda: (work / 'packaging-b/inputs/src/core/src/x.cj').unlink(), 'missing file')
    restore()
    expect_failure(work, 'mismatched compiled tree',
                   lambda: (work / 'packaging-b/source/src/core/src/x.cj').write_text('different\n'),
                   'compiled tree differs')
    restore()
    expect_failure(work, 'rewritten trimpath log',
                   lambda: (work / 'packaging-b/trimpath.log').write_text(
                       'patched 9 manifests with --trimpath=/elsewhere/source\n'), 'trimpath')
    restore()

    def overlay_drift():
        (work / 'daily/qualification/src/core/src/io/completion_storage.cj').write_text('tampered\n')
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'overlay substitution drift', overlay_drift, 'qualification')
    restore()

    def extra_file():
        (work / 'daily/qualification/src/core/src/extra.cj').write_text('sneaky\n')
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'undeclared qualification file', extra_file, 'qualification')
    restore()

    # Two different gaps: a qualification-only target that was never copied,
    # and a substitution of an original that the overlay tree dropped.
    expect_failure(work, 'missing qualification-only compilation unit',
                   lambda: (work / 'daily/qualification/src/platforms/linux/src/probe_qualification.cj').unlink(),
                   'missing declared overlay target')
    restore()
    expect_failure(work, 'missing substituted original',
                   lambda: (work / 'daily/qualification/src/platforms/linux/src/net/network_qualification.cj')
                   .unlink(), 'missing copied input')
    restore()

    def overlay_recorded_not_applied():
        # The anchor claims a substitution the gate never copied.
        path = work / 'release-anchor.json'
        data = json.loads(path.read_text())
        data['overlays'].append({'source': 'tests/consumer/qualification/m23_completion_storage.cj',
                                 'target': 'src/core/src/io/never_applied.cj'})
        path.write_text(json.dumps(data))
    expect_failure(work, 'anchor records a substitution the gate never applied',
                   overlay_recorded_not_applied, 'missing declared overlay target')
    restore()

    def overlay_outside_roots():
        # Substitutions may only land under the roots the overlay tree copies.
        path = work / 'release-anchor.json'
        data = json.loads(path.read_text())
        data['overlays'].append({'source': 'tests/consumer/qualification/m23_completion_storage.cj',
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

    def overlay_sibling():
        (work / 'daily/qualification/src/platforms/extra').mkdir()
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'undeclared qualification platform', overlay_sibling, 'top-level entries')
    restore()

    def combined_drift():
        (work / 'packaging-b/source/combined-build/src/core/src/testing/t.cj').parent.mkdir(
            parents=True, exist_ok=True)
        (work / 'packaging-b/source/combined-build/src/core/src/testing/t.cj').write_text('sneaky\n')
        write_receipt(work / 'packaging-b', 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
    expect_failure(work, 'testing package in combined build', combined_drift, 'combined')
    restore()

    def undeclared_negative():
        name = 'tests/consumer/negative/undeclared_surface.cj'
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
        (work / 'daily/qualification/src/core/src/x.cj').write_text('elsewhere\n')
        write_receipt(work / 'daily', 'daily-pass.sha256', sorted(DAILY_RECEIPT))
    expect_failure(work, 'undeclared substitution of an original', overlay_undeclared,
                   'qualification')
    restore()

    def anchor_overlay_drift():
        path = work / 'release-anchor.json'
        data = json.loads(path.read_text())
        data['overlays'].append({'source': 'tests/consumer/qualification/m23_completion_storage.cj',
                                 'target': 'src/core/src/io/completion_storage.cj'})
        path.write_text(json.dumps(data))
    expect_failure(work, 'duplicate overlay in the anchor', anchor_overlay_drift, 'overlay')
    restore()

    # A runner-declared extra overlay is accepted, and tampering with it is not.
    extra_root = build_fixture(tmp / 'extra')
    extra_source = 'tests/consumer/qualification/shipping_probe.cj'
    extra_target = 'src/platforms/linux/src/shipping_probe.cj'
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
        (work / 'packaging-b/inputs/src/core/src/x.cj').write_text('forged\n')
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

    def replace_shipping_artifact(make):
        # Model a producer error common to both runs: matching receipts/digests
        # alone do not establish actual tar-to-source or license-to-source equality.
        for gate in ('packaging-a', 'packaging-b'):
            run = work / gate
            inventory = list(inputs.verify_manifest(run, run / 'artifacts.sha256'))
            make(run)
            manifest(run, inventory, run / 'artifacts.sha256')
            write_receipt(run, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
            reanchor(work, gate)
    expect_failure(work, 'same wrong proposal in both archived specifications',
                   lambda: replace_shipping_artifact(
                       lambda run: write_specification(run, changed='docs/oros/design.md')),
                   'specification archive: payload differs from input: docs/oros/design.md')
    restore()
    expect_failure(work, 'same unredacted owner in both specification archives',
                   lambda: replace_shipping_artifact(
                       lambda run: write_specification(run, leaked='docs/oros/design.md')),
                   'specification archive: wrong member metadata: docs/oros/design.md')
    restore()
    def append_specification_data(run):
        with (run / 'oros-specification.tar').open('ab') as archive:
            archive.write(b'example trailing bytes'.ljust(tarfile.BLOCKSIZE, b'\0'))
    expect_failure(work, 'nonzero data follows a complete specification archive',
                   lambda: replace_shipping_artifact(append_specification_data),
                   'specification archive: invalid post-archive padding')
    restore()
    def prepend_specification_extension(run):
        path = run / 'oros-specification.tar'
        content = path.read_bytes()
        member = tarfile.TarInfo(inputs.SPECIFICATION_MEMBERS[0])
        member.type = tarfile.XGLTYPE
        path.write_bytes(member.tobuf(format=tarfile.USTAR_FORMAT) + content)
    expect_failure(work, 'extension header precedes the correct specification members',
                   lambda: replace_shipping_artifact(prepend_specification_extension),
                   'specification archive: wrong member metadata')
    restore()
    expect_failure(work, 'both native licenses differ from frozen input',
                   lambda: replace_shipping_artifact(
                       lambda run: write(run / 'native/LICENSE', 'different license\n')),
                   'native/LICENSE differs from the retained license')
    restore()
    def leak_combined_manifest():
        run = work / 'packaging-a'
        original = list(inputs.verify_manifest(run, run / 'artifacts.sha256'))
        shutil.copyfile(run / 'combined-compile-manifests/bytes.toml',
                        run / 'source/combined-delivery/bytes/cjpm.toml')
        manifest(run, original, run / 'artifacts.sha256')
        write_receipt(run, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
        reanchor(work, 'packaging-a')
    expect_failure(work, 'private build manifest in the public combined delivery',
                   leak_combined_manifest, 'manifest is not the portable template')
    restore()

    def drop_combined_o2():
        run = work / 'packaging-a'
        original = list(inputs.verify_manifest(run, run / 'artifacts.sha256'))
        target = run / 'source/combined-delivery/bytes/cjpm.toml'
        target.write_text(target.read_text().replace('  compile-option = "-O2"\n', '', 1))
        manifest(run, original, run / 'artifacts.sha256')
        write_receipt(run, 'packaging-pass.sha256', sorted(PACKAGING_RECEIPT))
        reanchor(work, 'packaging-a')
    expect_failure(work, 'combined delivery manifest missing -O2',
                   drop_combined_o2, 'manifest is not the portable template')
    restore()

    for name in ('source/examples/process/cjpm.lock', 'source/combined-delivery/oros/oros.bytes.cjo',
                 'source/combined-delivery/bytes/cjpm.toml', 'source/combined-delivery/bytes/src/main.cj'):
        expect_failure(work, f'one shared omitted artifact: {name}',
                       lambda: omit_from_both(name), 'omits required artifacts')
        restore()

    return root


def runner_test(tmp):
    root = build_fixture(tmp / 'runner')
    unchanged = tmp / 'unapplied-overlay'
    completed = subprocess.run(
        [sys.executable, str(root / 'scripts/release_runner.py'), '--work', str(unchanged),
         '--overlay', 'tests/consumer/qualification/m23_completion_storage.cj:src/core/src/unapplied.cj'],
        cwd=tmp, capture_output=True, text=True)
    if (completed.returncode != 2 or unchanged.exists()
            or 'unrecognized arguments: --overlay' not in completed.stderr):
        raise AssertionError('runner started release work for a substitution the gate does not apply')

    failed = tmp / 'runner-failed'
    environment = dict(os.environ, FIXTURE_FAIL='packaging-b')
    completed = subprocess.run(
        [sys.executable, str(root / 'scripts/release_runner.py'), '--work', failed.name],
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
        [sys.executable, str(root / 'scripts/release_runner.py'), '--work', str(work)],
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
        [sys.executable, str(root / 'scripts/release_runner.py'), '--work', str(drifted)],
        cwd=tmp, env=dict(os.environ, FIXTURE_EDIT='packaging-a'),
        capture_output=True, text=True)
    if completed.returncode == 0:
        raise AssertionError('runner accepted inputs that changed during the run')
    data = json.loads((drifted / 'release-anchor.json').read_text())
    if any(gate['gate'] == 'packaging-a' for gate in data['gates']):
        raise AssertionError('runner anchored a gate after the inventory drifted')
    if inputs.sha256_file(root / 'src/core/src/x.cj') == \
            data['inventories']['common']['src/core/src/x.cj']:
        raise AssertionError('fixture gate did not actually edit the checkout')
    print('rejected mid-run inventory drift without anchoring it')


def gate_witness_test(tmp):
    helpers = str(HERE / 'release_gate.sh')
    log = tmp / 'witness.log'
    driver = 'set -euo pipefail; ulimit -c 0; source "$1"; shift; "$@"'
    for output, expected in (('started beta\n', 1), ('PASS beta\n', 0),
                             ('PASS beta\nPASS beta\n', 1)):
        # All three executions have normal exit 0; terminal evidence distinguishes them.
        child = subprocess.run(['bash', '-c', 'printf %s "$1"', 'consumer', output],
                               check=True, capture_output=True, text=True)
        log.write_text(child.stdout)
        completed = subprocess.run(['bash', '-c', driver, 'gate', helpers,
                                    'require_scenario_pass', 'beta', str(log)], capture_output=True)
        if completed.returncode != expected:
            raise AssertionError(f'wrong consumer terminal verdict for {output!r}')
    diagnostic = "undeclared identifier 'probe'"
    for action, expected, code in (('exit 1', 0, 1), ('kill -SEGV "$$"', 1, 139), ('exit 0', 1, 0)):
        compiled = subprocess.run(
            ['bash', '-c', driver, 'gate', helpers, 'expect_compile_rejection', 'bash', '-c',
             'printf "%s\\n" "$1" >&2; ' + action, 'compiler', diagnostic],
            capture_output=True, text=True)
        if (compiled.returncode != expected or diagnostic not in compiled.stderr or
                (expected and f'got exit {code}' not in compiled.stderr)):
            raise AssertionError(f'wrong negative compiler verdict for {action}: {compiled.stderr}')


def trimpath_rewrite_test(tmp):
    root = tmp / 'optimization'
    for name in inputs.release_modules():
        write(root / name / 'cjpm.toml', MANIFEST)
    inputs.check_release_manifests(root)
    for bad in ('', '-O0', '-O2 -O0'):
        write(root / 'examples/testing/cjpm.toml', MANIFEST.replace('-O2', bad))
        log = root / 'build.log'
        write(log, f'Compiling package `oros`: cjc -p src {bad}\n' if bad else '')
        for check, path in ((inputs.check_release_manifests, root), (inputs.check_optimized_commands, log)):
            try:
                check(path)
            except ValueError:
                continue
            raise AssertionError(f'accepted bad optimization flags: {bad}')
    write(log, 'Compiling package `oros`: cjc -p src -O2\n')
    try:
        inputs.check_optimized_commands(log, ('oros', 'oros_linux'))
    except ValueError as error:
        assert 'oros_linux' in str(error)
    else:
        raise AssertionError('accepted a build log missing the Linux package')
    opt = '--trimpath=/x/source'
    # Empty override-compile-option must never be matched as compile-option.
    with_o2 = '[package]\n  name = "oros_linux"\n  compile-option = "-O2"\n  override-compile-option = ""\n'
    out, changed = inputs.trimpath_rewrite(with_o2, opt, combine=False)
    assert changed and 'compile-option = "-O2 --trimpath=/x/source"' in out
    assert 'override-compile-option = ""' in out
    # Absent compile-option with empty override-compile-option must insert compile-option.
    only_override = '[package]\n  name = "fixture"\n  override-compile-option = ""\n'
    out, changed = inputs.trimpath_rewrite(only_override, opt)
    assert changed and f'compile-option = "{opt}"' in out
    assert 'override-compile-option = ""' in out
    # Non-empty override-compile-option (oros_linux_http_files) must be preserved.
    http_files = ('[package]\n  name = "oros_linux_http_files"\n'
                  '  compile-option = "-O2"\n'
                  '  override-compile-option = "--cfg=orosProcess=disabled,orosHttpFiles=enabled"\n')
    out, changed = inputs.trimpath_rewrite(http_files, opt, combine=True)
    assert changed and 'compile-option = "-O2 --trimpath=/x/source"' in out
    assert 'override-compile-option = "--cfg=orosProcess=disabled,orosHttpFiles=enabled"' in out
    # combined_manifest keeps -O2 with and without trimpath.
    assert '  compile-option = "-O2"\n' in inputs.combined_manifest('bytes')
    assert '--trimpath=' not in inputs.combined_manifest('bytes')
    assert f'  compile-option = "-O2 {opt}"\n' in inputs.combined_manifest('bytes', opt)
    # trimpath_option accepts both "-O2 --trimpath=..." and legacy "--trimpath=...".
    for value in (opt, f'-O2 {opt}'):
        run = tmp / ('opt-' + ('o2' if value.startswith('-O2') else 'legacy'))
        (run / 'source/src/core').mkdir(parents=True)
        (run / 'source/src/core/cjpm.toml').write_text(f'[package]\n  compile-option = "{value}"\n')
        (run / inputs.TRIMPATH_LOG).write_text(inputs.trimpath_record(1, opt) + '\n')
        assert inputs.trimpath_option(run) == (1, opt)


def main():
    base = Path.home() / '.cache/agent-tmp'
    if not base.is_dir():
        base = Path(tempfile.gettempdir())
    with tempfile.TemporaryDirectory(prefix='oros-release-selftest.', dir=base) as tmp:
        tmp = Path(tmp)
        tmp.chmod(0o700)
        trimpath_rewrite_test(tmp)
        selftest(tmp)
        gate_witness_test(tmp)
        runner_test(tmp)
    print('PASS release self-test')


if __name__ == '__main__':
    main()
