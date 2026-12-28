#!/usr/bin/env python3
"""Assemble a local, no-overwrite envelope from completed Oros release measurements.

Use --current for D-064 candidates and --checker tests/supplemental/signoff_check.py. Trust pins
must originate from the local jobs you started and retained: the runner anchor,
exporter, archive, benchmark SHA256SUMS, and successful relocation stdout.
Do not derive trust pins from an untrusted payload. --benchmark is the public/
directory produced by tests/supplemental/bench_replay.py. --relocation is the work
returned by tests/supplemental/relocated.sh and --relocation-log its captured stdout.
All input trees must be frozen while assembling. The script never runs a build,
benchmark or candidate binary, and does not publish anywhere.

Outputs: public/ for signoff_check, benchmark-evidence/ with the exact paired
raw table and per-process original batches, private-evidence/ with unedited
relocation witnesses and a portable index. The public benchmark.tsv is one
explicitly identified candidate round (round 2), never the four-round result.
"""
import argparse
from collections import defaultdict
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import stat
import subprocess
import sys
import tarfile
import tempfile
from types import ModuleType

BASE = '9e62e2ab5e67e83ae3db9335ee2a92402130d763'
HARNESS_REV = '212580dccb654b8ef7b13758a13ae8995b005632'
OLD_ARCHIVE = '2b14dc1d93bd3e8fc97566c990793c88927075d460061a950fa73873d54a6fb4'
OLD_RECEIPT = '5ca1d0b93c064c0a950cbfae8a6da80807cb7acd62a5f09044a3184eef38e340'
OPS = {'utf8-rune': (4096, 397312), 'path-normalize-128': (64, 32768),
       'file-direct-readAt-4096': (64, 268352)}
HARNESS = {'bench/src/main.cj': '3fa8ccc596c8ba712a368ceeda6bcf4f561daf737d429c709c2a6f37e538d8e0',
           'bench/cjpm.toml': '094d52fbc519bc64b744563d8e88733380340bd17c35041f98ce603588b63108'}
HIST = '11805d6d6e40397cb97ea45a496461300647410c3dadd680a7f67558fdf0410b'
HIST_BODY = '68f8c0b2f7a6b2f4227ec21bbf79905f7ac33c75d353fda9271ea2ba2f09a9b5'
BENCH_INVENTORY = {'HEAD-inputs.sha256', 'candidate-inputs.sha256', 'historical-baseline.tsv',
                   'paired.tsv', 'per-process.tsv', 'receipt.json', 'summary.tsv'}
BENCH_HEADER = ['operation', 'iterations', 'elapsed_ns', 'checksum']
ORDER = ('HEAD', 'candidate', 'candidate', 'HEAD', 'candidate', 'HEAD', 'HEAD', 'candidate')
SHARED = ('http_core', 'json_stream', 'encoding_stream', 'tools')
LIB = 'combined/oros/liboros.so'
NATIVE = 'native/liboros_linux_native.a'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def module(path, name):
    data = path.read_bytes()
    result = ModuleType(name)
    result.__file__ = str(path)
    sys.modules[name] = result
    exec(compile(data, str(path), 'exec'), vars(result))
    return result


def input_file(path):
    require(not path.is_symlink() and stat.S_ISREG(path.stat().st_mode), 'expected ordinary input file')
    return path.resolve(strict=True)


def put(path, payload):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open('xb') as out:
        out.write(payload)


def copy_checked(src, dst, expected, s):
    dst.parent.mkdir(parents=True, exist_ok=True)
    with src.open('rb') as source, dst.open('xb') as out:
        shutil.copyfileobj(source, out, 128 * 1024)
    require(s.sha(dst) == expected, f'input changed during copy: {dst.name}')


def json_bytes(val):
    return (json.dumps(val, indent=2, sort_keys=True) + '\n').encode()


def write_sums(root, entries):
    put(root / 'SHA256SUMS', ''.join(f'{h}  {name}\n' for name, h in sorted(entries.items())).encode())


def numeric_rows(path, header):
    with path.open(encoding='ascii', newline='') as stream:
        rd = csv.reader(stream, delimiter='\t', quoting=csv.QUOTE_NONE)
        require(next(rd, None) == header, f'{path.name}: wrong header')
        return list(rd)


def statistics_fields(data):
    q1, _, q3 = statistics.quantiles(data, n=4, method='inclusive')
    return [f'{a:.6f}' for a in (statistics.median(data), q1, q3, q3 - q1)]


def batches(rows):
    expected = [(op, str(n), str(checksum)) for op, (n, checksum) in OPS.items() for _ in range(7)]
    require(len(rows) == len(expected), 'not exactly seven batches per operation')
    data = defaultdict(list)
    for row, want in zip(rows, expected):
        require(len(row) == 4, 'malformed benchmark batch')
        op, n, duration, checksum = row
        require((op, n, checksum) == want and re.fullmatch(r'[1-9][0-9]*', duration),
                'unexpected benchmark operation, iteration count, checksum or time')
        data[op].append(int(duration) / int(n))
    return data


def bench_evidence(args, s, payloads, archive_digest, attach, compiler):
    root = args.benchmark.resolve(strict=True)
    manifest = s.regular(root, 'SHA256SUMS')
    require(s.sha(manifest) == s.pin(args.benchmark_sums_sha256), 'benchmark checksum pin mismatch')
    files = s.sums(manifest)
    require(files.keys() == BENCH_INVENTORY, 'unexpected benchmark attachments')
    for n, h in files.items():
        require(s.sha(s.regular(root, n)) == h, f'benchmark evidence hash mismatch: {n}')
    record = s.read_json(root / 'receipt.json')
    require(record['candidate_tar_sha256'] == archive_digest, 'benchmark ran a different candidate archive')
    require(record['baseline_commit'] == BASE and record['target'] == 'Linux x86_64' and
            record['compiler'] == [compiler, s.TRIPLE] and
            re.fullmatch(r'Cangjie Project Manager: [0-9.a-zA-Z-]+', record['cjpm']) and
            record['harness_external_sha256'] == HARNESS and record['fixture_sha256'] == digest(b'a' * 4096) and
            record['checksums'] == {op: {'iterations': n, 'checksum': c} for op, (n, c) in OPS.items()},
            'benchmark harness, fixture, baseline or target differs')
    require(record['historical_baseline_tsv_sha256'] == files['historical-baseline.tsv'] == HIST and
            record['historical_headerless_sha256'] == HIST_BODY and
            digest((root / 'historical-baseline.tsv').read_bytes().partition(b'\n')[2]) == HIST_BODY,
            'benchmark historical baseline differs from pinned sample')
    if args.current:
        require(record['cjpm'] == s.regular(args.run, 'daily/cjpm.txt').read_text().strip(),
                'benchmark used a different package manager')
    for name, expected in HARNESS.items():
        measured = (digest(subprocess.check_output(['git', 'show', f'{HARNESS_REV}:{name}'], cwd=args.checkout))
                    if args.current else s.sha(s.regular(args.checkout, name)))
        require(measured == expected, f'benchmark harness changed: {name}')
    expected_sources = {n: h for n, h in payloads.items() if n in ('core/cjpm.toml', 'linux/cjpm.toml', NATIVE) or
                        n.startswith(('core/src/', 'linux/src/'))}
    require(s.sums(root / 'candidate-inputs.sha256') == expected_sources,
            'benchmark candidate inputs differ from archived source/native member')
    for variant in ('HEAD', 'candidate'):
        row = record['artifacts'][variant]
        expected_opts = ['oros:-O2', 'oros_linux:-O2'] if (args.current and variant == 'candidate') else []
        require(row['release_target'] is True and row['cjc_executables'] == 1 and row['cjc_static_packages'] > 0 and
                row['defined_native_symbols'] == ['ol_engine_new', 'ol_file_dispose'] and
                not row['dynamic_oros_libraries'] and
                row['explicit_package_compile_options'] == expected_opts and
                not row['explicit_entry_cjc_optimization_and_debug_flags'], 'benchmark build/link profile differs')
        s.pin(row['executable_sha256']); s.pin(row['native_sha256'])
    require(record['artifacts']['candidate']['native_sha256'] == payloads[NATIVE],
            'benchmark did not link the candidate native archive member')
    raw = numeric_rows(root / 'paired.tsv', ['round', 'variant', 'batch', *BENCH_HEADER])
    require(len(raw) == 168, 'benchmark evidence must contain eight processes and 168 real batches')
    distributions = {v: defaultdict(list) for v in set(ORDER)}
    processes, projected, raw_copies = [], None, {}
    for round_index, v in enumerate(ORDER, 1):
        a = (round_index - 1) * 21
        block = raw[a:a + 21]
        require(all(row[:3] == [str(round_index), v, str(i % 7 + 1)] for i, row in enumerate(block)),
                'paired schedule or batch sequence is not ABBA BAAB')
        data = batches([row[3:] for row in block])
        projected_now = ''.join('\t'.join(row[3:]) + '\n' for row in block).encode('ascii')
        raw_copies[f'{v}/round-{round_index}.tsv'] = projected_now
        if round_index == 2:
            projected = projected_now
            candidate_stats = {op: round(statistics.median(values), 1) for op, values in data.items()}
        for op, values in data.items():
            distributions[v][op].append(statistics.median(values))
            processes.append([str(round_index), v, op, *statistics_fields(values)])
    require(numeric_rows(root / 'per-process.tsv', ['round', 'variant', 'operation', 'median_ns_op',
                    'q1_ns_op', 'q3_ns_op', 'iqr_ns_op']) == processes, 'per-process benchmark summary disagrees with raw rows')
    historical = batches(numeric_rows(root / 'historical-baseline.tsv', BENCH_HEADER))
    summary = [[variant, units, str(len(values)), op, *statistics_fields(values)]
               for variant, units, ds in [('historical-HEAD', 'batch', historical),
                                          *((v, 'process-median', distributions[v]) for v in ('HEAD', 'candidate'))]
               for op, values in ds.items()]
    require(numeric_rows(root / 'summary.tsv', ['variant', 'unit', 'n', 'operation', 'median_ns_op',
                    'q1_ns_op', 'q3_ns_op', 'iqr_ns_op']) == summary, 'paired benchmark summary disagrees with raw rows')
    for name, h in files.items():
        copy_checked(s.regular(root, name), attach / name, h, s)
    copy_checked(manifest, attach / 'original-SHA256SUMS', args.benchmark_sums_sha256, s)
    for name, body in raw_copies.items():
        put(attach / name, body)
    attachment = {p.relative_to(attach).as_posix(): s.sha(p) for p in attach.rglob('*') if p.is_file()}
    write_sums(attach, attachment)
    return projected, candidate_stats, {'variant': 'candidate', 'round': 2, 'batches_per_operation': 7,
        'paired_processes_per_variant': 4, 'paired_batches': len(raw), 'paired_raw_sha256': files['paired.tsv'],
        'attachment_sha256sums_sha256': s.sha(attach / 'SHA256SUMS')}


def match_lines(raw, exact, label):
    require(raw.decode('utf-8', errors='replace').splitlines().count(exact) == 1,
            f'{label}: missing or repeated expected result')


def relocation_evidence(args, s, payloads, a_sha, anchor_sha, private, compiler):
    root = args.relocation.resolve(strict=True)
    output = input_file(args.relocation_log).read_bytes()
    require(digest(output) == s.pin(args.relocation_log_sha256), 'relocation completion log pin mismatch')
    legacy = args.legacy_relocation_receipt is not None
    if legacy:
        old = input_file(args.legacy_relocation_receipt)
        require(a_sha == OLD_ARCHIVE and s.sha(old) == OLD_RECEIPT,
                'historical relocation compatibility needs the pinned old release only')
        install = 'moved'
        labels = SHARED[:-1]
        controls = {'process': 'examples.log', 'http_core': 'examples.log',
            **{kind: f'extra-consumers/{kind}.log' for kind in labels[1:]}}
    else:
        install, labels = 'install', SHARED
        controls = {label: label + '.log' for label in ('process', *labels)}
        require(output.decode('utf-8', errors='replace').splitlines()[-1:] == [f'PASS relocation sha256={a_sha}'],
                'relocation did not report completion for this exact tar')
        require(s.regular(root, 'sdk.txt').read_text().splitlines() == [compiler, s.TRIPLE], 'wrong relocation SDK')
    # Compare installed identity files (including packaged .cjo and consumer
    # sources) against the tar, not against relative links or bootstrap output.
    for name, h in payloads.items():
        require(s.sha(s.regular(root, install + '/' + name)) == h, f'relocated archive member differs: {name}')
    for label in ('process', *labels):
        expected = 'PASS linux-process' if label == 'process' else f"PASS {label.replace('_', '-')}"
        raw = s.regular(root, controls[label]).read_bytes()
        match_lines(raw, expected, label)
        if not legacy:
            match_lines(output, expected, 'relocation stdout')
        put(private / 'relocation' / f'{label}.log', raw)
    library_rel = install + '/' + LIB
    loaded_path = str(s.regular(root, library_rel))
    loader_targets, artifacts = {}, {}
    for label in labels:
        if legacy:
            prefix = 'examples.log' if label == 'http_core' else f'extra-consumers/{label}.loaded'
        else:
            prefix = f'{label}.loaded'
            match_lines(output, f'loaded {label}={LIB}', 'relocation stdout')
        raw = s.regular(root, prefix).read_bytes()
        found = re.findall(rb'^\s*liboros\.so => (/.+?) \(0x[0-9a-fA-F]+\)$', raw, re.MULTILINE)
        require(found == [os.fsencode(loaded_path)], f'{label}: loader did not resolve the archived shared library')
        rel = f'relocation/{label}.loaded'
        put(private / rel, raw)
        loader_targets[rel] = {'relative': library_rel, 'absolute_sha256': digest(found[0])}
        if not legacy:
            dynamic = s.regular(root, f'{label}.dynamic').read_bytes()
            require(re.search(rb'\(NEEDED\)\s+Shared library: \[liboros\.so\]', dynamic), f'{label}: missing shared ELF dependency')
            put(private / 'relocation' / f'{label}.dynamic', dynamic)
    if not legacy:
        for label in ('process', *labels):
            exe = s.regular(root, f'target/{label}/release/bin/main')
            with exe.open('rb') as stream:
                require(stream.read(6) == b'\x7fELF\x02\x01', f'{label}: relocated executable missing ELF')
            artifacts[label] = s.sha(exe)
            build = s.regular(root, f'{label}-build.log').read_bytes()
            require(build.strip(), f'{label}: empty build log')
            put(private / 'relocation' / f'{label}-build.log', build)
        copy_checked(s.regular(root, 'sdk.txt'), private / 'relocation/sdk.txt', s.sha(root / 'sdk.txt'), s)
    else:
        for label in labels[1:]:
            raw = s.regular(root, f'extra-consumers/{label}-build.log').read_bytes()
            require(raw.strip(), f'{label}: empty historical build log')
            put(private / 'relocation' / f'{label}-build.log', raw)
    copy_checked(s.regular(root, library_rel), private / library_rel, payloads[LIB], s)
    put(private / 'relocation/output.log', output)
    files = {p.relative_to(private).as_posix(): s.sha(p) for p in private.rglob('*') if p.is_file()}
    index = {'archive_sha256': a_sha, 'anchor_sha256': anchor_sha, 'files': files, 'loader_targets': loader_targets}
    index_path = private / 'evidence-index.json'
    put(index_path, json_bytes(index))
    return ([f"{label.replace('_', '-')}: supplied combined liboros.so" for label in labels] +
            ['linux-process: supplied static Linux archive'], s.sha(index_path), artifacts)


def assemble(args, stage):
    s = module(input_file(args.checker), 'trusted_signoff_check')
    run, checkout, tools = (p.resolve(strict=True) for p in (args.run, args.checkout, args.tools))
    anchor = s.regular(run, 'release-anchor.json')
    h = s.sha(anchor)
    require(h == s.pin(args.anchor_sha256), 'release anchor pin mismatch')
    inv = {g: s.sums(s.regular(run, f'{g}/sources.sha256')) for g in s.GATES}
    verifier, exporter = s.release_tools(tools, inv, args.exporter_sha256, args.current)
    d, p, q = (run / g for g in s.GATES)
    verifier.verify(d, p, q, anchor)
    require(verifier.inputs.frozen_inventories(checkout) == s.read_json(anchor)['inventories'], 'checkout differs from frozen anchor')
    for name, h_source in (inv['daily'] | inv['packaging-a']).items():
        require(s.sha(s.regular(checkout, name)) == h_source, f'checkout source changed: {name}')
    target, compiler = s.release_target(run, args.current)
    if args.current:
        require(not args.legacy_relocation_receipt, 'current release requires fresh relocation')
        require(s.sha(s.regular(checkout, 'scripts/release_export.py')) == args.exporter_sha256,
                'exporter differs from checkout')
    for gate in s.GATES:
        require((run / gate / 'platform.txt').read_text().strip() == 'Linux x86_64' and
                (run / gate / 'sdk.txt').read_text().splitlines() == [compiler, s.TRIPLE], 'unmeasured release target')
    archive = input_file(args.archive)
    archive_sha = s.pin(args.archive_sha256)
    require(s.sha(archive) == archive_sha, 'candidate archive pin mismatch')
    name = s.relative(args.archive.name)
    require(name.endswith('.tar'), 'candidate archive expects a tar basename')
    art = s.sums(s.regular(p, 'artifacts.sha256'))
    payloads = s.archive_projection(archive, exporter, p, inv['packaging-a'], art, current=args.current)
    public, attach, private = (stage / n for n in ('public', 'benchmark-evidence', 'private-evidence'))
    for directory in (public, attach, private):
        directory.mkdir()
    bench, metrics, paired = bench_evidence(args, s, payloads, archive_sha, attach, compiler)
    consumers, relocation_index, relocated_executables = relocation_evidence(
        args, s, payloads, archive_sha, h, private, compiler)
    capture = {**{n: s.sha(s.regular(run, n)) for n in (*s.PROJECTIONS, 'packaging-b/sources.sha256',
                'packaging-b/artifacts.sha256', *(f'{g}/{r}' for g, r in s.RECEIPTS.items()))}, 'release-anchor.json': h}
    prefix = 'scripts/' if args.current else ''
    receipt = {'archive': {'name': name, 'sha256': archive_sha, 'bytes': archive.stat().st_size, 'regular_members': len(payloads)},
        'baseline': BASE, 'target': target, 'passed': s.production_counts(d), 'witness_digests': capture,
        'tools': {**HARNESS, prefix + 'release_export.py': args.exporter_sha256,
                  prefix + 'release_runner.py': s.sha(s.regular(checkout, prefix + 'release_runner.py'))},
        'benchmark_raw_sha256': digest(bench), 'median_ns_per_operation': metrics, 'benchmark_projection': paired,
        'relocated_consumers': consumers, 'relocation_evidence_index_sha256': relocation_index,
        'relocated_executable_sha256': relocated_executables}
    if args.current:
        receipt['schema'] = s.CURRENT
    copy_checked(archive, public / name, archive_sha, s)
    for src, dst in s.PROJECTIONS.items():
        require(not (public / dst).exists(), 'archive collides with public sidecar')
        copy_checked(s.regular(run, src), public / dst, capture[src], s)
    put(public / 'benchmark.tsv', bench)
    receipt_body = json_bytes(receipt)
    put(public / 'receipt.json', receipt_body)
    write_sums(public, {**{dst: capture[src] for src, dst in s.PROJECTIONS.items()}, name: archive_sha,
                        'benchmark.tsv': digest(bench), 'receipt.json': digest(receipt_body)})
    return digest(receipt_body), relocation_index, paired['attachment_sha256sums_sha256']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('checker','run','tools','checkout','archive','benchmark','relocation','relocation-log','out'):
        parser.add_argument('--' + name, type=Path, required=True)
    for name in ('anchor-sha256','exporter-sha256','archive-sha256','benchmark-sums-sha256','relocation-log-sha256'):
        parser.add_argument('--' + name, required=True)
    parser.add_argument('--current', action='store_true', help='D-064 layout and measured Daily SDK (receipt v2)')
    parser.add_argument('--legacy-relocation-receipt', type=Path, help='old audited envelope only; unavailable for new candidates')
    args = parser.parse_args()
    try:
        os.umask(0o077)
        parent = args.out.parent.resolve(strict=True)
        out = parent / args.out.name
        require(not out.is_relative_to(args.checkout.resolve(strict=True)), 'output must be outside the frozen checkout')
        require(not out.exists() and not out.is_symlink(), 'output already exists')
        with tempfile.TemporaryDirectory(prefix='.oros-envelope-', dir=parent) as path:
            stage = Path(path) / 'envelope'
            stage.mkdir()
            pins = assemble(args, stage)
            # Reserve exactly once; the checks above never create a partial public directory.
            out.mkdir(mode=0o700)
            for entry in stage.iterdir():
                entry.rename(out / entry.name)
        print(f'{pins[0]}  public/receipt.json')
        print(f'{pins[1]}  private-evidence/evidence-index.json')
        print(f'{pins[2]}  benchmark-evidence/SHA256SUMS')
    except (ValueError, OSError, KeyError, TypeError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f'Cannot assemble envelope: {error.strerror if isinstance(error, OSError) else error}\n')


if __name__ == '__main__':
    main()
