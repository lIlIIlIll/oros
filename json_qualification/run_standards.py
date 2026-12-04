"""Run exact Oros assertions on the admitted offline JSON standards suites."""
import argparse
from collections import Counter
import csv
import json
from pathlib import Path
import subprocess
import sys
import tarfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from verify_yjson_intake import CORPORA, corpus_phase, digest


class RawNumber(str):
    """Retain the corpus number lexeme, even when a host float cannot represent it."""


def encode(value):
    if isinstance(value, RawNumber):
        return value
    if isinstance(value, dict):
        return '{' + ','.join(f'{encode(k)}:{encode(v)}' for k, v in value.items()) + '}'
    if isinstance(value, list):
        return '[' + ','.join(map(encode, value)) + ']'
    return json.dumps(value, ensure_ascii=True, allow_nan=False)


def admitted_suite(cache, suite):
    name, commit, sha = CORPORA[suite]
    prefix = f'{name}-{commit}'
    path = cache / f'{prefix}.tar.gz'
    if digest(path.read_bytes()) != sha:
        raise ValueError(f'{suite}: SHA-256 does not match the admitted archive')
    with tarfile.open(path, 'r:gz') as archive:
        members = [m for m in archive.getmembers() if m.isfile() and m.name.endswith('.json')]
        if len({m.name for m in members}) != len(members) or any(not m.name.startswith(prefix + '/') for m in members):
            raise ValueError(f'{suite}: duplicate or unexpected archive member')
        return {m.name[len(prefix) + 1:]: json.load(archive.extractfile(m), parse_int=RawNumber, parse_float=RawNumber)
                for m in members if m.name != f'{prefix}/package.json'}


def manifests(cache):
    schema = admitted_suite(cache, 'json-schema')
    remotes = {f'http://localhost:1234/{name.removeprefix("remotes/")}': data
               for name, data in schema.items() if name.startswith('remotes/')}
    pure = {'schema': {'files': [], 'remotes': remotes}, 'jsonpath': [], 'jsonpatch': []}
    formats = {'schema': {'files': [], 'remotes': remotes}, 'jsonpath': [], 'jsonpatch': []}
    cases = {'pure': {}, 'formats': {}}
    counts = Counter()
    prefix = 'tests/draft2020-12/'
    for name, data in sorted(schema.items()):
        if not name.startswith(prefix):
            continue
        relative = name.removeprefix(prefix)
        optional = relative.startswith('optional/')
        if ('/' in relative and not optional or Path(name).name in
                {'cross-draft.json', 'dependencies-compatibility.json'}):
            continue
        lane = 'formats' if corpus_phase('json-schema', name) == 'Y07' else 'pure'
        assertion = relative.startswith('optional/format/') or relative == 'optional/format-assertion.json'
        (formats if lane == 'formats' else pure)['schema']['files'].append(
            {'source': name, 'groups': data, 'format_assertion': assertion})
        for group_index, group in enumerate(data):
            for case_index, _ in enumerate(group['tests']):
                counts['optional' if optional else 'required'] += 1
                cases[lane]['json-schema', name, f'{group_index}:{case_index}'] = None
    pure['jsonpath'] = admitted_suite(cache, 'jsonpath')['cts.json']['tests']
    for index, _ in enumerate(pure['jsonpath']):
        cases['pure']['jsonpath', 'cts.json', str(index)] = None
        counts['path'] += 1
    patch = admitted_suite(cache, 'json-patch')
    for name in ('tests.json', 'spec_tests.json'):
        for index, case in enumerate(patch[name]):
            if case.get('disabled', False):
                continue
            pure['jsonpatch'].append({**case, 'case_index': index, 'source': name})
            cases['pure']['json-patch', name, str(index)] = None
            counts['patch'] += 1
    expected = {'required': 1299, 'optional': 964, 'path': 703, 'patch': 108}
    if counts != expected:
        raise ValueError(f'corpus cardinality differs: {dict(counts)}, expected {expected}')
    return {'pure': pure, 'formats': formats}, cases


def run_lane(lane, binary, data, cases, work):
    manifest = work / f'{lane}.json'
    manifest.write_text(encode(data) + '\n', encoding='ascii')
    stderr = work / f'{lane}.stderr'
    stdout = work / f'{lane}.stdout'
    with stderr.open('xb') as errors, stdout.open('xb') as output:
        status = subprocess.run([binary, manifest], stdout=output, stderr=errors, timeout=90).returncode
    observed = {}
    for line in stdout.read_text().splitlines():
        fields = line.split('\t')
        if len(fields) == 4 and fields[0] in {'PASS', 'FAIL'}:
            key = tuple(fields[1:])
            if key in observed or key not in cases:
                raise ValueError(f'{lane}: duplicate or unadmitted assertion {key}')
            observed[key] = fields[0].lower()
    if set(observed) != set(cases):
        raise ValueError(f'{lane}: missing {len(set(cases) - set(observed))} per-case results (exit {status})')
    with (work / f'{lane}.tsv').open('x', newline='') as file:
        writer = csv.writer(file, delimiter='\t', lineterminator='\n')
        writer.writerow(('suite', 'file', 'case', 'result'))
        writer.writerows((*key, observed[key]) for key in cases)
    passed = sum(result == 'pass' for result in observed.values())
    print(f'{lane}: {passed}/{len(cases)} cases passed (exit {status})')
    return status == 0 and passed == len(cases)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('offline_cache', type=Path)
    cli.add_argument('new_result_directory', type=Path)
    cli.add_argument('--pure', type=Path)
    cli.add_argument('--formats', type=Path)
    args = cli.parse_args()
    if args.pure is None and args.formats is None:
        cli.error('supply a built pure and/or formats executable')
    args.new_result_directory.mkdir(mode=0o700)
    inputs, cases = manifests(args.offline_cache)
    return 0 if all([run_lane(lane, exe.resolve(strict=True), inputs[lane], cases[lane], args.new_result_directory)
                     for lane, exe in (('pure', args.pure), ('formats', args.formats)) if exe is not None]) else 1


if __name__ == '__main__':
    raise SystemExit(main())
