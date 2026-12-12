"""Run the pinned Doc IR example contracts with installed Oros package selections."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

from installed_probe import InstalledProbe, invoke, migrate, migrate_json_code


NATIVE_DEPENDENCIES = {
    'native': ('native_primitives', 'native_accel'),
    'native_accel': ('native_primitives',),
    'yyjson': ('native_primitives',),
}


def writer_bytes(key, example, profile):
    """Bridge the approved Y04 writer signature without changing copy/flush assertions."""
    if not key.startswith('yjson.YJsonMemoryOutputStream.'):
        return example, profile
    code, count = re.subn(r'(?m)^([ \t]*output\.write)\((.+)\)$', r'\1(ByteView(\2))', example['code'])
    if not count:
        return example, profile
    return {**example, 'code': code}, {**profile, 'imports': [*profile['imports'], 'oros.bytes.ByteView']}


def execute(work):
    project, example, source, marker, check = work
    built = invoke(project, 'build', ('cjpm', 'build', '-j1'), deadline=45)
    diagnostics = (built.stdout + built.stderr).decode(errors='replace')
    if example['mode'] == 'must-fail':
        first = source[:source.index(migrate_json_code(example['code']))].count('\n') + 1
        last = first + example['code'].count('\n')
        numbers = map(int, re.findall(r'main\.cj:(\d+)(?::\d+)?', diagnostics))
        ok = (built.returncode != 0 and any(first <= line <= last for line in numbers)
              and (not example['error'] or example['error'] in diagnostics))
        return bool(ok), 'expected source rejection' if ok else 'negative did not reject with its source diagnostic'
    if built.returncode:
        return False, f'compile exit={built.returncode}'
    if example['mode'] == 'must-pass':
        return True, 'compiled successfully'
    binary = project[0] / 'target/release/bin/main'
    observed = invoke(project, 'run', (binary,), deadline=10)
    text = subprocess.CompletedProcess(observed.args, observed.returncode, observed.stdout.decode(), observed.stderr.decode())
    return check(text, example, marker)


def replay(case):
    try:
        passed, detail = execute(case[1])
    except subprocess.TimeoutExpired:
        passed, detail = False, 'timeout'
    return {**case[0], 'status': 'pass' if passed else 'fail', 'result': detail}


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    for name in ('runtime', 'doc_ir', 'combined', 'install', 'work'):
        cli.add_argument(name, type=Path)
    cli.add_argument('--jobs', type=int, choices=range(1, 9), default=4)
    cli.add_argument('--declaration-prefix', default='')
    args = cli.parse_args()
    sys.path.insert(0, str(args.runtime.resolve() / 'scripts'))
    import run_api_doc_examples as upstream
    contract = args.runtime / 'release/api-documentation-required.json'
    scopes = json.loads(contract.read_bytes())['declarations']
    doc_bytes = args.doc_ir.read_bytes()
    document = json.loads(doc_bytes)
    if document.get('schemaVersion') != 'cjdoc.doc-ir/18':
        raise ValueError('expected upstream cjdoc Doc IR v18')
    profiles = {section['profile'] for section in scopes.values() if section.get('category') == 'application'}
    seen = set()
    cases = []
    contexts = {name: upstream.load_profile(name, args.runtime) for name in profiles}
    installed = InstalledProbe(args.combined, args.install, args.work)
    for declaration in upstream.visible_declarations(document):
        key = upstream.declaration_key(declaration)
        section = scopes.get(key, {})
        if section.get('category') != 'application':
            continue
        if key in seen:
            raise ValueError(f'duplicate declaration {key}')
        seen.add(key)
        if not key.startswith(args.declaration_prefix):
            continue
        name = section['profile']
        profile, prelude = contexts[name]
        selected = tuple(dependency.removeprefix('yjson_') for dependency in profile['dependencies'] if dependency != 'yjson')
        modules = tuple(dict.fromkeys((*selected, *(dep for module in selected for dep in NATIVE_DEPENDENCIES.get(module, ())))))
        if 'linux' not in profile['platforms']:
            raise ValueError(f'{name}: this qualification runner targets Linux')
        for index, tag in enumerate(upstream.example_tags(declaration)):
            example, example_profile = writer_bytes(key, upstream.extract_example(tag), profile)
            identity = hashlib.sha256(f'{key}:{index}'.encode()).hexdigest()
            package = 'qualification_doc_' + identity[:20]
            marker = 'YJSON_DOC_' + identity[:24]
            raw = upstream.consumer_source(example_profile, prelude, example['code'], marker)
            source = migrate(raw, package)
            options = ' '.join([profile.get('compileOption', '-O2'), *example['flags']])
            project = installed.project(package, {'main.cj': source}, modules, compile_option=options)
            record = {'profile': name, 'declaration': key, 'index': index, 'id': identity,
                      'mode': example['mode'], 'package': package, 'source_sha256': hashlib.sha256(source.encode()).hexdigest(),
                      'snippet_sha256': example['sha256'], 'expected_stdout': example['expected']}
            cases.append((record, (project, example, source, marker, upstream.check_run_result)))
    expected = {key for key, entry in scopes.items() if entry.get('category') == 'application'}
    if seen != expected:
        raise ValueError(f'{len(expected - seen)} pinned application declarations missing from Doc IR')
    if not cases or not args.declaration_prefix and {record['profile'] for record, _ in cases} != profiles:
        raise ValueError('at least one pinned profile has no observable examples')
    counts = Counter()
    with (installed.work / 'doc-cases.ndjson').open('x') as log, ThreadPoolExecutor(max_workers=args.jobs) as pool:
        for result in pool.map(replay, cases):
            print(json.dumps(result, ensure_ascii=False), file=log, flush=True)
            counts[result['profile'], result['status']] += 1
    digest = lambda data: hashlib.sha256(data).hexdigest()
    summary = {'doc_ir_sha256': digest(doc_bytes), 'contract_sha256': digest(contract.read_bytes()),
               'declaration_prefix': args.declaration_prefix,
               'profiles': {name: {state: counts[name, state] for state in ('pass', 'fail')}
                            for name in sorted({row['profile'] for row, _ in cases})}}
    (installed.work / 'doc-profiles.json').write_text(json.dumps(summary, indent=2) + '\n')
    for name, group in summary['profiles'].items():
        print(f"{name}: pass={group['pass']} fail={group['fail']}")
    return 1 if any(group['fail'] for group in summary['profiles'].values()) else 0


if __name__ == '__main__':
    raise SystemExit(main())
