#!/usr/bin/env python3
"""Build and validate the opt-in bounded-memory HTTP workloads using a loaded Daily SDK."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT / "scripts"))
from release_export import sdk_version
FIXTURE = "HttpMemoryDuplexTest.eachDirectionCarriesItsPatternWithinBothBoundsAndRetiresToEof"
OVER_CAP = "HttpMemoryDuplexTest.aViewLongerThanTheCapPublishesOnlyItsPrefixAndPreservesTheSuffix"
H1 = "Http1StreamingMemoryTest"
SHORT = f"{H1}.aShortBoundedStreamEndsAtItsExactLengthWithThePatternTotal"
TRUNCATED = f"{H1}.aTruncatedStreamFailsTheExactLengthWitness"
MISDIRECTED = f"{H1}.aMisdirectedTargetIsRefusedByTheServerSideWitness"
WRONG_ORDER = f"{H1}.anInteriorSwapWithAnUnchangedTotalFailsTheByteWitness"
STREAMS = {
    SHORT: (256 * 1024 + 1, "stream"),
    f"{H1}.stream16MiBEndsAtItsExactLengthWithThePatternTotal": (16 * 1024**2, "stream_16mib"),
    f"{H1}.stream64MiBEndsAtItsExactLengthWithThePatternTotal": (64 * 1024**2, "stream_64mib"),
}
H2 = "Http2MultiplexBenchmarkTest"
BATCHES = {1: f"{H2}.oneStreamBatch", 10: f"{H2}.tenStreamBatch", 100: f"{H2}.hundredStreamBatch"}
CONTROL = f"{H2}.hundredHttp1OwnerControl"
H2_PRESTART_STOP = "Http2MultiplexOrderingControlTest.undecidedChildrenInheritStopBeforeEnteringARequest"
FAULT_CONTROLS = {
    "Http2MultiplexOrderingControlTest.laterPreHeadersFailureWakesEarlierAwaitingChild": {
        "scenario": "later_pre_headers_failure", "earlierAwaiting": "true", "preservedOriginal": "true",
        "surfaced": "HTTP/2 :path must be an origin-form target",
    },
    "Http2MultiplexFenceControlTest.finalWindowUpdateWriteFaultRejectsTheDrainFence": {
        "scenario": "final_write_fault", "finishFailed": "false", "fenceRejected": "true",
        "fence": "HTTP/2 writer did not close gracefully: failed",
    },
}


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def build(output, jobs):
    version = subprocess.check_output(["cjc", "-v"], timeout=15)
    sdk_version(version)
    output.joinpath("sdk.txt").write_bytes(version)
    frozen = output / "source"
    core = frozen / "src/core"
    shutil.copytree(ROOT / "src/core/src", core / "src")
    shutil.copy2(ROOT / "src/core/cjpm.toml", core)
    benchmarks = frozen / "bench" / "http_core"
    benchmarks.mkdir(parents=True)
    for name in ("memory_duplex", "streaming_h1", "multiplex_h2", "multiplex_h2_control"):
        original = benchmarks / f"{name}.cj"
        shutil.copy2(HERE / original.name, original)
        shutil.copy2(original, core / "src" / "http" / f"{name}_test.cj")
    shutil.copy2(Path(__file__), benchmarks)
    (frozen / "scripts").mkdir()
    for module in ("release_export.py", "release_inputs.py", "verify_delivery.py"):
        shutil.copy2(ROOT / "scripts" / module, frozen / "scripts")
    output.joinpath("sources.sha256").write_text(
        "".join(f"{digest(path)}  {path.relative_to(frozen)}\n"
                for path in sorted(frozen.rglob("*")) if path.is_file()), encoding="utf-8")
    target = output / "target"
    with output.joinpath("build.log").open("wb") as log:
        subprocess.run(["cjpm", "test", "src/http", "--no-run", "--no-progress", "--no-color",
                        "--target-dir", str(target), "-j", str(jobs)], cwd=core, stdout=log,
                       stderr=subprocess.STDOUT, check=True, timeout=220)
    binary = target / "release" / "unittest_bin" / "oros.http"
    output.joinpath("binary.sha256").write_text(
        f"{digest(binary)}  {binary.relative_to(output)}\n", encoding="utf-8")
    return binary


def run_case(binary, output, log_name, case, rounds=None, timeout=30):
    env = os.environ.copy()
    env.pop("OROS_HTTP_BENCH", None)
    env.pop("OROS_HTTP_BENCH_ROUNDS", None)
    if rounds is not None:
        env.update(OROS_HTTP_BENCH="1", OROS_HTTP_BENCH_ROUNDS=str(rounds))
    path = output / f"{log_name}.log"
    with path.open("wb") as log:
        subprocess.run([str(binary), f"--filter={case}", "--show-all-output", "--no-color", "--no-progress",
                        f"--timeout-each={timeout}s"], cwd=output, env=env, stdout=log, stderr=subprocess.STDOUT,
                       check=True, timeout=timeout + 15)
    lines = path.read_text(encoding="utf-8").splitlines()
    method = case.rsplit(".", 1)[1]
    if sum(bool(re.match(rf"\s*\[ PASSED \] CASE: {re.escape(method)} \(", line)) for line in lines) != 1:
        raise ValueError(f"{log_name}: did not pass exactly one instance of {case}")
    kinds = ("H1_STREAM ", "HTTP2_BENCH ", "HTTP2_BASELINE ", "HTTP2_CONTROL ")
    return [line for line in lines if line.startswith(kinds)]


def record(lines, kind, expected):
    if len(lines) != 1 or not lines[0].startswith(kind + " "):
        raise ValueError(f"expected exactly one {kind} record")
    fields = [item.split("=", 1) for item in shlex.split(lines[0])[1:]]
    values = dict(fields)
    if len(fields) != len(values):
        raise ValueError(f"{kind}: duplicate fields")
    for name, value in expected.items():
        if values.get(name) != str(value):
            raise ValueError(f"{kind}: {name} is not {value}")
    return values


def verify_stream(lines, size, scenario):
    periods, tail = divmod(size, 256)
    checksum = periods * 32640 + tail * (tail - 1) // 2
    record(lines, "H1_STREAM", dict(scenario=scenario, bytes=size, checksum=checksum, expected=checksum,
                                   requests=1, reusable="true", complete="true", largestWrite=16384))


def verify_batch(lines, streams, rounds):
    checksum = sum(len(f"/{batch}/{stream}") for batch in range(2, rounds + 2) for stream in range(streams))
    values = record(lines, "HTTP2_BENCH", dict(scenario=f"streams_{streams}", concurrency=streams,
                    measuredRequests=rounds * streams, connections=1, checksum=checksum, served=(rounds + 2) * streams,
                    pendingWrites=0, pendingFlowPermits=0, activeStreams=0))
    for key, count in (("batchDurationsNs", rounds), ("latenciesNs", rounds * streams)):
        samples = [int(item) for item in values[key].split(",")]
        if len(samples) != count or any(sample < 0 for sample in samples):
            raise ValueError(f"streams_{streams}: invalid {key}")
    if not 0 < int(values["maxPendingWrites"]) <= 256:
        raise ValueError(f"streams_{streams}: invalid observed writer high-water")


def run_batches(binary, output, order, passes, rounds):
    records = []
    for streams in passes:
        case = BATCHES[streams]
        lines = run_case(binary, output, f"{order}-{streams}", case, rounds)
        verify_batch(lines, streams, rounds)
        records.extend(f"{order}\t{line}" for line in lines)
    return records


def qualify(binary, output, smoke):
    records = []
    for case in (FIXTURE, OVER_CAP, TRUNCATED, MISDIRECTED, WRONG_ORDER, BATCHES[1]):
        if run_case(binary, output, case, case):
            raise ValueError(f"{case}: unexpected workload record")
    for case, (size, scenario) in STREAMS.items():
        if smoke and case != SHORT:
            continue
        # Exact streams have a two-minute internal budget; leave time for retirement.
        lines = run_case(binary, output, case, case, timeout=30 if case == SHORT else 135)
        verify_stream(lines, size, scenario)
        records.extend(lines)
    for case, expected in FAULT_CONTROLS.items():
        lines = run_case(binary, output, expected["scenario"], case, rounds=1)
        record(lines, "HTTP2_CONTROL", expected)
        records.extend(lines)
    if run_case(binary, output, H2_PRESTART_STOP, H2_PRESTART_STOP, rounds=1):
        raise ValueError(f"{H2_PRESTART_STOP}: unexpected workload record")
    rounds = 1 if smoke else 20
    records.extend(run_batches(binary, output, "forward", (1, 10, 100), rounds))
    lines = run_case(binary, output, CONTROL, CONTROL, rounds)
    record(lines, "HTTP2_BASELINE", dict(protocol="http1", concurrency=100, requests=100,
           connections=100, checksum=20000, h2Connections=1, ratioNumerator=1, ratioDenominator=100))
    records.extend(lines)
    records.extend(run_batches(binary, output, "reverse", (100, 10, 1), rounds))
    output.joinpath("records.txt").write_text("\n".join(records) + "\n", encoding="utf-8")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("output", type=Path, help="new disk-backed directory outside the repository")
    cli.add_argument("--jobs", type=int, default=2)
    cli.add_argument("--smoke", action="store_true", help="short H1 stream and one measured H2 batch per pass")
    args = cli.parse_args()
    output = args.output.resolve()
    if output.is_relative_to(ROOT) or args.jobs < 1:
        cli.error("use an output directory outside the repository and a positive job count")
    try:
        output.mkdir(mode=0o700)
        qualify(build(output, args.jobs), output, args.smoke)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"http memory workloads: {error}", file=sys.stderr)
        return 1
    print("PASS bounded-memory HTTP workloads (functional only)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
