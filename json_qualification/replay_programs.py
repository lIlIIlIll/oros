"""Replay pinned non-benchmark qualification programs against the installed Oros build."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import subprocess

from installed_probe import InstalledProbe, build, invoke, migrate
from run_standards import manifests, run_lane


HERE = Path(__file__).resolve().parent
FREEZE_CASES = ('pure-late', 'generated-reader-late', 'version-mismatch', 'native-conflict',
                'activation-failure', 'primitives-failure', 'primitives-failure-wait',
                'concurrent-race', 'reentrant-use', 'initialization-wait')
PERSON_MODES = tuple(f'{kind}-{owned}{input_type}'
                     for kind in ('profile', 'address', 'person')
                     for owned in ('', 'owned-full-') for input_type in ('string', 'bytes'))
EXAMPLE_STDOUT = '''=== Generated typed codec ===
Alice
=== JsonNode AST ===
{
  "name": "Alice",
  "age": 30,
  "tags": [
    "cangjie",
    "json"
  ],
  "active": true
}
=== Built-in codec roundtrip ===
仓颉 JSON
'''


def program(installed, upstream, name, modules=()):
    package = 'qualification_' + name
    return installed.project(package, {p.name: migrate(p.read_text(), package)
                                       for p in (upstream / 'src').glob('*.cj')}, modules)


def expect(project, binary, output, args=(), label='run'):
    result = invoke(project, label, (binary, *args))
    if result.returncode or result.stderr or result.stdout != output.encode():
        raise ValueError(f'{project[0].name}/{label}: unexpected output or exit={result.returncode}')


def person(installed, runtime):
    project = program(installed, runtime / 'packages/person_hotpath_probe', 'person_hotpath', ('macros',))
    binary = build(project)
    pattern = rb'ns_per_op=([0-9.eE+-]+),gc_count=([0-9]+),gc_freed_bytes=([0-9]+)\n'
    for mode in PERSON_MODES:
        out = invoke(project, mode, (binary, mode))
        fields = re.fullmatch(pattern, out.stdout)
        if out.returncode or out.stderr or fields is None or not 0 < float(fields[1]) < float('inf'):
            raise ValueError(f'person hotpath {mode}: fixed-work probe failed')
    return {'modes': PERSON_MODES, 'warmup': 20000, 'iterations': 100000,
            'contract': 'upstream nonzero sink in all modes; acceptance timing not inferred'}


def standards(installed, corpora):
    inputs, cases = manifests(corpora)
    work = installed.work / 'standard_results'
    work.mkdir()
    outcomes = {}
    for lane in ('pure', 'formats'):
        modules = ('algorithms', 'schema_formats') if lane == 'formats' else ('algorithms',)
        package = 'qualification_standards_' + lane
        runner = (HERE / f'standards_{lane}/src/main.cj').read_text().replace(
            'import oros_json_standards_conformance.runStandards\n', '')
        project = installed.project(package, {
            'main.cj': migrate(runner, package),
            'conformance.cj': migrate((HERE / 'standards_conformance/src/main.cj').read_text(), package),
        }, modules)
        binary = build(project)
        old_loader = os.environ.get('LD_LIBRARY_PATH')
        os.environ['LD_LIBRARY_PATH'] = project[1]['LD_LIBRARY_PATH']
        try:
            result = run_lane(lane, binary, inputs[lane], cases[lane], work)
        finally:
            if old_loader is None:
                os.environ.pop('LD_LIBRARY_PATH')
            else:
                os.environ['LD_LIBRARY_PATH'] = old_loader
        if result is None:
            raise ValueError(f'{lane}: conformance or vocabulary admission checks failed')
        outcomes[lane] = result
    return outcomes


def macro_consumer(installed, macros):
    project = program(installed, macros / 'tests/consumer', 'macro_consumer', ('macros',))
    expect(project, build(project), '')
    result = invoke(project, 'tests', ('cjpm', 'test', '-j1', '--no-color', '--no-progress',
                                      '--timeout-each=10s'), deadline=90)
    expected = sum(len(re.findall(r'(?m)^\s*@TestCase\b', source.read_text()))
                   for source in (macros / 'tests/consumer/src').glob('*_test.cj'))
    totals = re.findall(rb'PASSED: (\d+), SKIPPED: 0, ERROR: 0\s+FAILED: 0', result.stdout)
    if result.returncode or not expected or not totals or int(totals[-1]) != expected:
        raise ValueError(f'macro consumer: expected all {expected} pinned cases')
    return {'tests': expected}


def characterize(installed, macros, selected):
    negative = macros / 'tests/compile_fail/removed_json_value.cj'
    package = 'qualification_macro_removed'
    project = installed.project(package, {'main.cj': migrate(negative.read_text(), package)}, ('macros',))
    out = invoke(project, 'rejected', ('cjpm', 'build', '-j1'))
    rejection = re.search(rb'(?im)undeclared[^\n]*JsonValue', out.stdout + out.stderr)
    if out.returncode == 0 or rejection is None:
        raise ValueError('missing removed @JsonValue diagnostic')
    read_examples = runpy.run_path(str(macros / 'tests/run_characterization.py'))['read_examples']
    results = {}
    for case in read_examples(macros):
        name = 'qualification_macro_' + case['qualifiedName'].rsplit('.', 1)[-1].lower()
        project = installed.project(name, {'main.cj': migrate(case['code'], name)}, ('macros',))
        expect(project, build(project), case['output'].strip('\n') + '\n')
        results[case['qualifiedName']] = hashlib.sha256(case['code'].encode()).hexdigest()
    if len(results) != 4 or 'macro-consumer' not in selected:
        raise ValueError('macro characterization requires its full consumer and four output contracts')
    return {'compile_negative': 'removed JsonValue', 'examples': results, 'mode': 'consumer-only'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('runtime', 'macros', 'corpora', 'combined', 'install', 'work'):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    installed = InstalledProbe(args.combined, args.install, args.work)
    cases = (
        ('R', 'packages/codec_integration/src/main.cj', 'codec-integration'),
        ('R', 'packages/examples/src/main.cj', 'examples'),
        ('R', 'packages/person_hotpath_probe/src/main.cj', 'person-hotpath'),
        ('R', 'packages/runtime_freeze_contract/src/main.cj', 'runtime-freeze'),
        ('R', 'packages/standards_conformance/src/main.cj', 'standards'),
        ('M', 'tests/consumer/src/main.cj', 'macro-consumer'),
        ('M', 'tests/run_characterization.py', 'macro-characterization'),
    )
    passed = {}
    with (installed.work / 'programs.ndjson').open('x') as log:
        for repo, path, case in cases:
            try:
                if case in ('codec-integration', 'examples', 'runtime-freeze'):
                    source = (args.runtime / path).parent.parent
                    modules = () if case == 'runtime-freeze' else ('macros',)
                    project = program(installed, source, case.replace('-', '_'), modules)
                    binary = build(project)
                    if case == 'runtime-freeze':
                        for mode in FREEZE_CASES:
                            expect(project, binary, f'runtime freeze contract passed: {mode}\n', (mode,), mode)
                        detail = {'cases': FREEZE_CASES}
                    else:
                        output = EXAMPLE_STDOUT if case == 'examples' else 'codec integration checks passed\n'
                        expect(project, binary, output)
                        detail = {'stdout': output}
                elif case == 'person-hotpath':
                    detail = person(installed, args.runtime)
                elif case == 'standards':
                    detail = standards(installed, args.corpora)
                elif case == 'macro-consumer':
                    detail = macro_consumer(installed, args.macros)
                else:
                    detail = characterize(installed, args.macros, passed)
            except (ValueError, subprocess.TimeoutExpired) as error:
                state, detail = 'fail', {'error': str(error).replace(str(installed.work), '<run>')}
            else:
                state = 'pass'
                passed[case] = detail
            root = args.runtime if repo == 'R' else args.macros
            raw = (root / path).read_bytes()
            print(json.dumps({'repo': repo, 'path': path, 'case': case, 'status': state, 'detail': detail,
                              'upstream_sha256': hashlib.sha256(raw).hexdigest()}, ensure_ascii=False), file=log, flush=True)
            print(f'{state.upper()} {case}', flush=True)
    return 0 if len(passed) == len(cases) else 1


if __name__ == '__main__':
    raise SystemExit(main())
