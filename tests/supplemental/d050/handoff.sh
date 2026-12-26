#!/usr/bin/env bash
# Run on a source tree using the pinned Daily environment; never alter the input tree.
set -euo pipefail
umask 077
if [[ $# != 2 ]]; then echo 'usage: handoff.sh SOURCE NEW_DISK_DIRECTORY' >&2; exit 2; fi
here=$(dirname "$(realpath "$0")")
root=$(realpath "$1")
mkdir -m700 -- "$2"
cd "$2"
mkdir -p tmp src/{pool,time,concurrent}
export TMPDIR=$PWD/tmp TMP=$PWD/tmp TEMP=$PWD/tmp
cp "$root/src/core/cjpm.toml" .
cp "$root/src/core/src/oros.cj" src/
for package in pool time concurrent; do
    for file in "$root/src/core/src/$package/"*.cj; do
        case ${file##*/} in *_test.cj|admission.cj) continue ;; esac
        cp "$file" "src/$package/"
    done
done
# Split the pre-fix direct return, if present. Both variants stop immediately after
# sampled() returns, outside the mutex and before the enclosing finally can run.
awk '
    /private func waitForSlot\(/ { inside = 1 }
    inside && /signal.sampled\(limit,/ {
        direct = sub(/return signal.sampled/, "let result = signal.sampled")
        selected = 1
    }
    { print }
    selected && /^            }\)$/ {
        print "            observeHandoff()"
        if (direct) print "            return result"
        injected++; selected = 0; inside = 0
    }
    END { if (injected != 1) exit 1 }
' "$root/src/core/src/pool/admission.cj" > src/pool/admission.cj
# CJPM compiles production files before the test module. Only the isolated copy
# needs the rendezvous in that first pass; leave the assertion in the test module.
{
    printf 'package oros.pool\n\nimport std.sync.{AtomicBool, SyncCounter}\n'
    sed -n '/^private let pause =/,/^}/p' "$here/handoff_test.cj" | sed 's/^private let /let /'
} > src/pool/handoff.cj
sed '/^private let pause =/,/^}/d' "$here/handoff_test.cj" > src/pool/handoff_test.cj
timeout -k 5s 120s cjpm test src/pool --timeout-each=15s --no-color --no-progress
