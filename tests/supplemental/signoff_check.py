#!/usr/bin/env python3
"""Replay Oros release evidence; never build, run an archived binary, or publish.

--receipt-sha256 must come from a retained, independently trusted record, not
from the directory being checked. --tools is a trusted checker checkout (not
an unpacked archive). --checkout names the source candidate being claimed;
choose the frozen candidate, not the moving checkout, to replay an older run.

TSV evidence is `relative/path[:literal substring]`, separated by semicolons.
Use `:line=...` for a complete line, or `:#L10-L14` for a raw line span (the
existing `:10-14` spelling is also accepted). Bare paths name bound raw files,
not marker matches. Use `:load=<relative relocated lib path>` for a loader
record: the selected path and its bytes must match the archive. Gate-relative paths are rooted at --run. Optional extra
runtime evidence needs --extra-root and a JSON --extra-index with
`archive_sha256`, `anchor_sha256`, `files` (relative path -> SHA-256). Supply its
independently trusted digest via --extra-index-sha256. To move a raw loader log
that contains an absolute path, bind optional `loader_targets`: log path ->
{"relative": "full relative target", "absolute_sha256": "sha256 of the observed
absolute path as UTF-8, without newline"}. A copy of a PASS log is not an
attestation. Capture load/relink facts at execution and bind them there.

--table names an original ledger, never a candidate attestation. To replay a
new candidate, supply --candidate-config, --override and --scope together.
The config JSON has public, run, tools, checkout and receipt_sha256 (and the
same optional extra_index, extra_root, extra_index_sha256); filesystem paths
are relative to the config directory or absolute, never stored in TSV rows.
An override TSV has the same seven fields plus original_table_sha256 and
candidate_receipt_sha256. --scope is one explicit original ID per line.
Overrides replace only in-scope IDs; no original verdict flows to candidate.
A new pass requires a discriminating marker, not a bare path, line range, or
an undifferentiated PASS executable banner. Use :case= for a named successful
CJPM case, :entry= for an exact manifest entry, :count=N:<full line> for an
exact line count, or :absent= for a literal absence in a nonempty anchored
report. Use :line= for complete events, :contains= for a literal fragment,
:defined= for an exact ELF definition in a symbol report,
and :matrix= for a named passing row in the independently recomputed matrix.
A same-gate executable banner can pair with :source=<exact assertion line>
in its frozen fixture (daily/source/..., packaging-*/inputs/...); both must
match. Example paths imply the executable label; for fixtures outside examples,
use :source@<log-basename>=<exact line> to name the expected scenario directly.
This verifies the bytes and banner, not code reachability: review that
failure is distinguishable and reaching the banner requires those assertions.
Percent-encode literal `%` and `;` in explicit selectors.

Exit 0: evidence replay completed for the selected rows; 1: invalid current
identity or references; 3: applicable rows remain unresolved. Replay never
substitutes for the independent review of assertions or permission to ship.
"""
import argparse
from collections import Counter
import csv
import hashlib
import io
import json
from pathlib import Path
import re
import stat
import statistics
import sys
import tarfile
from types import ModuleType
from urllib.parse import unquote

FIELDS = 'id source implementation assertion evidence verdict scope'.split()
OVERRIDE_FIELDS = FIELDS + ['original_table_sha256', 'candidate_receipt_sha256']
VERDICTS = {'pass', 'partial', 'fail', 'not-run', 'n/a'}
GATES = ('daily', 'packaging-a', 'packaging-b')
TARGET = 'Linux x86_64 / Cangjie Daily 1.3.0-alpha.20261126001016'
COMPILER = 'Cangjie Compiler: 1.3.0-alpha.20261126001016 (cjnative)'
TRIPLE = 'Target: x86_64-unknown-linux-gnu'
HEX = re.compile(r'[0-9a-f]{64}')
SEGMENT = re.compile(r'[A-Za-z0-9_+.@-]+')
ANSI = re.compile(rb'\x1b\[[0-?]*[ -/]*[@-~]')
RANGE = re.compile(r'(?:#L)?([1-9][0-9]*)-L?([1-9][0-9]*)')
CASE = re.compile(r'^ *\[ *(PASSED|FAILED|SKIPPED|ERROR) *\] CASE: ', re.MULTILINE)
SUMMARY = re.compile(r'^Summary: TOTAL: (\d+)\n +PASSED: (\d+), SKIPPED: (\d+), ERROR: (\d+)\n +FAILED: (\d+)$', re.MULTILINE)
LOCATOR = re.compile(r'(?:^|[;→])\s*((?:[A-Za-z0-9_.-]+/)*(?:[A-Za-z0-9_.-]+\.(?:md|cj|c|h|sh|py|toml|tsv)|LICENSE))(?=[\s:;→]|$)')
PROJECTIONS = {'daily/scenarios.tsv': 'scenarios.tsv', 'daily/matrix.tsv': 'matrix.tsv',
               'daily/sources.sha256': 'daily-sources.sha256',
               'packaging-a/sources.sha256': 'packaging-sources.sha256',
               'packaging-a/artifacts.sha256': 'artifacts.sha256'}
RECEIPTS = {'daily': 'daily-pass.sha256', 'packaging-a': 'packaging-pass.sha256',
            'packaging-b': 'packaging-pass.sha256'}
P0_IDS = set('REL-TARGET REL-INPUTS REL-TWO-BUILDS REL-SPEC REL-LICENSE PKG-PURE '
             'PKG-HTTP-NO-TLS PKG-EXT-PROVIDER PKG-COMBINED PKG-NATIVE-EXPLICIT '
             'PKG-SELECT-NET PKG-SELECT-PROCESS PKG-PRIVATE-HOST PKG-PRIVATE-LEAF '
             'REL-GLIBC'.split())


def need(test, why):
    if not test:
        raise ValueError(why)


def relative(name):
    need(isinstance(name, str) and all(part not in ('.', '..') and SEGMENT.fullmatch(part)
                                      for part in name.split('/')), 'unsafe relative path')
    return name


def regular(root, name):
    path = root
    for part in relative(name).split('/'):
        path = path / part
        need(not path.is_symlink(), f'symlink in relative evidence: {name}')
    try:
        mode = path.stat().st_mode
    except FileNotFoundError:
        raise ValueError(f'missing relative file: {name}') from None
    need(stat.S_ISREG(mode), f'not a regular file: {name}')
    return path


def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def pin(value):
    need(isinstance(value, str) and HEX.fullmatch(value), 'invalid SHA-256 pin')
    return value


def unique(pairs):
    result = {}
    for k, v in pairs:
        need(k not in result, f'duplicate JSON key: {k}')
        result[k] = v
    return result


def read_json(path):
    return json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique)


def sums(path):
    result = {}
    for line in path.read_text(encoding='utf-8').splitlines():
        digest, sep, name = line.partition('  ')
        need(sep and relative(name) not in result, f'{path.name}: malformed or duplicate entry')
        result[name] = pin(digest)
    need(result, f'{path.name}: empty digest manifest')
    return result


def tsv(path, header):
    return tsv_rows(path.read_bytes(), path.name, header)


def tsv_rows(data, name, header):
    reader = csv.reader(io.StringIO(data.decode('utf-8'), newline=''), delimiter='\t', quoting=csv.QUOTE_NONE)
    need(next(reader, None) == header, f'{name}: unexpected columns')
    result = []
    seen = set()
    for line, fields in enumerate(reader, 2):
        need(len(fields) == len(header) and fields[0] and fields[0] not in seen,
             f'{name}:{line}: malformed/duplicate row')
        seen.add(fields[0])
        result.append(dict(zip(header, fields)))
    need(result, f'{name}: no rows')
    return result


def text(path):
    return ANSI.sub(b'', path.read_bytes()).decode('utf-8', errors='replace')


def production_counts(daily):
    raw = text(regular(daily, 'core-tests.log'))
    counts = Counter(CASE.findall(raw))
    total = counts['PASSED']
    need(counts == {'PASSED': total} and total > 0, 'core test CASE records are not all passed')
    summaries = [tuple(map(int, group)) for group in SUMMARY.findall(raw)]
    need(summaries and summaries[-1] == (total, total, 0, 0, 0) and
         all(t == p and not (skipped or error or failed)
             for t, p, skipped, error, failed in summaries) and
         (len(summaries) == 1 or sum(group[0] for group in summaries[:-1]) == total) and
         raw.splitlines()[-1] == 'cjpm test success',
         'core test CASE records disagree with the CJPM summaries')
    scenarios = tsv(regular(daily, 'scenarios.tsv'), ['scenario', 'status', 'log'])
    matrix = tsv(regular(daily, 'matrix.tsv'), ['id', 'status', 'runtime_logs', 'evidence_or_gap'])
    need(all(r['status'] == 'pass' for r in scenarios + matrix), 'daily tables are not all-pass')
    return {'core_tests': total, 'daily/scenarios.tsv': len(scenarios), 'daily/matrix.tsv': len(matrix)}


CURRENT = 'oros-delivery-v2'


def release_target(run, current):
    if not current:
        return TARGET, COMPILER
    sdk = regular(run, 'daily/sdk.txt').read_bytes()
    match = re.fullmatch(rb'Cangjie Compiler: (1\.3\.0(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?) \(cjnative\)\n'
                         rb'Target: x86_64-unknown-linux-gnu\n', sdk)
    need(match, 'invalid candidate compiler or target')
    return 'Linux x86_64 / Cangjie Daily ' + match[1].decode(), sdk.splitlines()[0].decode()


def archive_projection(path, exporter, first, src, art, *, current=False):
    selected = exporter.select(first, src, art)
    expected = {n: digest for n, (_, digest) in selected.items()}
    guide = exporter.delivery_guide(regular(first, 'sdk.txt').read_bytes()) if current else exporter.GUIDE
    expected['README.txt'] = hashlib.sha256(guide).hexdigest()
    manifest = ''.join(f'{digest}  {name}\n' for name, digest in sorted(expected.items())).encode()
    expected['SHA256SUMS'] = hashlib.sha256(manifest).hexdigest()
    offset = 0
    with path.open('rb') as raw, tarfile.open(path, mode='r:') as archive:
        for name, digest in sorted(expected.items()):
            relative(name)
            member = archive.next()
            need(member is not None and member.name == name and member.offset == offset and
                 member.offset_data == offset + 512 and member.type == tarfile.REGTYPE and
                 not any((member.uid, member.gid, member.uname, member.gname, member.mtime,
                          member.linkname, member.pax_headers)) and member.mode == exporter.mode(name),
                 f'archive wrong member or metadata: {name}')
            raw.seek(offset + 257)
            need(raw.read(8) == b'ustar\x0000', f'archive member is not USTAR: {name}')
            with archive.extractfile(member) as payload:
                need(hashlib.file_digest(payload, 'sha256').hexdigest() == digest,
                     f'archive member differs from frozen projection: {name}')
            offset = member.offset_data + ((member.size + 511) // 512) * 512
        need(archive.next() is None, 'archive has undeclared members')
        raw.seek(offset)
        tail = raw.read(1024)
        need(tail == b'\0' * 1024 and not any(any(block) for block in iter(lambda: raw.read(65536), b'')),
             'archive has nonzero or missing trailer')
    return expected


def release_tools(tools, inv, exporter_pin, current):
    modules = {}
    for module in ('release_inputs', 'verify_delivery', 'release_export'):
        tool = module + '.py'
        key = 'scripts/' + tool if current else tool
        expected_tool = exporter_pin if module == 'release_export' else inv['daily'][key]
        path = regular(tools, tool)
        data = path.read_bytes()
        need(hashlib.sha256(data).hexdigest() == pin(expected_tool), f'untrusted or wrong checker revision: {tool}')
        modules[module] = ModuleType(module)
        modules[module].__file__ = str(path)
        sys.modules[module] = modules[module]
        exec(compile(data, str(path), 'exec'), vars(modules[module]))
    return modules['verify_delivery'], modules['release_export']


def bind_witnesses(args, run, inv, witness, digest):
    anchor_digest = witness['release-anchor.json']
    bound = {p: (run, h) for p, h in witness.items()}
    for gate, gate_receipt in RECEIPTS.items():
        base = run / gate
        source = 'source' if gate == 'daily' else 'inputs'
        bound.update({f'{gate}/{source}/{name}': (run, digest) for name, digest in inv[gate].items()})
        manifests = [gate_receipt, 'events.sha256']
        if gate != 'daily':
            manifests.append('artifacts.sha256')
        for manifest in manifests:
            for path, h in sums(regular(base, manifest)).items():
                key = f'{gate}/{path}'
                need(key not in bound or bound[key][1] == h, f'conflicting witness digests: {key}')
                bound[key] = run, h
    for value in (args.extra_index, args.extra_root, args.extra_index_sha256):
        need(bool(value) == bool(args.extra_index), 'extra index, its digest and its root must be supplied together')
    loader_targets = {}
    if args.extra_index:
        need(sha(args.extra_index) == pin(args.extra_index_sha256), 'extra evidence index is not the trusted one')
        data = read_json(args.extra_index)
        fields = {'archive_sha256', 'anchor_sha256', 'files'}
        need(fields <= data.keys() <= fields | {'loader_targets'} and data['archive_sha256'] == digest
             and data['anchor_sha256'] == anchor_digest and data['files'], 'extra evidence belongs to another release')
        for path, h in data['files'].items():
            need(relative(path).split('/')[0] not in (*GATES, 'release-anchor.json'),
                 f'extra evidence may not replace gate evidence: {path}')
            bound[path] = args.extra_root.resolve(strict=True), pin(h)
        for path, target in data.get('loader_targets', {}).items():
            need(path in data['files'] and path.endswith('.loaded') and
                 set(target) == {'relative', 'absolute_sha256'}, 'invalid index loader target')
            loader_targets[path] = relative(target['relative']), pin(target['absolute_sha256'])
    print('receipt relocation labels are not execution evidence; use an independently pinned extra index')
    return bound, loader_targets


def verify_release(args):
    public, run, tools = args.public.resolve(strict=True), args.run.resolve(strict=True), args.tools.resolve(strict=True)
    receipt_path = regular(public, 'receipt.json')
    need(sha(receipt_path) == pin(args.receipt_sha256), 'public receipt digest is not the trusted one')
    receipt = read_json(receipt_path)
    current = 'schema' in receipt
    need(not current or receipt['schema'] == CURRENT, 'unknown release receipt schema')
    target, compiler = release_target(run, current)
    need(receipt['target'] == target, 'receipt target is not the measured Linux x86_64 Daily')
    description = receipt['archive']
    name = relative(description['name'])
    need('/' not in name and name.endswith('.tar'), 'receipt archive name is not a local tar basename')
    archive = regular(public, name)
    digest = sha(archive)
    need(digest == pin(description['sha256']) and archive.stat().st_size == description['bytes'],
         'public archive digest or byte count disagrees with the receipt')
    witness = receipt['witness_digests']
    required = {*PROJECTIONS, 'release-anchor.json', 'packaging-b/sources.sha256',
                'packaging-b/artifacts.sha256', *(f'{g}/{r}' for g, r in RECEIPTS.items())}
    need(required <= witness.keys(), 'missing required release witness digests')
    for path, expected in witness.items():
        need(sha(regular(run, path)) == pin(expected), f'run witness digest mismatch: {path}')
    anchor_digest = witness['release-anchor.json']
    public_sums = sums(regular(public, 'SHA256SUMS'))
    expected = {**{dst: witness[src] for src, dst in PROJECTIONS.items()}, 'receipt.json': args.receipt_sha256,
                name: digest, 'benchmark.tsv': pin(receipt['benchmark_raw_sha256'])}
    need(public_sums == expected, 'public checksum manifest does not match the trusted receipt')
    for path, expected_digest in public_sums.items():
        if path not in (name, 'receipt.json'):
            need(sha(regular(public, path)) == expected_digest, f'public sidecar mismatch: {path}')
    samples = {}
    with regular(public, 'benchmark.tsv').open(encoding='utf-8', newline='') as stream:
        for operation, iterations, elapsed_ns, checksum in csv.reader(stream, delimiter='\t'):
            n, elapsed, checked = int(iterations), int(elapsed_ns), int(checksum)
            series = samples.setdefault(operation, (n, checked, []))
            need(n > 0 and elapsed >= 0 and series[:2] == (n, checked), 'incomparable benchmark rows')
            series[2].append(elapsed / n)
    need(samples and all(len(s[2]) == 7 for s in samples.values()) and
         {operation: round(statistics.median(s[2]), 1) for operation, s in samples.items()}
         == receipt['median_ns_per_operation'], 'benchmark receipt differs from its seven raw batches')

    daily, first, second = (run / g for g in GATES)
    inv = {g: sums(regular(run, f'{g}/sources.sha256')) for g in GATES}
    exporter_key = 'scripts/release_export.py' if current else 'release_export.py'
    verifier, exporter = release_tools(tools, inv, receipt['tools'][exporter_key], current)
    verifier.verify(daily, first, second, run / 'release-anchor.json')
    for gate in GATES:
        need((run / gate / 'platform.txt').read_text().strip() == 'Linux x86_64' and
             (run / gate / 'sdk.txt').read_text().splitlines() == [compiler, TRIPLE],
             f'{gate}: unmeasured target')

    checkout = args.checkout.resolve(strict=True)
    if current:
        for name in ('scripts/release_runner.py', 'scripts/release_export.py'):
            need(sha(regular(checkout, name)) == pin(receipt['tools'][name]), f'wrong release tool: {name}')
    changed = []
    for path, expected_digest in (inv['daily'] | inv['packaging-a']).items():
        try:
            actual = sha(regular(checkout, path))
        except (OSError, ValueError):
            actual = None
        if actual != expected_digest:
            changed.append(path)
    need(not changed, 'claimed checkout differs from measured input: ' + ', '.join(sorted(changed)))
    need(verifier.inputs.frozen_inventories(checkout) == read_json(run / 'release-anchor.json')['inventories'],
         'claimed checkout inventory contains added or changed gate inputs')
    art = sums(regular(first, 'artifacts.sha256'))
    payloads = archive_projection(archive, exporter, first, inv['packaging-a'], art, current=current)
    members = len(payloads)
    need(members == description['regular_members'], 'archive member count differs from receipt')
    counts = production_counts(daily)
    need(counts == receipt['passed'], 'receipt counts differ from anchored raw test records / tables')
    print(f'archive sha256={digest} members={members} payloads={members - 1} bytes={archive.stat().st_size}')
    print(f'anchor sha256={anchor_digest} receipt sha256={args.receipt_sha256} '
          f'core_tests={counts["core_tests"]} scenarios={counts["daily/scenarios.tsv"]} '
          f'matrix={counts["daily/matrix.tsv"]} production_artifacts={len(art)}')
    bound, loader_targets = bind_witnesses(args, run, inv, witness, digest)
    return bound, payloads, tuple(verifier.inputs.COMBINED_EXAMPLES), loader_targets


def check_reference(ref, bound, payloads, run, cache, loader_targets):
    path, has_marker, marker = ref.partition(':')
    kind = marker.partition('=')[0]
    if kind.startswith('source@'):
        filename = kind.removeprefix('source@')
        need('/' not in relative(filename) and filename.endswith('.log'), 'invalid source assertion log basename')
    if kind.startswith('source@') or kind in ('source', 'contains', 'line', 'matrix', 'count', 'entry', 'absent', 'load', 'case', 'defined'):
        marker = unquote(marker)
    relative(path)
    if path not in bound:
        try:
            regular(run, path)
        except (ValueError, OSError):
            raise ValueError(f'{path}: absent from bound evidence and retained gate root') from None
        raise ValueError(f'{path}: retained but not bound by a gate or trusted extra index')
    root, digest = bound[path]
    if path not in cache:
        f = regular(root, path)
        need(f.stat().st_size > 0 and sha(f) == digest, f'{path}: empty or mismatched bound witness')
        cache[path] = f, None
    f, content = cache[path]
    if path.endswith('.loaded'):
        need(has_marker and marker.startswith('load='),
             f'{path}: a loader witness needs :load= with its full relative target')
    if not has_marker:
        return path, False
    need(marker.strip(), f'{path}: empty marker')
    if content is None:
        content = text(f).splitlines()
        cache[path] = f, content
    if marker.startswith('load='):
        target = relative(marker[5:])
        lib = 'combined/oros/liboros.so'
        need(path.endswith('.loaded') and target.endswith('/' + lib),
             f'{path}: unsupported loader witness')
        loaded = regular(root, target)
        facts = [m[1] for line in content if (m := re.fullmatch(
            r'\s*liboros\.so => (/.+) \(0x[0-9a-fA-F]+\)', line))]
        need(len(facts) == 1 and sha(loaded) == payloads[lib],
             f'{path}: loader target is not the matching archived liboros.so')
        recorded = facts[0]
        expected = loader_targets.get(path)
        if expected is None:
            matches = recorded == str(loaded)
        else:
            matches = (recorded.endswith('/' + target) and expected ==
                       (target, hashlib.sha256(recorded.encode('utf-8')).hexdigest()))
        need(matches, f'{path}: loader target is not the matching archived liboros.so')
        return path, True
    span = RANGE.fullmatch(marker)
    if span:
        begin, end = (int(n) for n in span.groups())
        need(begin <= end <= len(content), f'{path}: raw line range {marker} is out of bounds')
        return path, False
    if f.name == 'core-tests.log' and (marker.startswith('case=') or
                                      re.fullmatch(r'\] CASE: [A-Za-z0-9_]+', marker)):
        name = marker[5:] if marker.startswith('case=') else marker.removeprefix('] CASE: ')
        oracle = re.compile(r' *\[ *PASSED *\] CASE: ' + re.escape(name) + r' \([^)]*\)')
        found = sum(bool(oracle.fullmatch(line)) for line in content) == 1
    elif marker.startswith('matrix='):
        found = path == 'daily/matrix.tsv' and any(
            line.split('\t', 2)[:2] == [marker[7:], 'pass'] for line in content[1:])
    elif kind == 'source' or kind.startswith('source@'):
        snippet = marker.partition('=')[2]
        code = snippet.lstrip()
        found = bool(code) and not code.startswith(('#', '//', '/*', '*')) and (
            path.startswith('daily/source/') or path.startswith(('packaging-a/inputs/', 'packaging-b/inputs/'))
        ) and snippet in content
    elif marker.startswith('contains='):
        fragment = marker[9:]
        found = bool(fragment.strip()) and any(fragment in line for line in content)
    elif marker.startswith('defined='):
        symbol = marker[8:]
        record = re.compile(r'[0-9a-fA-F]+ [Tt] ' + re.escape(symbol))
        found = f.name.endswith('.symbols') and sum(bool(record.fullmatch(line.strip())) for line in content) == 1
    elif marker.startswith('entry='):
        name = relative(marker[6:])
        found = f.name.endswith('.sha256') and name in sums(f)
    elif marker.startswith('absent='):
        fragment = marker[7:]
        found = bool(fragment.strip()) and any(line.strip() for line in content) and not any(
            fragment in line for line in content)
    elif marker.startswith('count='):
        quantity, sep, event = marker[6:].partition(':')
        found = bool(sep and re.fullmatch(r'[0-9]{1,9}', quantity) and event.strip()) and \
                content.count(event) == int(quantity)
    elif marker.startswith('line='):
        found = bool(marker[5:].strip()) and marker[5:] in content
    else:
        found = any(marker in line for line in content)
    need(found, f'{path}: requested marker is absent')
    # A standalone runner banner means the named executable returned. It does
    # not distinguish different obligations bundled in that consumer.
    outcome = marker.removeprefix('line=').removeprefix('contains=')
    if marker.startswith('count='):
        outcome = marker[6:].partition(':')[2]
    return path, not bool(re.fullmatch(r'(?i:PASS)(?: [A-Za-z0-9_.-]+)?', outcome))


def table_inputs(paths, header):
    tables = []
    entries = {}
    for path in paths:
        data = path.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        rows = tsv_rows(data, path.name, header)
        for line, row in enumerate(rows, 2):
            rid = row['id']
            prefix = f'{path.name}:{line} {rid}'
            need(rid not in entries and row['verdict'] in VERDICTS and
                 all(row[k].strip() for k in FIELDS if k != 'evidence'),
                 f'{prefix}: duplicate ID, blank required cell or unknown verdict')
            entries[rid] = (digest, row)
        tables.append((path, digest, rows))
    return tables, entries


def source_logs(path, selector):
    parts = path.split('/')
    if len(parts) >= 5 and parts[1] in ('source', 'inputs') and parts[2] == 'examples':
        example = parts[3]
        aliases = {'linux_file': 'linux', 'process': 'linux-process'}
        label = aliases.get(example, example.replace('_', '-'))
        return {f'{label}.log', f'combined-{example}.log'}
    suffix = selector.partition('=')[0].removeprefix('source@')
    need(selector.startswith('source@'), f'{path}: a non-example source needs an explicit :source@<log-basename>= selector')
    return {suffix}


def check_tables(args, bound, payloads, combined, loader_targets, *, tables=None, current=False):
    run = args.run.resolve(strict=True)
    checkout = args.checkout.resolve(strict=True)
    locators = {}
    issues, cache = [], {}
    global_counts = Counter()
    if tables is None:
        tables, _ = table_inputs(args.table, FIELDS)
    for table, digest, rows in tables:
        totals = Counter()
        table_ids = {r['id'] for r in rows}
        if table.name == 'release-p0.tsv' and not P0_IDS <= table_ids:
            issues.append(f'{table.name}: missing named initial P0 rows: {", ".join(sorted(P0_IDS - table_ids))}')
        for ln, row in enumerate(rows, 2):
            rid, status = row['id'], row['verdict']
            prefix = f'{table.name}:{ln} {rid}'
            totals[status] += 1
            refs = row['evidence']
            for cell in ('source', 'implementation'):
                for locator in LOCATOR.findall(row[cell]):
                    if locator not in locators:
                        try:
                            locators[locator] = regular(checkout, locator)
                        except (OSError, ValueError):
                            locators[locator] = None
                    if locators[locator] is None:
                        issues.append(f'{prefix}: missing {cell} locator {locator}')
            if refs.strip() in ('', '—', '-', 'n/a', 'not-run'):
                if status == 'pass':
                    issues.append(f'{prefix}: pass without measured evidence')
                continue
            paths, markers, sources, banners = set(), set(), {}, set()
            for ref in refs.split(';'):
                try:
                    path, marker = check_reference(ref.strip(), bound, payloads, run, cache, loader_targets)
                    paths.add(path)
                    selector = ref.strip().partition(':')[2]
                    gate = path.split('/', 1)[0]
                    source_selector = selector.startswith(('source=', 'source@'))
                    if source_selector:
                        sources[ref.strip()] = {f'{gate}/{log}' for log in source_logs(path, selector)}
                    if selector.startswith('line=PASS ') and path.endswith('.log'):
                        # The exact banner is supplementary only unless paired
                        # with an assertion from the executed fixture.
                        banners.add(path)
                    explicit = selector.startswith(('line=', 'entry=', 'absent=', 'count=', 'load=',
                                                    'contains=', 'matrix=', 'defined=')) or (
                        path.endswith('/core-tests.log') and selector.startswith('case='))
                    if marker and (explicit or not current) and not source_selector:
                        markers.add(ref.strip())
                        totals['markers'] += 1
                    else:
                        totals['raw_or_banner_refs'] += 1
                except (OSError, ValueError) as error:
                    detail = error.strerror if isinstance(error, OSError) else str(error)
                    issues.append(f'{prefix}: {detail}')
            if status != 'pass':
                continue
            for source, eligible in sources.items():
                if eligible & banners:
                    markers.add(source)
                    totals['source_and_banner'] += 1
                elif current:
                    issues.append(f'{prefix}: frozen source has no matching same-gate executable banner')
            if not markers:
                totals['pass_without_marker'] += 1
                if current:
                    issues.append(f'{prefix}: candidate pass without a discriminating marker')
            if rid == 'PKG-PURE' and not any(
                    r.partition(':')[2] == 'line=PASS minimal-environment no-openssl no-zlib no-db-drivers bytes-built'
                    and r.split('/')[0] not in GATES for r in markers):
                issues.append(f'{prefix}: §2.2.1 requires an environment without the named dependencies; '
                              'ELF closure and running before the project native build do not measure that')
            if rid == 'PKG-EXT-PROVIDER' and not any(
                    r.startswith('daily/m18.log:') and 'case=compliant' in r for r in markers):
                issues.append(f'{prefix}: capabilities is negative; smoke is the LinuxEngine path; '
                              'cite daily/m18.log:case=compliant for the external binding')
            if rid == 'PKG-HTTP-NO-TLS' and not (
                    {'packaging-a/http-core.symbols', 'packaging-b/config-http.symbols',
                     'packaging-b/config-http-interop.log'} <= paths):
                issues.append(f'{prefix}: cite the pure and plaintext symbol reports and the real plaintext interop log')
            if rid == 'PKG-PRIVATE-LEAF' and 'daily/network-qualification-positive.log' not in paths:
                issues.append(f'{prefix}: cite the positive network counterpart as well as the resolver counterpart')
            if rid == 'PKG-COMBINED':
                expected = {f'{gate}/combined-{ex}{suffix}' for gate in GATES[1:] for ex in combined
                            for suffix in ('.dynamic', '.log')}
                if missing := sorted(expected - paths):
                    issues.append(f'{prefix}: combined consumers lack raw link/runtime refs: ' + ', '.join(missing))
        global_counts.update(totals)
        print(f'{table.name} sha256={digest} rows={len(rows)} ' + ' '.join(
            f'{k}={totals[k]}' for k in (*sorted(VERDICTS), 'raw_or_banner_refs', 'markers', 'source_and_banner', 'pass_without_marker')))
    for issue in issues:
        print(issue, file=sys.stderr)
    if issues:
        return 1
    if (any(global_counts[v] for v in ('partial', 'fail', 'not-run')) or
            global_counts['pass_without_marker']):
        print('INCOMPLETE: applicable obligations or discriminating markers remain open')
        return 3
    print('PASS evidence replay (not a release authorization)')
    return 0


def candidate_args(config):
    value = read_json(config)
    required = {'public', 'run', 'tools', 'checkout', 'receipt_sha256'}
    extras = {'extra_root', 'extra_index', 'extra_index_sha256'}
    need(required <= value.keys() <= required | extras, 'wrong candidate config fields')
    return argparse.Namespace(**{n: (value.get(n) if n.endswith('sha256') else
                                     config.parent / value[n] if n in value else None)
                                 for n in required | extras})


def replay_candidate(args, original):
    candidate = candidate_args(args.candidate_config)
    need(candidate.receipt_sha256 != args.receipt_sha256, 'candidate receipt must differ from original')
    need(candidate.run.resolve(strict=True) != args.run.resolve(strict=True), 'candidate must have a separate retained run')
    scope = args.scope.read_text(encoding='utf-8').splitlines()
    need(scope and len(set(scope)) == len(scope) and set(scope) <= original.keys(),
         'scope must list unique known original IDs')
    tables, overrides = table_inputs(args.override, OVERRIDE_FIELDS)
    need(overrides.keys() <= set(scope), 'candidate override includes IDs outside the declared scope')
    for rid, (_, row) in overrides.items():
        need(row['original_table_sha256'] == original[rid][0], f'{rid}: wrong original ledger digest')
        need(row['candidate_receipt_sha256'] == candidate.receipt_sha256, f'{rid}: wrong candidate receipt digest')
        need(row['verdict'] != 'n/a' or original[rid][1]['verdict'] == 'n/a',
             f'{rid}: cannot reclassify an in-scope applicable obligation as n/a')
    missing = sorted(set(scope) - overrides.keys())
    current = verify_release(candidate)
    original_resolved = args.run.resolve(strict=True)
    for ref, (root, _) in current[0].items():
        need(not (root / ref).resolve(strict=False).is_relative_to(original_resolved),
             f'candidate witness points at original run: {ref}')
    code = check_tables(candidate, *current, tables=tables, current=True)
    if missing:
        print(f'INCOMPLETE: {len(missing)} in-scope IDs lack a candidate override: ' + ', '.join(missing))
    return code or (3 if missing else 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ('public', 'run', 'tools', 'checkout'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--receipt-sha256', required=True)
    parser.add_argument('--table', action='append', type=Path, required=True)
    parser.add_argument('--extra-index', type=Path)
    parser.add_argument('--extra-root', type=Path)
    parser.add_argument('--extra-index-sha256')
    parser.add_argument('--candidate-config', type=Path)
    parser.add_argument('--override', action='append', type=Path)
    parser.add_argument('--scope', type=Path)
    args = parser.parse_args()
    try:
        need(bool(args.candidate_config) == bool(args.override) == bool(args.scope),
             'candidate-config, override and scope must be supplied together')
        tables, original = table_inputs(args.table, FIELDS)
        print('Original records (never inherited by the candidate):')
        old = check_tables(args, *verify_release(args), tables=tables)
        if not args.candidate_config:
            return old
        print(f'Original reference replay exit={old}; assessing separate candidate')
        return replay_candidate(args, original)
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError) as error:
        why = error.strerror if isinstance(error, OSError) else str(error)
        print(f'Cannot replay signoff: {why}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
