#!/usr/bin/env python3
"""Verify the Oros intake against the two pinned Git checkouts (no build)."""

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import tarfile
import re
import stat
import subprocess
import tomllib

ROOT = Path(__file__).resolve().parent.parent
LEDGERS = ROOT / 'docs/oros'
PINS = {
    'R': ('lIlIIlIll/yjson', '419990fa8978f45ae2537c06b598bccb61e960e0',
          'e5bc61c81b45633e7cc65ecec11e0743c954645b'),
    'M': ('lIlIIlIll/yjson_macros', '78c7e32bc70fcf5975e7b8f704c669e655bb2e4b',
          'ead852e3121d20da4a497dda37bc60bbd3a33d17'),
}
GITLINK = 'packages/yjson_macros'
MACRO_URL = 'https://github.com/lIlIIlIll/yjson_macros.git'
PHASE = re.compile(r'Y0[1-8]')
SHA256 = re.compile(r'[a-f0-9]{64}')
CASE = re.compile(r'(?m)^[ \t]*@(TestCase|Test)(?!\w)[ \t\r\n]+(?:public\s+)?func\s+(\w+)')
C_CASE = re.compile(r'(?m)^(?:static void (test_\w+)|int (main|LLVMFuzzerTestOneInput))\(')
MACRO = re.compile(r'(?m)^public macro [^\n{]+')
CORPORA = {
    'json-schema': ('JSON-Schema-Test-Suite', 'b01af8c8d50244a2eb4dd3e01073e24823aa8691',
                    '76915a25b6333f77cc37f2a9ff714f8feb9435b588ed2a7e48f6236257afa6d7'),
    'jsonpath': ('jsonpath-compliance-test-suite', '7be7c1fc28057c91e8eefaf197060fba7ed43acd',
                 'e4dd491e865f756b4e060d338217d329c1423e7e40a6987bf803b88c230f57e5'),
    'json-patch': ('json-patch-tests', '2a928f9044aad35c74e2788d498bcf2c6b91adea',
                   '4b7d9e50bcd6be33d8c36818084c572b3e641f38608ba88522159a0a9fd700c4'),
}
RETAINED = {
    ('R', 'LICENSE'): 'third_party/yjson/LICENSE',
    ('R', 'THIRD_PARTY_NOTICES.md'): 'third_party/yjson/THIRD_PARTY_NOTICES.md',
    ('M', 'LICENSE'): 'third_party/yjson_macros/LICENSE',
}
YYJSON_VENDOR = 'native/vendor/yyjson/'
YYJSON_C_SHA = 'ac2e9bbb2e2d9149d90878d40506a1d624fa0b33c979a11b61075c54782c6d6a'
UPSTREAM_TEST = '@upstream'
TEST_INPUT_KINDS = frozenset(('regression', 'compile-negative', 'consumer', 'external-consumer',
                             'native-test', 'fuzz', 'benchmark', 'benchmark-input'))
EXCEPTION_BENCHMARKS = frozenset('packages/benchmarks/src/bench_' + name + '.cj' for name in (
    'fastjson2_compare', 'json_comprehensive', 'stdx_compare', 'stream_protocol',
))
EXCEPTION_LICENSE = 'Apache-2.0 WITH Cangjie-Runtime-Library-exception'
MACRO_TESTS = frozenset(('src/example_support_test.cj', 'src/json_bulk_path_test.cj'))
# Cross-file fixtures found in example_support_test.cj and the pinned macro
# test files. Match references in each case, not just direct macro imports.
GENERATED_MODELS = re.compile(
    r'\b(?:(?:Address|Person|ProfileRecord|ProfileBundle|AddressBatch|UInt64Envelope|ZeroPreferred|TemporalStats|'
    r'ScalarScratchDefaults|AliasRecord|CompactDepthLeaf|CompactDepthParent)(?:Json)?|'
    r'sample(?:AddressBatch|Person|LargeProfileRecords|DeepNestedProfiles|NestedProfiles|'
    r'Profile\w*|TemporalStats|UInt64Envelope)|'
    r'(?:assert|make)ProfileRecord|assert(?:ProfileBundle|UInt64Envelope)|'
    r'findProfilesByGroup|profileRecordOptionJson|nestedProfilesJson)\b'
)
RELEASE_CHECK = 'scripts/release_consumer_checks.py'
RELEASE_CONSUMERS = {
    'core': 'typed/DOM scalar results, compact view access and invalid input refusal without macro or native',
    'macro': 'generated Person fields and nested integer arrays round-trip in memory and borrowed streams',
    'algorithms': 'Path selects id, Patch replaces it and Schema accepts the required users field',
    'schema_formats': 'installed format registry validates international hostname under assertion mode',
    'native': 'explicit custom backend, managed/native lifetime, semantic parity, exact write options and limits',
    'yyjson': 'explicit yyjson document, typed stream, Pure semantic parity and malformed input refusal',
}
FORMAT_PLUGINS = frozenset(('hostname', 'idn-hostname', 'idn-email', 'uri', 'uri-reference',
                            'iri', 'iri-reference', 'uri-template'))
KINDS = frozenset('license source-pin reference-only release-reference upstream-contract historical-only '
                  'qualification-tool core macro optional-input native-input vendor vendored-review regression '
                  'compile-negative consumer external-consumer native-test fuzz benchmark benchmark-input'.split())
DISPOSITIONS = frozenset('port equivalent retain replace-official test-only no-distribution'.split())
LICENSES = frozenset(('Apache-2.0:R', 'Apache-2.0:M', 'MIT:yyjson',
                      'Apache-2.0 WITH Cangjie-Runtime-Library-exception', 'review-before-use', 'gitlink'))
SOURCE_COLS = ('repo', 'commit', 'path', 'mode', 'sha256', 'license', 'phase', 'kind', 'disposition', 'target', 'reason')
API_COLS = ('module', 'repo', 'path', 'owner', 'declaration', 'phase', 'disposition', 'target', 'reason')
ASSERTION_COLS = ('repo', 'path', 'case', 'kind', 'phase', 'upstream_assertion', 'oros_target', 'log', 'sha256', 'status')
OROS_COLS = ('id', 'contract', 'disposition', 'phase', 'assertion', 'oros_target', 'log', 'sha256', 'status')
OROS_AUDIT = 'audit/initial-data-obligations.tsv'
OROS_NEW = frozenset((
    'TERM-JSON', 'Y03-NUM-EXACT', 'Y03-NUM-CONVERT', 'Y03-NUM-COMPARE', 'Y03-NUM-BUDGET',
    'Y03-CONFIG-NUMBER', 'Y03-TOML-NUMBER', 'Y03-CSV-TEXT', 'Y03-RECEIPT-EXACT',
    'Y03-MAP-PEEK', 'Y04-LIMIT-PRECEDENCE', 'Y04-TYPED-NO-FLUSH', 'Y04-INPUT-BOUND',
))
SUPERSEDED = frozenset(('JSON-INTEGER-OVERFLOW', 'JSON-NONINTEGER-REJECTION'))
COMBINED_OBLIGATION = 'JSON-STREAM-COMBINED-RELOCATED'
COMBINED_EVENT = 'PASS combined-json-stream'
COMBINED_TARGET = f'scripts/validate_packaging.sh#{COMBINED_EVENT}'
COMBINED_RECEIPT = 'evidence/yjson/yjson-dom-prefix-combined/results.tsv'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def git(root, *args):
    env = dict(os.environ, GIT_OPTIONAL_LOCKS='0')
    env.pop('GIT_INDEX_FILE', None)
    return subprocess.check_output(('git', '-C', root, *args), env=env)


def checkout(root, key):
    repo, commit, tree = PINS[key]
    require(git(root, 'rev-parse', '--show-toplevel').decode().strip() == str(root), f'{repo}: not a checkout root')
    require(git(root, 'rev-parse', 'HEAD').decode().strip() == commit, f'{repo}: wrong HEAD')
    require(git(root, 'rev-parse', 'HEAD^{tree}').decode().strip() == tree, f'{repo}: wrong tree')
    entries = {}
    for row in git(root, 'ls-tree', '-rz', 'HEAD').split(b'\0')[:-1]:
        meta, path = row.split(b'\t', 1)
        mode, kind, oid = meta.decode().split()
        name = path.decode()
        if kind == 'commit':
            require(key == 'R' and (name, mode, oid) == (GITLINK, '160000', PINS['M'][1]), 'wrong macro gitlink')
            entries[name] = (mode, '-', oid)
            continue
        file = checked_path(root, name)
        info = file.stat()
        found_mode = '100755' if info.st_mode & stat.S_IXUSR else '100644'
        require(kind == 'blob' and stat.S_ISREG(info.st_mode) and found_mode == mode, f'{repo}: wrong mode {name}')
        data = file.read_bytes()
        blob = hashlib.sha1(f'blob {len(data)}\0'.encode() + data).hexdigest()
        require(blob == oid, f'{repo}: checkout differs at {name}')
        entries[name] = (mode, digest(data), oid)
    return entries


LEGACY_PREFIXES = (
    ('json/', 'src/json/'),
    ('core/', 'src/core/'),
    ('linux/', 'src/platforms/linux/'),
    ('consumer/', 'tests/consumer/'),
)


def live_name(name):
    for old, new in LEGACY_PREFIXES:
        if name.startswith(old):
            return new + name.removeprefix(old)
    return name


def checked_path(root, name):
    path = PurePosixPath(name)
    require(path.parts and path.as_posix() == name and not path.is_absolute() and '..' not in path.parts,
            f'unsafe relative path: {name}')
    current = root
    for part in path.parts:
        current /= part
        require(not current.is_symlink(), f'symlink in path: {name}')
    return current


def pairing(root, entries):
    require(entries['R'][GITLINK] == ('160000', '-', PINS['M'][1]), 'missing macro gitlink')
    module = git(root, 'config', '--file', '.gitmodules', '--get-regexp', r'^submodule\..*\.(path|url)$').decode()
    require(module.splitlines() == [f'submodule.{GITLINK}.path {GITLINK}', f'submodule.{GITLINK}.url {MACRO_URL}'],
            'wrong .gitmodules pairing')
    config = tomllib.loads((root / 'cjpm.toml').read_text())
    lock = tomllib.loads((root / 'cjpm.lock').read_text())
    pair = {'git': MACRO_URL, 'commitId': PINS['M'][1]}
    graph = tomllib.loads((root / 'release/release-graph.toml').read_text())
    packages = {row['name']: row for row in graph['packages']}
    require(config['package']['version'] == graph['release_version'] == '0.2.0'
            and not config['dependencies'] and config['test-dependencies'] == {'yjson_macros': pair}
            and lock['requires']['yjson_macros'] == pair and not packages['yjson']['dependencies']
            and packages['yjson']['test_dependencies'] == ['yjson_macros']
            and packages['yjson_macros']['source_root'] == f'{GITLINK}/src', 'wrong manifest/lock/graph pairing')


def ledger(name, fields):
    with (LEDGERS / f'yjson-{name}.tsv').open(encoding='utf-8', newline='') as stream:
        reader = csv.reader(stream, delimiter='\t', quoting=csv.QUOTE_NONE)
        require(next(reader, []) == list(fields), f'{name}: wrong header')
        for values in reader:
            require(len(values) == len(fields) and all(values), f'{name}: invalid row {reader.line_num}')
            yield dict(zip(fields, values))


def distinct(rows, columns):
    result = {}
    for row in rows:
        key = tuple(row[field] for field in columns)
        require(key not in result, f'duplicate ledger key: {key}')
        result[key] = row
    return result


def verify_sources(entries):
    rows = distinct(ledger('sources', SOURCE_COLS), ('repo', 'path'))
    expected = {(key, name) for key, listing in entries.items() for name in listing}
    same_keys(rows, expected, 'source')
    for (key, name), row in rows.items():
        mode, sha, _ = entries[key][name]
        require((row['commit'], row['mode'], row['sha256']) == (PINS[key][1], mode, sha), f'{key}:{name}: wrong source identity')
        if (key, name) in RETAINED:
            require((row['license'], row['disposition'], row['target']) ==
                    (f'Apache-2.0:{key}', 'retain', RETAINED[key, name]), f'{key}:{name}: retained notice is mandatory')
        if key == 'R' and name in EXCEPTION_BENCHMARKS:
            require(row['license'] == EXCEPTION_LICENSE, f'{key}:{name}: benchmark exception notice changed')
        vendor = key == 'R' and name.startswith(YYJSON_VENDOR)
        if vendor:
            member = name.removeprefix(YYJSON_VENDOR)
            policy = 'replace-official' if member == 'yyjson.c' else 'retain'
            require((row['license'], row['disposition'], row['target']) ==
                    ('MIT:yyjson', policy, f'third_party/yyjson/{member}'),
                    f'{key}:{name}: wrong vendor mapping')
        require(PHASE.fullmatch(row['phase']) and row['license'] in LICENSES and row['kind'] in KINDS
                and row['disposition'] in DISPOSITIONS, f'{key}:{name}: unknown source mapping')
        disposition, target = row['disposition'], row['target']
        require((target == '-') == (disposition == 'no-distribution'),
                f'{key}:{name}: missing or contradictory source target')
        if target == UPSTREAM_TEST:
            require(disposition == 'test-only' and row['kind'] in TEST_INPUT_KINDS,
                    f'{key}:{name}: upstream target must be a test input')
        elif target != '-':
            destination = checked_path(ROOT, live_name(target))
            require(destination.is_file(), f'{key}:{name}: source target does not exist: {target}')
            if disposition == 'retain':
                require(digest(destination.read_bytes()) == sha, f'{key}:{name}: retained bytes differ')
            elif disposition == 'replace-official':
                require(vendor and member == 'yyjson.c', f'{key}:{name}: unexpected replacement')
                require(digest(destination.read_bytes()) == YYJSON_C_SHA,
                        f'{key}:{name}: official replacement bytes differ')
        if row['license'] in ('review-before-use', EXCEPTION_LICENSE):
            require(row['disposition'] in ('no-distribution', 'test-only'), f'{key}:{name}: unresolved distribution license')
    return rows


def same_keys(actual, expected, label):
    missing = set(expected) - actual.keys()
    extra = actual.keys() - set(expected)
    require(not missing and not extra, f'{label}: missing {sorted(missing)[:3]}, extra {sorted(extra)[:3]}')


def snapshot(root):
    for line in (root / 'release/public-api-snapshot.txt').read_text().splitlines():
        if line and not line.startswith('#'):
            package, raw_path, owner, declaration = line.split('|', 3)
            prefix = f'{GITLINK}/'
            key = 'M' if raw_path.startswith(prefix) else 'R'
            yield package, key, raw_path.removeprefix(prefix), owner, declaration


def verify_api(roots, sources):
    columns = API_COLS[:5]
    checked_in = list(snapshot(roots['R']))
    require(len(set(checked_in)) == len(checked_in) == 1128, 'invalid API snapshot size')
    rows = distinct(ledger('api', API_COLS), columns)
    same_keys(rows, checked_in, 'API')
    macro_declarations = {(name, m.group().strip()) for key, name in sources if key == 'M' and name.startswith('src/')
                          for m in MACRO.finditer((roots[key] / name).read_text())}
    require(macro_declarations == {(name, decl) for _, key, name, _, decl in rows if key == 'M'}, 'macro declarations differ')
    target_text = {}
    for (package, key, name, _, decl), row in rows.items():
        require((key, name) in sources and PHASE.fullmatch(row['phase']) and row['disposition'] in ('port', 'equivalent', 'internal'),
                f'{key}:{name}: unknown API mapping')
        target, sep, symbol = row['target'].partition('#')
        require(sep and symbol, f'{key}:{name}: API row must target a path and symbol')
        destination = checked_path(ROOT, live_name(target))
        require(destination.is_file(), f'{key}:{name}: API target does not exist: {target}')
        if target not in target_text:
            target_text[target] = destination.read_text()
        member = symbol.rsplit('.', 1)[-1]
        pattern = r'\[\]' if member == '[]' else rf'\b{re.escape(member)}\b'
        require(re.search(pattern, target_text[target]), f'{key}:{name}: API target name not found: {symbol}')
        if package == 'c-abi':
            require(row['phase'] == 'Y07' and symbol.startswith('ol_') and decl.endswith(';'), f'{name}: invalid C ABI target')
            require(re.search(rf'\b{re.escape(symbol)}\s*\(', target_text[target]),
                    f'{name}: C ABI target declaration not found: {symbol}')
    return rows


def line_at(text, offset):
    return text.count('\n', 0, offset) + 1


def source_cases(roots, sources):
    for (key, name), row in sources.items():
        kind = row['kind']
        if name.endswith('_test.cj'):
            data = (roots[key] / name).read_text()
            methods = list(CASE.finditer(data))
            for index, match in enumerate(methods):
                annotation, symbol = match.groups()
                line = line_at(data, match.start())
                phase = row['phase']
                if key == 'R' and name.startswith('src/'):
                    end = methods[index + 1].start() if index + 1 < len(methods) else len(data)
                    if name in MACRO_TESTS or GENERATED_MODELS.search(data[match.end():end]):
                        phase = 'Y05'
                yield key, name, f'{symbol}@{line}', annotation, f'{name}:{line}#{symbol}', phase
        if ((kind == 'compile-negative' and name.endswith('.cj')) or name == 'tests/compile_fail/removed_json_value.cj'):
            data = (roots[key] / name).read_text()
            found = re.findall(r'(?m)^// expect-diagnostic: (.+)$', data)
            if key == 'M':
                found = ['JsonValue undeclared/undefined/not defined/found/imported']
            require(found, f'{key}:{name}: missing diagnostic')
            yield key, name, 'reject', 'compile-negative', '; '.join(found), row['phase']
        if kind in ('native-test', 'fuzz'):
            data = (roots[key] / name).read_text()
            for match in C_CASE.finditer(data):
                symbol = match.group(1) or match.group(2)
                yield key, name, symbol, kind, f'{name}:{line_at(data, match.start())}#{symbol}', row['phase']
        if kind in ('benchmark', 'benchmark-input', 'consumer', 'external-consumer', 'regression') and (
                name.endswith(('.py', '.sh', '.java', '.c', '.cpp', '.go', '.rs', 'profile.json')) or
                (name.endswith('.cj') and not name.endswith('_test.cj') and not name.endswith('/prelude.cj'))):
            if not name.endswith(('/build.cj', '/fixtures.cj', '/bench_fixtures.cj')):
                if (key, name) == ('R', 'benchmarks/cjfast_json/run.sh'):
                    outcome = 'pinned launcher prepares the clean benchmark sources and stdx links; no timing'
                elif kind.startswith('benchmark'):
                    outcome = 'equal fixed work and verified checksum before timing'
                elif name.endswith('profile.json'):
                    outcome = 'each selected snippet compiles and its expected output matches'
                else:
                    outcome = 'independent consumer observes its declared result'
                yield key, name, '-', 'qualification-input', f'{name}:entry; {outcome}', row['phase']
        if key == 'R' and name == RELEASE_CHECK:
            fixture_names = re.findall(r'\brun_fixture\("([^"]+)"', (roots[key] / name).read_text())
            require(set(fixture_names) == RELEASE_CONSUMERS.keys() and len(fixture_names) == len(RELEASE_CONSUMERS),
                    'release-consumer entry points differ')
            for fixture in fixture_names:
                yield key, name, fixture, 'release-consumer', RELEASE_CONSUMERS[fixture], 'Y08'


def corpus_phase(suite, path):
    if suite == 'json-schema' and '/optional/format/' in path and PurePosixPath(path).stem in FORMAT_PLUGINS:
        return 'Y07'
    return 'Y06'


def corpus_cases(cache):
    for suite, (repo, commit, sha) in CORPORA.items():
        archive = cache / f'{repo}-{commit}.tar.gz'
        require(digest(archive.read_bytes()) == sha, f'{suite}: wrong archive digest')
        prefix = f'{repo}-{commit}/'
        with tarfile.open(archive, 'r:gz') as bundle:
            files = {member.name.removeprefix(prefix): member for member in bundle
                     if member.isfile() and member.name.startswith(prefix)}

            def load(name):
                with bundle.extractfile(files[name]) as stream:
                    return json.load(stream)

            if suite == 'json-schema':
                subtree = 'tests/draft2020-12/'
                for path in sorted(files):
                    if not path.startswith(subtree) or not path.endswith('.json'):
                        continue
                    relative = path.removeprefix(subtree)
                    optional = relative.startswith('optional/')
                    if '/' in relative and not optional or PurePosixPath(path).name in (
                            'cross-draft.json', 'dependencies-compatibility.json'):
                        continue
                    for group, data in enumerate(load(path)):
                        for index, case in enumerate(data['tests']):
                            yield suite, path, f'{group}:{index}', 'schema-optional' if optional else 'schema', \
                                f'valid={str(case["valid"]).lower()}'
            elif suite == 'jsonpath':
                for index, case in enumerate(load('cts.json')['tests']):
                    outcomes = [key for key in ('result', 'results', 'result_paths', 'results_paths', 'invalid_selector')
                                if key in case]
                    require(outcomes, f'{suite}: no expectation at {index}')
                    yield suite, 'cts.json', str(index), 'path', f'compare {", ".join(outcomes)} with case'
            else:
                for path in ('tests.json', 'spec_tests.json'):
                    for index, case in enumerate(load(path)):
                        if not case.get('disabled', False):
                            yield suite, path, str(index), 'patch', (
                                'reject patch' if 'error' in case else 'compare result with expected document')


def verify_assertions(roots, sources, cache):
    rows = distinct(ledger('assertions', ASSERTION_COLS), ('repo', 'path', 'case'))
    external = {key: row for key, row in rows.items() if key[0] in CORPORA}
    ordinary = {key: row for key, row in rows.items() if key[0] not in CORPORA}
    expected = {(key, name, case): (kind, assertion, phase)
                for key, name, case, kind, assertion, phase in source_cases(roots, sources)}
    same_keys(ordinary, expected, 'source assertion')
    for key, (kind, assertion, phase) in expected.items():
        row = ordinary[key]
        require((row['kind'], row['upstream_assertion'], row['phase']) == (kind, assertion, phase),
                f'{key}: assertion identity differs')
        if key[0] == 'R' and kind in ('Test', 'TestCase') and phase == 'Y05':
            require(row['oros_target'].startswith(('json/json_macros/', 'json/json_qualification/',
                                                  'examples/json_codec/', 'examples/json_macro/')),
                    f'{key}: generated case must be in an independent macro consumer')
    # Case rows are verified against the pinned archives separately, not by executing an upstream runner.
    counts = {name: 0 for name in ('schema', 'schema-optional', 'path', 'patch')}
    for (suite, path, _), row in external.items():
        require(row['kind'] in counts and row['phase'] == corpus_phase(suite, path), 'unknown standard vector or wrong format selection')
        counts[row['kind']] += 1
    require(list(counts.values()) == [1299, 964, 703, 108], f'wrong standard case counts: {counts}')
    # Sorted TSV identity fields derived from the three digest-verified archives.
    corpus_index = hashlib.sha256()
    for key, row in sorted(external.items()):
        identity = (*key, row['kind'], row['upstream_assertion'], row['phase'])
        corpus_index.update(('\t'.join(identity) + '\n').encode())
    require(corpus_index.hexdigest() == '53981f09b60c6105f90a704792a26b5146df5537eda7f3b26139814f71bbfb55',
            'standard vector identity differs from the pinned archives')
    if cache is not None:
        expected_cases = {(suite, path, case): (kind, assertion) for suite, path, case, kind, assertion
                          in corpus_cases(cache)}
        same_keys(external, expected_cases, 'standard vector')
        for key, expected_case in expected_cases.items():
            row = external[key]
            require((row['kind'], row['upstream_assertion']) == expected_case, f'{key}: standard expectation differs')
    verify_results(rows)
    return rows


def verify_oros():
    with (LEDGERS / OROS_AUDIT).open(encoding='utf-8', newline='') as stream:
        history = {row['id'] for row in csv.DictReader(stream, delimiter='\t', quoting=csv.QUOTE_NONE)
                   if row['id'].startswith(('JSON-', 'SER-'))}
    rows = distinct(ledger('oros-obligations', OROS_COLS), ('id',))
    same_keys(rows, {(name,) for name in history | OROS_NEW}, 'Oros obligation')
    evidence_rows = {}
    for (name,), row in rows.items():
        historical = name in history
        disposition = 'replace' if name in SUPERSEDED or name == 'SER-VALUE-VARIANTS' else (
            'retain' if historical or name == 'TERM-JSON' else 'new')
        require(row['disposition'] == disposition and PHASE.fullmatch(row['phase']), f'{name}: wrong obligation mapping')
        require(not historical or row['contract'] == f'{OROS_AUDIT}#{name}', f'{name}: lost historical reference')
        if name == COMBINED_OBLIGATION:
            verify_combined_result(row)
        else:
            evidence_rows['Oros', row['contract'], name] = row
    verify_results(evidence_rows)
    return rows


def verify_combined_result(row):
    name = COMBINED_OBLIGATION
    require((row['status'], row['oros_target'], row['log']) == ('pass', COMBINED_TARGET, COMBINED_RECEIPT),
            f'{name}: expected the branch combined gate event and receipt')
    receipt = checked_path(ROOT, COMBINED_RECEIPT)
    require(digest(receipt.read_bytes()) == row['sha256'], f'{name}: receipt digest differs')
    lines = receipt.read_text().splitlines()
    require(lines and lines[0] == 'scope\tvalue', f'{name}: invalid receipt header')
    fields = dict(line.split('\t', 1) for line in lines[1:])
    expected = {'sources-sha256', 'events-sha256', 'packaged-liboros-sha256',
                'loaded-liboros-sha256', 'consumer-sha256', 'sdk', 'platform'}
    require(len(lines) == len(expected) + 1 and fields.keys() == expected, f'{name}: invalid receipt fields')
    require(all(SHA256.fullmatch(fields[k]) for k in expected - {'sdk', 'platform'}),
            f'{name}: invalid artifact or evidence digest')
    require((fields['sdk'], fields['platform']) == ('1.3.0-alpha.20261126001016', 'Linux x86_64 GNU'),
            f'{name}: wrong SDK or platform')
    require(fields['loaded-liboros-sha256'] == fields['packaged-liboros-sha256'],
            f'{name}: relocated consumer did not load the packaged library')
    sources = checked_path(receipt.parent, 'sources.sha256').read_bytes()
    events = checked_path(receipt.parent, 'events.log').read_bytes()
    require(digest(sources) == fields['sources-sha256'] and digest(events) == fields['events-sha256'],
            f'{name}: source or event evidence digest differs')
    require(events.splitlines() == [COMBINED_EVENT.encode(), b'PASS json-stream'],
            f'{name}: missing exact packaging or relocated consumer event')
    inputs = {'scripts/validate_packaging.sh', 'scripts/release_inputs.py', 'scripts/release_gate.sh', 'core/cjpm.toml',
              'examples/json_stream/cjpm.toml'}
    inputs.update(path.relative_to(ROOT / 'src').as_posix() for path in (ROOT / 'src/core/src').rglob('*.cj')
                  if not path.is_relative_to(ROOT / 'src/core/src/testing'))
    inputs.update(path.relative_to(ROOT).as_posix()
                  for path in (ROOT / 'examples/json_stream/src').glob('*.cj'))
    manifest = [f'{digest(checked_path(ROOT, live_name(path)).read_bytes())}  {path}' for path in sorted(inputs)]
    require(sources.decode().splitlines() == manifest, f'{name}: wrong run source snapshot')


def verify_results(rows):
    cached_logs = {}
    cached_sources = {}
    for key, row in rows.items():
        state, target, log, sha = (row[field] for field in ('status', 'oros_target', 'log', 'sha256'))
        require(state in ('not-run', 'pass', 'fail', 'n/a'), f'{key}: unknown assertion status')
        target_file, sep, event = target.partition('#')
        require(sep and event, f'{key}: assertion target has no exact event')
        file = checked_path(ROOT, live_name(target_file))
        if state in ('not-run', 'n/a'):
            require((log, sha) == ('-', '-'), f'{key}: unexecuted assertion has a receipt')
            require(state != 'n/a' or event.startswith('excluded:') and bool(event.removeprefix('excluded:')),
                    f'{key}: unexplained exclusion')
            continue
        require(file.is_file() and SHA256.fullmatch(sha) and log.startswith('evidence/yjson/yjson-'),
                f'{key}: missing implementation or yjson run evidence')
        log_path = checked_path(ROOT, log)
        parts = log_path.relative_to(ROOT).parts
        require(len(parts) >= 4, f'{key}: missing run directory')
        run_root = ROOT.joinpath(*parts[:3])
        if run_root not in cached_sources:
            source_manifest = checked_path(run_root, 'sources.sha256').read_bytes()
            cached_sources[run_root] = digest(source_manifest), set(source_manifest.decode().splitlines())
        source_sha, inputs = cached_sources[run_root]
        require(f'{digest(file.read_bytes())}  {target_file}' in inputs, f'{key}: wrong run source snapshot')
        if log not in cached_logs:
            require(log_path != run_root / 'sources.sha256', f'{key}: source manifest is not a result log')
            data = log_path.read_bytes()
            cached_logs[log] = digest(data), set(data.decode().splitlines())
        observed_sha, lines = cached_logs[log]
        record = json.dumps([state, *key, target, source_sha], ensure_ascii=False, separators=(',', ':'))
        require(sha == observed_sha and record in lines, f'{key}: no source-bound Oros result')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runtime', type=Path)
    parser.add_argument('macros', type=Path)
    parser.add_argument('--corpora', type=Path, help='verify the per-case mapping against all three cached archives')
    args = parser.parse_args()
    roots = {'R': args.runtime.resolve(), 'M': args.macros.resolve()}
    try:
        entries = {key: checkout(root, key) for key, root in roots.items()}
        pairing(roots['R'], entries)
        sources = verify_sources(entries)
        api = verify_api(roots, sources)
        assertions = verify_assertions(roots, sources, args.corpora)
        oros = verify_oros()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f'Cannot verify yjson intake: {error}\n')
    print(f'PASS yjson intake: {len(sources) - 1} files + macro gitlink, {len(api)} API rows, '
          f'{len(assertions)} assertion inputs, {len(oros)} Oros obligations')


if __name__ == '__main__':
    main()
