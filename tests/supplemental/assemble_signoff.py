#!/usr/bin/env python3
"""Build or replay a separately evidence-bound verdict for all 1,099 Oros obligations.

Use `assemble --help` or `replay --help`. Configs use the existing signoff_check
schema. Pins come from the independent locally trusted review, not the input
paths. `probe` inspects a retained run without signing overrides or deriving a
phase pass. `assemble` and `replay` refuse to inherit the original release.

0: every selected obligation closed; 3: one or more open, complete outputs
retained; 1: structural, trusted input, or independent replay failure.
"""
import argparse
from collections import Counter, defaultdict
from contextlib import redirect_stderr, redirect_stdout
import csv
from dataclasses import dataclass
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shlex
import sys
from types import ModuleType

GROUPS = ('file', 'data', 'managed', 'network', 'stream-proc', 'p0')
PLANS = ('file', 'data', 'stream-proc')
DERIVED = 'MAN-P1-CLOSE-EXIT'
TOTAL = 1099
GROUP_COUNTS = {'file': 123, 'data': 217, 'managed': 236, 'network': 319, 'stream-proc': 189, 'p0': 15}
# Captured in the original six-table review, before the candidate gates ran.
# Neither a candidate worksheet nor its output attestation can set these pins.
ORIGINAL_TABLE_SHA256 = {
    'file': 'ca02f6cfa408ad8251e1218ea22a1b7e7ea010d8189bffe2fb971b7040eedd11',
    'data': '935b3df7eaec00f196cb75ef3c4317ce79a54f66b073fa94ea6e4c470f020f56',
    'managed': '318905b05e74a24f3d8887bcf8f5a1bead6f1ec8f40a54ec949e9900a60b9886',
    'network': '49d17986b8fb685f89079fb9d746faf2ac6e52d28e0163a2b2cb50acd95c5f2a',
    'stream-proc': 'c2ea6a99e070bd7450ca0c385841c851c1df30deb4d562013d1e2dec81bd2c8e',
    'p0': 'b52c006c94905e368a3ee515f907357f52e3881f5bc8807c24bada4aa620a4a6',
}
EMPTY = {'', '—', '-', 'not-run', 'n/a'}
MARKER_FIELDS = ['id', 'evidence', 'review_note']
PLAN_FIELDS = ['id', 'assertion', 'evidence', 'verdict', 'scope']
RESULT_FIELDS = ['id', 'group', 'original_verdict', 'candidate_verdict', 'assertion', 'scope',
                 'validated_evidence', 'proposed_evidence', 'review_note', 'diagnostics']
REJECT_FIELDS = ['id', 'group', 'candidate_verdict', 'diagnostic']
DERIVED_PATH = 'derived/p1-exit.log'
DERIVED_INDEX = 'derived/evidence-index.json'
SUBSET = 'derived/p1-prerequisites.tsv'
DERIVED_LINE = 'P1-11 derived verified P1-10 file obligations and same-source Daily plus two packaging gates'
MATRIX_IDS = {f'M{number}' for number in range(1, 37)}
WITNESSES = ('release-anchor.json', 'daily/sources.sha256', 'daily/daily-pass.sha256', 'daily/matrix.tsv',
             'packaging-a/sources.sha256', 'packaging-a/packaging-pass.sha256', 'packaging-a/artifacts.sha256',
             'packaging-b/sources.sha256', 'packaging-b/packaging-pass.sha256', 'packaging-b/artifacts.sha256')
EXPLICIT = ('line=', 'entry=', 'absent=', 'count=', 'load=', 'contains=', 'matrix=', 'defined=')


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_file(path):
    require(path.is_file() and not path.is_symlink(), f'missing or non-regular input: {path.name}')
    return path.read_bytes()


def put(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open('xb') as stream:
        stream.write(data)


def json_data(value):
    return (json.dumps(value, indent=2, sort_keys=True, ensure_ascii=False) + '\n').encode()


def tsv_data(fields, rows):
    dst = io.StringIO(newline='')
    writer = csv.writer(dst, delimiter='\t', quoting=csv.QUOTE_NONE, quotechar=None, lineterminator='\n')
    writer.writerow(fields)
    for row in rows:
        writer.writerow([row[k] for k in fields])
    return dst.getvalue().encode()


def load_checker(path, trusted):
    checked = read_file(path)
    require(digest(checked) == trusted, 'checker does not match the independently trusted digest')
    module = ModuleType('trusted_signoff_checker')
    module.__file__ = str(path.resolve(strict=True))
    sys.modules[module.__name__] = module
    exec(compile(checked, module.__file__, 'exec'), vars(module))
    return module


@dataclass(frozen=True)
class Obligation:
    group: str
    original_digest: str
    original: dict
    marker: dict | None
    plan: dict | None


@dataclass(frozen=True)
class Release:
    cfg: object
    object: tuple
    witness: dict
    public_receipt: dict

    @property
    def identity(self):
        return {'receipt_sha256': self.cfg.receipt_sha256, 'anchor_sha256': self.witness['release-anchor.json'],
                'archive_sha256': self.public_receipt['archive']['sha256'],
                'extra_index_sha256': self.cfg.extra_index_sha256}


def load_release(s, cfg_path, trusted_pin):
    cfg = s.candidate_args(cfg_path)
    require(cfg.receipt_sha256 == s.pin(trusted_pin), 'release config receipt does not match independent pin')
    # This reads the trusted frozen tools from cfg; no archived tool runs.
    parts = s.verify_release(cfg)
    require(len(parts) == 4, 'incompatible signoff checker Release interface')
    receipt = s.read_json(s.regular(cfg.public.resolve(strict=True), 'receipt.json'))
    require(receipt['witness_digests']['release-anchor.json'] == parts[0]['release-anchor.json'][1],
            'release result does not bind its runner anchor')
    return Release(cfg, parts, receipt['witness_digests'], receipt)


def require_distinct(old, new):
    run = old.cfg.run.resolve(strict=True)
    require(old.cfg.receipt_sha256 != new.cfg.receipt_sha256 and
            old.witness['release-anchor.json'] != new.witness['release-anchor.json'] and
            run != new.cfg.run.resolve(strict=True), 'candidate reuses the original release receipt or gate anchor')
    old_files = {(root / ref).resolve(strict=False) for ref, (root, _) in old.object[0].items()}
    for name, (base, _) in new.object[0].items():
        path = (base / name).resolve(strict=False)
        require(path not in old_files and not path.is_relative_to(run), f'candidate witness reuses the old run: {name}')


def sources(s, original_dir, markers_dir, plans_dir):
    items, inputs = {}, {}
    for group in GROUPS:
        name = 'release-p0.tsv' if group == 'p0' else f'initial-{group}-obligations.tsv'
        kind = f'{group}-markers.tsv'
        previous = read_file(original_dir / name)
        original_pin = digest(previous)
        require(original_pin == ORIGINAL_TABLE_SHA256[group], f'{name}: does not match the reviewed original')
        candidate = read_file(markers_dir / kind)
        inputs[f'original/{name}'] = previous
        inputs[f'markers/{kind}'] = candidate
        rows = s.tsv_rows(previous, name, s.FIELDS)
        markers = {r['id']: r for r in s.tsv_rows(candidate, kind, MARKER_FIELDS)}
        plans = {}
        filename = f'{group}-signoff-plan.tsv'
        if plans_dir is not None and (group in PLANS or (plans_dir / filename).exists()):
            data = read_file(plans_dir / filename)
            inputs[f'plans/{filename}'] = data
            plans = {r['id']: r for r in s.tsv_rows(data, filename, PLAN_FIELDS)}
        group_ids = {r['id'] for r in rows}
        require(len(group_ids) == GROUP_COUNTS[group], f'{group}: original table row count changed')
        require(markers.keys() <= group_ids and plans.keys() <= group_ids, f'{group}: unknown ID in marker or plan')
        for row in rows:
            rid = row['id']
            require(rid not in items and row['verdict'] in s.VERDICTS and
                    all(row[k].strip() for k in s.FIELDS if k != 'evidence'), f'invalid or duplicated original ID: {rid}')
            items[rid] = Obligation(group, original_pin, row, markers.get(rid), plans.get(rid))
    require(len(items) == TOTAL and DERIVED in items and items[DERIVED].group == 'managed' and
            {rid for rid, item in items.items() if item.group == 'p0'} == s.P0_IDS,
            'original ID inventory does not match the reviewed six-table 1,099-ID scope')
    return items, inputs


def make_row(item, receipt_pin):
    row = dict(item.original, original_table_sha256=item.original_digest, candidate_receipt_sha256=receipt_pin)
    marker = item.marker or {}
    note = marker.get('review_note', '')
    evidence = marker.get('evidence', '').strip()
    if item.plan:
        if item.plan['assertion'].strip():
            row['assertion'] = item.plan['assertion']
        if item.plan['scope'].strip():
            row['scope'] = item.plan['scope']
    elif note and item.original['verdict'] not in ('pass', 'n/a') and item.original['id'] != DERIVED:
        # Managed closures describe the new oracle in the reviewed worksheet,
        # not in the previous then-failing assertion cell.
        row['assertion'] = note
    row['evidence'] = evidence if evidence not in EMPTY else '—'
    if item.original['verdict'] == 'n/a':
        row.update(verdict='n/a', evidence='—')
    elif row['evidence'] == '—' or row['id'] == DERIVED:
        row.update(verdict='not-run', evidence='—')
    else:
        row['verdict'] = 'pass'  # A proposed pass, not a result until check_tables.
    return row


def check(s, release, rows, parts=None):
    output, errors = io.StringIO(), io.StringIO()
    data = tsv_data(s.OVERRIDE_FIELDS, rows)
    name = 'current.tsv'
    with redirect_stdout(output), redirect_stderr(errors):
        code = s.check_tables(release.cfg, *(release.object if parts is None else parts),
                              tables=[(Path(name), digest(data), rows)], current=True)
    diagnostics = defaultdict(list)
    for issue in errors.getvalue().splitlines():
        match = re.fullmatch(r'current\.tsv:(\d+) ([^:]+): (.+)', issue)
        require(match is not None, f'checker emitted an unassigned diagnostic: {issue}')
        line, row_id, detail = match.groups()
        require(2 <= int(line) <= len(rows) + 1 and rows[int(line) - 2]['id'] == row_id,
                'checker diagnostic points outside its reviewed row')
        diagnostics[row_id].append(detail)
    require(code in (0, 1, 3) and (code == 1) == bool(diagnostics), 'unexpected signoff checker status')
    return code, diagnostics, output.getvalue(), errors.getvalue()


def surviving_refs(s, release, row, cache):
    bound, payloads, _, loaders = release.object
    refs, useful, sources, banners, errors = [], set(), {}, set(), []
    for text in row['evidence'].split(';'):
        ref = text.strip()
        selector = ref.partition(':')[2]
        try:
            path, marker = s.check_reference(ref, bound, payloads, release.cfg.run.resolve(strict=True), cache, loaders)
            if selector.startswith(('source=', 'source@')):
                gate = path.split('/', 1)[0]
                sources[ref] = {f'{gate}/{name}' for name in s.source_logs(path, selector)}
            elif selector.startswith('line=PASS ') and path.endswith('.log'):
                banners.add(path)
            if marker and (selector.startswith(EXPLICIT) or
                           path.endswith('/core-tests.log') and selector.startswith('case=')):
                useful.add(ref)
        except (OSError, ValueError) as error:
            detail = error.strerror if isinstance(error, OSError) else str(error)
            errors.append(f'{ref}: {detail}')
            continue
        refs.append(ref)
    paired = {ref for ref, paths in sources.items() if paths & banners}
    errors.extend(f'{ref}: frozen source has no matching same-gate executable banner'
                  for ref in sorted(sources.keys() - paired))
    return [ref for ref in refs if ref not in sources or ref in paired], bool(useful or paired), errors


def adjudicate(s, release, items):
    rows = [make_row(item, release.cfg.receipt_sha256) for item in items.values()]
    _, issues, output, errors = check(s, release, rows)
    cache, rejected = {}, {}
    for row in rows:
        rid = row['id']
        notes = list(issues.get(rid, ()))
        if row['verdict'] == 'pass' and notes:
            good, discriminates, ref_errors = surviving_refs(s, release, row, cache)
            if ref_errors:
                notes = list(dict.fromkeys(notes + ref_errors))
            row['evidence'] = ';'.join(good) if good else '—'
            row['verdict'] = 'partial' if discriminates else 'not-run'
        elif row['verdict'] == 'not-run' and rid != DERIVED:
            notes.append('reviewed candidate marker is absent; original verdict not inherited')
        if notes:
            rejected[rid] = notes
    return rows, rejected, output, errors


def prerequisite_data(s, release, items, rows, diagnostics):
    scope = [r for r in rows if r['id'] != DERIVED and items[r['id']].group in ('file', 'managed')]
    applicable = [r for r in scope if r['verdict'] != 'n/a']
    files = [r for r in applicable if items[r['id']].group == 'file']
    failed = [r['id'] for r in scope if r['id'] in diagnostics or r['verdict'] not in ('pass', 'n/a')]
    require(len(scope) == GROUP_COUNTS['file'] + GROUP_COUNTS['managed'] - 1 and
            sum(items[r['id']].group == 'file' for r in scope) == GROUP_COUNTS['file'] and
            files and len(applicable) > len(files), 'P1 prerequisite subledger is incomplete')
    matrix = s.tsv(s.regular(release.cfg.run.resolve(strict=True), 'daily/matrix.tsv'),
                   ['id', 'status', 'runtime_logs', 'evidence_or_gap'])
    confirmed = {r['id'] for r in matrix if r['status'] == 'pass'}
    if missing := sorted(MATRIX_IDS - confirmed):
        return None, ['same-source file matrix rows not passing: ' + ', '.join(missing)]
    if failed:
        return None, [f'{len(failed)} file/managed P1 prerequisites open: ' + ', '.join(failed)]
    bound = release.object[0]
    for name in WITNESSES:
        require(name in release.witness and name in bound and bound[name][1] == release.witness[name],
                f'P1: missing trusted same-source witness {name}')
    require(release.witness['packaging-a/sources.sha256'] == release.witness['packaging-b/sources.sha256'] and
            release.witness['packaging-a/artifacts.sha256'] == release.witness['packaging-b/artifacts.sha256'] and
            release.witness['packaging-a/packaging-pass.sha256'] != release.witness['packaging-b/packaging-pass.sha256'],
            'P1: production builds are not independent and matched')
    subset = tsv_data(s.OVERRIDE_FIELDS, scope)
    file_subset = tsv_data(s.OVERRIDE_FIELDS, files)
    line = (DERIVED_LINE + '\n' + f'P1-applicable={len(applicable)} P1-scoped={len(scope)} file-applicable={len(files)} '
            f'M1-M36={len(MATRIX_IDS)}\n' + f'file-applicable-tsv-sha256={digest(file_subset)}\n' +
            f'prerequisites-tsv-sha256={digest(subset)}\n' + f'candidate-receipt-sha256={release.cfg.receipt_sha256}\n' +
            ''.join(f'{name}={release.witness[name]}\n' for name in WITNESSES)).encode()
    index = {'anchor_sha256': release.identity['anchor_sha256'], 'archive_sha256': release.identity['archive_sha256'],
             'files': {DERIVED_PATH: digest(line), SUBSET: digest(subset)}}
    return {DERIVED_PATH: line, SUBSET: subset, DERIVED_INDEX: json_data(index)}, []


def derived_parts(s, release, root, content):
    # Treat the second index as data: check exact independently recomputed
    # bytes and each attested payload; don't mutate the candidate extra index.
    for name, expected in content.items():
        require(read_file(s.regular(root, name)) == expected, f'derived evidence does not replay: {name}')
    index = s.read_json(root / DERIVED_INDEX)
    require(index['archive_sha256'] == release.identity['archive_sha256'] and
            index['anchor_sha256'] == release.identity['anchor_sha256'], 'derived P1 index belongs to another run')
    bound, *rest = release.object
    require(not (index['files'].keys() & bound.keys()), 'derived index would replace real run evidence')
    for name, h in index['files'].items():
        require(s.sha(s.regular(root, name)) == h, f'derived evidence hash mismatch: {name}')
    return (bound | {name: (root, h) for name, h in index['files'].items()}, *rest)


def result_files(s, items, rows, rejected):
    review, errors = [], []
    for row in rows:
        rid = row['id']
        item = items[rid]
        proposal = item.marker or {}
        if row['verdict'] not in ('pass', 'n/a'):
            require(rid in rejected, f'open ID not accompanied by diagnostics: {rid}')
        if row['verdict'] != 'pass':
            review.append({'id': rid, 'group': item.group, 'original_verdict': item.original['verdict'],
                           'candidate_verdict': row['verdict'], 'assertion': row['assertion'], 'scope': row['scope'],
                           'validated_evidence': row['evidence'], 'proposed_evidence': proposal.get('evidence', '—'),
                           'review_note': proposal.get('review_note', ''), 'diagnostics': ' | '.join(rejected.get(rid, ()))})
        errors.extend({'id': rid, 'group': item.group, 'candidate_verdict': row['verdict'], 'diagnostic': detail}
                      for detail in rejected.get(rid, ()))
    return {'current.tsv': tsv_data(s.OVERRIDE_FIELDS, rows), 'nonpass.tsv': tsv_data(RESULT_FIELDS, review),
            'rejected.tsv': tsv_data(REJECT_FIELDS, errors),
            'scope.txt': ''.join(r['id'] + '\n' for r in rows).encode()}


def assess(s, release, items, directory=None, *, emit=False):
    rows, rejected, initial_log, initial_errors = adjudicate(s, release, items)
    derived, notes = prerequisite_data(s, release, items, rows, rejected)
    p1 = next(r for r in rows if r['id'] == DERIVED)
    if derived is None or directory is None:
        p1['verdict'] = 'partial' if any(r['verdict'] == 'pass' and items[r['id']].group in ('file', 'managed')
                                        for r in rows) else 'not-run'
        p1['assertion'] = '仅当各适用 P1 原子、P1-10 文件及三道同源门独立复核后，才派生 P1-11 出口。'
        rejected[DERIVED] = notes or ['diagnostic probe cannot sign derived phase evidence']
    else:
        if emit:
            for name, content in derived.items():
                put(directory / name, content)
        p1.update(verdict='pass', evidence=f'{DERIVED_PATH}:line={DERIVED_LINE}',
                  assertion='独立重放同源三门及文件 M1–M36；复算全部适用 file/managed P1 原子及摘要后派生 P1-11 出口。')
    parts = derived_parts(s, release, directory, derived) if derived and directory else release.object
    code, final_issues, final_log, final_errors = check(s, release, rows, parts)
    by_id = {r['id']: r for r in rows}
    for rid, extra in final_issues.items():
        # Bad locator descriptions stay visible as problems, rather than being
        # erased to produce a green checker summary. A derived pass is rechecked.
        # Probe cannot sign the phase exit. Report its missing locators alongside other open rows.
        require((rid != DERIVED or directory is None) and by_id[rid]['verdict'] != 'pass',
                f'final checker rejected a proposed accepted row: {rid}')
        for issue in extra:
            if issue not in rejected.setdefault(rid, []):
                rejected[rid].append(issue)
    outputs = result_files(s, items, rows, rejected)
    verified = Counter(r['verdict'] for r in rows)
    expected_code = 3 if (verified['partial'] or verified['not-run'] or verified['fail'] or code != 0) else 0
    return outputs, derived if directory else None, dict(sorted(verified.items())), expected_code, initial_log + initial_errors + final_log + final_errors


def stamp(args, old, candidate, files, inputs, status, counts, derived):
    return {'schema': 'oros-candidate-signoff/1', 'row_count': TOTAL, 'verdicts': counts, 'exit_code': status,
            'checker_sha256': args.checker_sha256, 'driver_sha256': digest(Path(__file__).read_bytes()),
            'original': old.identity, 'candidate': candidate.identity,
            'input_sha256': {name: digest(data) for name, data in sorted(inputs.items())},
            'result_sha256': {name: digest(data) for name, data in sorted((files | (derived or {})).items())}}


def replay_script(driver_sha):
    return ('''#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
'''+f'''printf '%s  %s\\n' {shlex.quote(driver_sha)} "$here/assemble-signoff.py" | sha256sum --check --status
'''+'''exec python3 -B "$here/assemble-signoff.py" replay --bundle "$here" "$@"
''').encode()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='mode', required=True)
    for mode in ('assemble', 'replay', 'probe'):
        ap = sub.add_parser(mode)
        for name in ('checker', 'candidate-config'):
            ap.add_argument('--' + name, type=Path, required=True)
        for name in ('checker-sha256', 'candidate-receipt-sha256'):
            ap.add_argument('--' + name, required=True)
        if mode != 'probe':
            ap.add_argument('--original-config', type=Path, required=True)
            ap.add_argument('--original-receipt-sha256', required=True)
        if mode != 'replay':
            ap.add_argument('--original-dir', type=Path, required=True)
            ap.add_argument('--markers-dir', type=Path, required=True)
            ap.add_argument('--plans-dir', type=Path)
        if mode in ('assemble', 'probe'):
            ap.add_argument('--out', type=Path, required=mode == 'assemble',
                            help='new result directory; probe never writes an attestation')
        if mode == 'replay':
            ap.add_argument('--bundle', type=Path, required=True)
            ap.add_argument('--attestation-sha256', required=True)
    args = parser.parse_args(argv)
    try:
        os.umask(0o077)
        s = load_checker(args.checker, args.checker_sha256)
        if args.mode == 'replay':
            root = args.bundle.resolve(strict=True)
            inputs = root / 'inputs'
            expected = s.regular(root, 'attestation.json')
            require(s.sha(expected) == s.pin(args.attestation_sha256), 'independent attestation pin mismatch')
            args.original_dir, args.markers_dir = inputs / 'original', inputs / 'markers'
            args.plans_dir = inputs / 'plans' if (inputs / 'plans').is_dir() else None
        else:
            root = None
        items, inputs = sources(s, args.original_dir, args.markers_dir, args.plans_dir)
        if args.mode != 'probe':
            original = load_release(s, args.original_config, args.original_receipt_sha256)
        candidate = load_release(s, args.candidate_config, args.candidate_receipt_sha256)
        if args.mode == 'probe':
            files, _, counts, status, log = assess(s, candidate, items)
            print(log, end=''); print(f'diagnostic probe only: {counts}')
            if args.out:
                args.out.mkdir(mode=0o700)
                for name, data in files.items():
                    put(args.out / name, data)
            return status
        require_distinct(original, candidate)
        if args.mode == 'assemble':
            parent = args.out.parent.resolve(strict=True)
            root = parent / args.out.name
            require(not root.is_relative_to(candidate.cfg.checkout.resolve(strict=True)),
                    'output must not enter the frozen candidate checkout')
            root.mkdir(mode=0o700)
        files, derived, counts, status, log = assess(s, candidate, items, root, emit=args.mode == 'assemble')
        attestation = json_data(stamp(args, original, candidate, files, inputs, status, counts, derived))
        if args.mode == 'assemble':
            for name, data in inputs.items():
                put(root / 'inputs' / name, data)
            for name, data in files.items():
                put(root / name, data)
            put(root / 'check-tables.log', log.encode())
            driver = Path(__file__).read_bytes()
            put(root / 'assemble-signoff.py', driver)
            put(root / 'replay.sh', replay_script(digest(driver)))
            (root / 'replay.sh').chmod(0o700)
            put(root / 'attestation.json', attestation)
        else:
            require(expected.read_bytes() == attestation, 'candidate attestation does not recompute')
            for name, data in files.items():
                require(read_file(s.regular(root, name)) == data, f'candidate result does not replay: {name}')
        print(f'{digest(attestation)}  attestation.json')
        print(f'{TOTAL} current rows: {counts}; verdict={"incomplete" if status else "evidence-replayed"}')
        return status
    except (OSError, ValueError, KeyError, TypeError, csv.Error) as error:
        message = error.strerror if isinstance(error, OSError) else str(error)
        print(f'Cannot assess candidate: {message}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
