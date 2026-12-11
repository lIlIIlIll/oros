"""Exercise pinned Cangjie benchmark fixtures using Oros binary packages.

The selected invocations qualify runnable inputs and correctness preflights;
these per-case smoke timings are not the paired performance gate.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import re
import subprocess

from installed_probe import InstalledProbe, build, invoke, migrate


CASES = {
    'bench_algorithms.cj': 'AlgorithmOptimizationBenchmarks.jsonPathViewFirst',
    'bench_fastjson2_compare.cj': 'Fastjson2CompareBenchmarks.parseAstYjsonReflectPerson',
    'bench_json_comprehensive.cj': 'ComprehensiveJsonCompareBenchmarks.yjsonAstParsePerson',
    'bench_stdx_compare.cj': 'StdxCompareBenchmarks.parseAstYjsonPerson',
    'bench_stream_protocol.cj': 'StreamProtocolBenchmarks.decodePersonChunk64',
    'bench_t9_throughput.cj': 'T9ThroughputBench.t9_1_1_primitiveSerialize',
    'bench_yjson.cj': 'YJsonBenchmarks.encodeCodecUInt64',
}
LIFECYCLE = 'bench_document_lifecycle.cj'
LIFECYCLE_SUPPORT = ('bench_fixtures.cj', 'bench_fixed_work.cj', 'bench_pure_direct.cj')


IO_BRIDGES = '''package qualification_benchmarks

import oros.bytes.ByteView
import oros.json.{YJsonByteArrayInputStream, YJsonMemoryOutputStream}
import oros.io.{Reader, Writer}
import std.io.{InputStream, OutputStream}

// Only the independent stdx comparator receives std.io endpoints.
class StdxProbeInput <: InputStream {
    let input: Reader
    init(input: Reader) { this.input = input }
    init(text: String) { input = YJsonByteArrayInputStream(text) }
    init(bytes: Array<Byte>) { input = YJsonByteArrayInputStream(bytes) }
    public func read(buffer: Array<Byte>): Int64 { input.read(buffer) }
}

class StdxProbeOutput <: OutputStream {
    let output = YJsonMemoryOutputStream()
    public func write(bytes: Array<Byte>): Unit { let _ = output.write(ByteView(bytes)) }
    public func flush(): Unit { output.flush() }
    func toByteArray(): Array<Byte> { output.toByteArray() }
    func toUtf8String(): String { output.toUtf8String() }
}

class StdxBorrowedOutput <: OutputStream {
    let output: Writer
    init(output: Writer) { this.output = output }
    public func write(bytes: Array<Byte>): Unit {
        if (output.write(ByteView(bytes)) != bytes.size) {
            throw Exception("unexpected short write in benchmark memory sink")
        }
    }
    public func flush(): Unit {}
}
'''


def migrate_io(filename, text):
    if filename in ('bench_stdx_compare.cj', 'bench_json_comprehensive.cj'):
        text = re.sub(r'(decodeStdxFromStream<[^\n]+?\()YJsonByteArrayInputStream\(', r'\1StdxProbeInput(', text)
        text = re.sub(r'let out = YJsonMemoryOutputStream\(\)(\n\s*encodeStdxToStream)', r'let out = StdxProbeOutput()\1', text)
    if filename != 'bench_stream_protocol.cj':
        return text
    text = text.replace('import oros.json.*', 'import oros.json.*\nimport oros.bytes.ByteView\nimport oros.io.{Reader, Writer}')
    text = re.sub(r'\bInputStream\b', 'Reader', text)
    text = re.sub(r'\bOutputStream\b', 'Writer', text)
    text = text.replace('public func write(value: Array<Byte>): Unit { bytes.add(all: value) }',
                        'public func write(value: ByteView): Int64 {\n'
                        '        for (i in 0..value.size) { bytes.add(value[i]) }\n'
                        '        value.size\n    }')
    text = text.replace('public func write(value: Array<Byte>): Unit {\n        count +=',
                        'public func write(value: ByteView): Int64 {\n        count +=')
    text = text.replace('for (byte in value) {\n            checksum',
                        'for (i in 0..value.size) {\n            let byte = value[i]\n            checksum')
    text = text.replace('wrappingAdd(UInt64(byte))\n        }\n    }',
                        'wrappingAdd(UInt64(byte))\n        }\n        value.size\n    }')
    text = re.sub(r'(decodeStdxFromStream<[^\n]+\()(input\.stream)\)', r'\1StdxProbeInput(\2))', text)
    return re.sub(r'(encodeStdxToStream<[^\n]+, )(input\.output)\)', r'\1StdxBorrowedOutput(\2))', text)


def populated(installed, paths, name, modules, *, extra=None, compile_option='-O2'):
    sources = {f.name: migrate_io(f.name, migrate(f.read_text(), name))
               for f in sorted(paths)}
    if extra:
        sources.update(extra)
    return installed.project(name, sources, modules, compile_option=compile_option)


def bench(project, label, filter_, *, extra_env=None, deadline=35):
    env = {**project[1], **(extra_env or {})}
    command = ('cjpm', 'bench', '--skip-build', '--no-color', '--filter', filter_)
    result = invoke((project[0], env), label, command, deadline=deadline)
    output = (result.stdout + result.stderr).decode(errors='replace')
    owner, dot, method = filter_.partition('.')
    totals = re.findall(r'PASSED: (\d+), SKIPPED: \d+, ERROR: 0\s+FAILED: 0', output)
    selected = re.search(r'(?m)^\s*\|\s*' + re.escape(method) + r'\s*\|', output) if dot else f'TCS: {owner},' in output
    if result.returncode or not totals or int(totals[-1]) < 1 or not selected:
        raise ValueError(f'{label}: selected benchmark did not execute (exit={result.returncode})')
    return output


def preflight(project, label, filter_, *, extra_env=None, deadline=75, show_output=False):
    env = {**project[1], **(extra_env or {})}
    if show_output:
        compiled = invoke(project, label + '-build', ('cjpm', 'test', '--no-run', '-j1', '--no-color'), deadline=deadline)
        if compiled.returncode:
            raise ValueError(f'{label}: test build exit={compiled.returncode}')
        binary = project[0] / 'target/release/unittest_bin' / project[0].name
        command = (binary, '--no-color', '--no-progress', '--show-all-output', f'--filter={filter_}')
    else:
        command = ('cjpm', 'test', '-j1', '--no-color', '--no-progress', '--filter', filter_, '--timeout-each=25s')
    result = invoke((project[0], env), label, command, deadline=deadline)
    if result.returncode or not re.search(rb'PASSED: 1, SKIPPED: \d+, ERROR: 0\s+FAILED: 0', result.stdout):
        raise ValueError(f'{label}: expected one passing selected preflight (exit={result.returncode})')
    return result.stdout.decode()


def compile_bench(project):
    result = invoke(project, 'bench-build', ('cjpm', 'bench', '--no-run', '-j1', '--no-color'), deadline=120)
    if result.returncode:
        raise ValueError(f'{project[0].name}: bench build exit={result.returncode}')


def borrowed(installed, runtime):
    name = 'qualification_borrowed'
    directory = runtime / 'packages/person_hotpath_probe/src'
    main = runtime / 'benchmarks/borrowed_view_baseline_main.cj'
    project = installed.project(name, {'main.cj': migrate(main.read_text(), name),
                                       'fixtures.cj': migrate((directory / 'fixtures.cj').read_text(), name)}, ('macros',))
    binary = build(project)
    modes = [f'{shape}-owned-full-{form}' for shape in ('person', 'profile', 'address') for form in ('string', 'bytes')]
    reports = {}
    for mode in modes:
        actual = invoke(project, mode, (binary, mode))
        if actual.returncode or actual.stderr or b'ns_per_op=' not in actual.stdout:
            raise ValueError(f'borrowed owned {mode}: fixed work did not finish')
        reports[mode] = actual.stdout.decode().strip()
    return reports


def native(project):
    checksums = {}
    for mode in ('pure', 'native'):
        output = bench(project, 'native-' + mode, 'NativeAccelerationBenchmarks',
                       extra_env={'YJSON_ACCEL_MODE': mode}, deadline=95)
        checksums[mode] = dict(re.findall(r'(?m)^CHECKSUM (\S+) ([0-9a-f]{16})$', output))
    if len(checksums['pure']) != 7 or checksums['pure'] != checksums['native']:
        raise ValueError('Pure and Native acceleration preflight checksums differ')
    return checksums['native']


def prepare_corpus(installed, source, corpus):
    # Discovery initializes DocumentLifecycle before the stream benchmark can
    # export these same inputs. Use the pinned typed fixtures as its producer.
    name = 'qualification_corpus_producer'
    fixture = (source / 'src/bench_fixtures.cj').read_text()
    main = '''package qualification_corpus_producer
import oros.json.*
import std.env.getCommandLine
import std.fs.File

main(): Unit {
    let destination = getCommandLine()[1]
    for ((label, count) in [("records-64k", 1024i64), ("records-1m", 16384i64)]) {
        let text = YJson.toJson(sampleLargeProfileRecords(count: count))
        File.writeTo(destination + "/" + label + ".json", unsafe { text.rawData() })
    }
}
'''
    project = installed.project(name, {'main.cj': main, 'fixtures.cj': migrate(fixture, name)}, ('macros',))
    result = invoke(project, 'generate', (build(project), corpus))
    if result.returncode or result.stderr:
        raise ValueError('unable to produce pinned lifecycle corpus')
    return {p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in corpus.glob('*.json')}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('runtime', 'combined', 'install', 'work'):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    upstream = args.runtime.resolve()
    installed = InstalledProbe(args.combined, args.install, args.work)
    bench_root = upstream / 'packages/benchmarks'
    # These fixtures qualify observable work using prebuilt Oros libraries.
    # The separately built performance callers retain their release flags.
    main_sources = (p for p in (bench_root / 'src').glob('*.cj') if p.name != LIFECYCLE)
    cangjie = populated(installed, main_sources, 'qualification_benchmarks', ('macros', 'algorithms'),
                        extra={'io_bridges.cj': IO_BRIDGES}, compile_option='-O1')
    # Keep the heavy fixed-work benchmark at -O2 without compiling or
    # initializing unrelated benchmark groups in its process.
    lifecycle_sources = (bench_root / 'src' / name for name in (LIFECYCLE, *LIFECYCLE_SUPPORT))
    lifecycle = populated(installed, lifecycle_sources, 'qualification_document_lifecycle', ('macros',))
    manifest = cangjie[0] / 'cjpm.toml'
    manifest.write_text(re.sub(r'(path-option = \[[^\n]+)(\])', r'\1, "${CANGJIE_STDX_PATH}"\2', manifest.read_text()))
    backend = populated(installed, (upstream / 'packages/backend_benchmarks/src').glob('*.cj'),
                        'qualification_backend_benchmarks',
                        ('backends', 'native_primitives', 'native_accel', 'native', 'yyjson'))
    accel = populated(installed, (upstream / 'packages/native_accel_benchmarks/src').glob('*.cj'),
                      'qualification_accel_benchmarks', ('native_primitives', 'native_accel'))
    corpus = installed.work / 'corpus'
    corpus.mkdir()
    initial_corpus = prepare_corpus(installed, bench_root, corpus)
    control = installed.work / 'control'
    control.mkdir()
    common = {'YJSON_CROSSLANG_CORPUS_DIR': str(corpus), 'YJSON_STREAM_PROTOCOL_ARTIFACT_DIR': str(corpus)}
    results = {}

    def capture(path, function, *arguments, **options):
        try:
            detail = function(*arguments, **options)
        except (ValueError, subprocess.TimeoutExpired) as exc:
            record = {'status': 'fail', 'detail': str(exc).replace(str(installed.work), '<run>')}
        else:
            record = {'status': 'pass', 'detail': detail}
        record['upstream_sha256'] = hashlib.sha256((upstream / path).read_bytes()).hexdigest()
        results[path] = record
        print(f'{record["status"].upper()} {path}', flush=True)

    def auxiliary():
        compile_bench(accel)
        return native(accel)

    def backend_compare():
        preflight(backend, 'backend-preflight', 'BackendDomContractTest.publicBackendsAgreeOnObservableFixture')
        compile_bench(backend)
        bench(backend, 'backend-dom', 'BackendDomBenchmarks.pureAstParseLifecycle')
        return 'all three semantic engines agreed on fixture; real Pure AST benchmark selected'

    def lifecycle_case():
        compile_bench(lifecycle)
        selector = 'DocumentLifecycleBenchmarks.parseStringRecords64k'
        output = bench(lifecycle, 'bench_document_lifecycle', selector, extra_env=common)
        if 'YJSON_FIXED_WORK_V1 case=parseStringRecords64k batches=200 batch_size=8' not in output.splitlines():
            raise ValueError('document lifecycle fixed-work witness missing')
        return {'selector': selector, 'batches': 200, 'batch_size': 8}

    try:
        compile_bench(cangjie)
    except (ValueError, subprocess.TimeoutExpired) as error:
        for name in (*CASES, 'bench_pure_direct.cj', 'bench_fixed_work.cj'):
            capture(f'packages/benchmarks/src/{name}', lambda: (_ for _ in ()).throw(error))
    else:
        def selected(name, method):
            output = bench(cangjie, name.removesuffix('.cj'), method, extra_env=common)
            return method + ': ' + ('explicit fixed work' if 'YJSON_FIXED_WORK_V1' in output else 'selected case')

        for name in ('bench_stream_protocol.cj', *(n for n in CASES if n != 'bench_stream_protocol.cj')):
            capture(f'packages/benchmarks/src/{name}', selected, name, CASES[name])

        def fixed_work():
            case = 'yjsonStringDecodeDeepNestedProfiles'
            (control / 'continue').write_text(case + '\n')
            env = {**common, 'YJSON_PURE_DIRECT_CASE': case, 'YJSON_PURE_DIRECT_CONTROL': str(control)}
            output = preflight(cangjie, 'fixed-work', 'ComprehensiveJsonCompareBenchmarks.pureFixedComprehensive',
                               extra_env=env, show_output=True)
            witness = f'YJSON_PURE_DIRECT_V1 case={case} operations=12800 '
            if (control / 'ready').read_text() != case + '\n' or witness not in output:
                raise ValueError('fixed-work operation or ready witness missing')
            return {'case': case, 'operations': 12800, 'ready': True}

        capture('packages/benchmarks/src/bench_fixed_work.cj', fixed_work)
        record = results['packages/benchmarks/src/bench_fixed_work.cj']
        def direct():
            if record['status'] != 'pass':
                raise ValueError('fixed-work controlled process did not pass')
            return record['detail']
        capture('packages/benchmarks/src/bench_pure_direct.cj', direct)
        for file, digest in initial_corpus.items():
            if hashlib.sha256((corpus / file).read_bytes()).hexdigest() != digest:
                raise ValueError(f'stream benchmark generated different {file}')
        (installed.work / 'corpus.json').write_text(json.dumps(initial_corpus, indent=2) + '\n')

    capture(f'packages/benchmarks/src/{LIFECYCLE}', lifecycle_case)
    with ThreadPoolExecutor(max_workers=3) as pool:
        async_results = (
            pool.submit(capture, 'benchmarks/borrowed_view_baseline_main.cj', borrowed, installed, upstream),
            pool.submit(capture, 'packages/backend_benchmarks/src/bench_backend_dom.cj', backend_compare),
            pool.submit(capture, 'packages/native_accel_benchmarks/src/bench_native_accel.cj', auxiliary),
        )
        for item in async_results:
            item.result()
    (installed.work / 'cangjie-benchmarks.json').write_text(json.dumps(results, indent=2) + '\n')
    return int(any(entry['status'] != 'pass' for entry in results.values()))


if __name__ == '__main__':
    raise SystemExit(main())
