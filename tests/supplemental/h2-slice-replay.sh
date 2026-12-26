#!/usr/bin/env bash
#
# Independent replay for the oros.http.h2 protocol and writer slices.
#
#   bash tests/supplemental/h2-slice-replay.sh <new-empty-directory>
#
# The scratch directory must not exist. The script:
#   1. builds a throwaway CJPM project with core/src/http/h2, bytes and binary
#      plus a one-line parent package that imports it, so the pure protocol
#      slice compiles and tests without the rest of oros.http;
#   2. builds a second scratch project with the same h2 package plus the
#      connection-layer writer (`http2_write_scheduler*.cj`) and the
#      dependency sources it needs (bytes/binary/time/concurrent/io, tests stripped),
#      then runs the writer suite with the real stream implementation;
#   3. re-fetches RFC 7541 and diffs both transcribed tables against it.
#
# Step 3 needs network access; steps 1-2 are offline. Exit status is non-zero
# on any failure. Nothing is written outside the scratch directory.
set -euo pipefail

if [ $# -ne 1 ]; then
    echo "usage: bash $0 <new-empty-directory>" >&2
    exit 2
fi
out=$1
if [ -e "$out" ]; then
    echo "refusing to overwrite existing path: $out" >&2
    exit 2
fi

repo=$(cd "$(dirname "$0")/../.." && pwd)
slice="$repo/src/core/src/http/h2"
[ -d "$slice" ] || { echo "missing slice: $slice" >&2; exit 2; }

mkdir -p "$out/project/src/http/h2" "$out/rfc"
project="$out/project"

cat > "$project/cjpm.toml" <<'TOML'
[package]
  cjc-version = "1.3.0"
  name = "oros"
  version = "0.1.0"
  output-type = "static"
TOML
printf 'package oros\n' > "$project/src/oros.cj"
cat > "$project/src/http/api.cj" <<'CJ'
package oros.http

import oros.http.h2.Http2Limits

/* Compile-time proof that only the direct parent may import the slice. */
public func http2DefaultFrameLimit(): UInt32 { Http2Limits().maxFrameSize }
CJ
cp "$slice"/*.cj "$project/src/http/h2/"
copy_foundations() {
    local dest=$1 pkg
    shift
    for pkg in "$@"; do
        mkdir -p "$dest/src/$pkg"
        cp "$repo/src/core/src/$pkg"/*.cj "$dest/src/$pkg/"
        rm -f "$dest/src/$pkg"/*_test.cj
    done
}
copy_foundations "$project" bytes binary

echo "== building and testing the isolated slice"
(cd "$project" && cjpm test --no-progress)

echo "== building and testing the connection-layer writer"
writer="$out/writer"
mkdir -p "$writer/src/http/h2"
cat > "$writer/cjpm.toml" <<'TOML'
[package]
  cjc-version = "1.3.0"
  name = "oros"
  version = "0.1.0"
  output-type = "static"
TOML
printf 'package oros\n' > "$writer/src/oros.cj"
copy_foundations "$writer" bytes binary time concurrent io
cp "$slice"/*.cj "$writer/src/http/h2/"
printf 'package oros.http\n' > "$writer/src/http/api.cj"
cp "$repo/src/core/src/http/http2_write_scheduler.cj" "$writer/src/http/"
cp "$repo/src/core/src/http"/{http2_outbound_limits,http2_write_cutoff,http2_stream_ending}.cj \
    "$repo/src/core/src/http"/{client_configuration_fence,server_generation,assembly_error,retirement_failure}.cj "$writer/src/http/"

(cd "$writer" && cjpm build)

# The writer itself must compile alone. Its END_STREAM regression also needs
# the real stream, flow controller and cancellation path from the parent.
integration="$out/writer-integration"
mkdir "$integration"
cp "$repo/src/core/cjpm.toml" "$integration/"
cp -R "$repo/src/core/src" "$integration/"
(
    cd "$integration"
    # Keep the child package's test-only flow-control accessors enabled.
    find src/http -maxdepth 1 -name '*_test.cj' ! -name 'http2_write_scheduler_test.cj' -delete
    cjpm test src/http src/http/h2 --no-progress --no-color --timeout-each=30s | tee writer.log
    grep -Fq 'TCS: Http2WriteSchedulerTest,' writer.log
    grep -Eq 'PASSED: [1-9][0-9]*, SKIPPED: 0, ERROR: 0' writer.log
)

echo "== re-checking RFC 7541 tables"
curl -fsS --max-time 60 https://www.rfc-editor.org/rfc/rfc7541.txt -o "$out/rfc/rfc7541.txt"
python3 - "$out/rfc/rfc7541.txt" "$slice" <<'PY'
import json, re, sys

rfc_path, slice_dir = sys.argv[1], sys.argv[2]
lines = open(rfc_path, encoding="utf-8").read().splitlines()

# Appendix B: symbol, code as hex, len.
huff = {}
started = False
for line in lines:
    if "Appendix B.  Huffman Code" in line:
        started = True
    if not started:
        continue
    m = re.match(r"\s*(?:.*\(\s*(\d+)\)|(EOS))\s+\|([01|]+)\s+([0-9a-f]+)\s+\[\s*(\d+)\]", line)
    if m:
        num, eos, _, hx, ln = m.groups()
        huff[256 if eos else int(num)] = (int(hx, 16), int(ln))

# Appendix A: index, header name, header value.
static = {}
started = False
for line in lines:
    if "Table 1: Static Table Entries" in line:
        break
    if "Appendix A.  Static Table Definition" in line:
        started = True
    if not started:
        continue
    m = re.match(r"\s*\|\s*(\d+)\s*\|\s*(\S+)\s*\|\s*([^|]*?)\s*\|\s*$", line)
    if m:
        static[int(m.group(1))] = (m.group(2), m.group(3).strip())

assert len(huff) == 257, f"parsed {len(huff)} Huffman rows"
assert len(static) == 61, f"parsed {len(static)} static rows"

huff_src = open(f"{slice_dir}/hpack_huffman.cj", encoding="utf-8").read()
codes = [int(x, 16) for x in re.findall(
    r"0x([0-9a-fA-F]+)u32", re.search(
        r"HpackHuffmanCodes: Array<UInt32> = \[(.*?)\]", huff_src, re.S).group(1))]
lens = [int(x) for x in re.findall(
    r"(\d+)u8", re.search(
        r"HpackHuffmanLengths: Array<UInt8> = \[(.*?)\]", huff_src, re.S).group(1))]
assert len(codes) == 257 and len(lens) == 257, "in-tree Huffman lengths differ"
bad = [i for i in range(257) if (codes[i], lens[i]) != huff[i]]
assert not bad, f"Huffman mismatches at {bad[:8]}"

core_src = open(f"{slice_dir}/hpack_core.cj", encoding="utf-8").read()
names = re.findall(r'"([^"]*)"', re.search(
    r"HpackStaticNames: Array<String> = \[(.*?)\n\]", core_src, re.S).group(1))
values = re.findall(r'"([^"]*)"', re.search(
    r"HpackStaticValues: Array<String> = \[(.*?)\n\]", core_src, re.S).group(1))
assert len(names) == 61 and len(values) == 61, "in-tree static table lengths differ"
bad = [i for i in range(61) if (names[i], values[i]) != static[i + 1]]
assert not bad, f"static table mismatches at {bad[:8]}"

print(json.dumps({
    "huffman_rows": len(huff), "static_rows": len(static),
    "huffman_mismatches": 0, "static_mismatches": 0}, sort_keys=True))
PY

echo "PASS h2 slice"
