#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
printf '%s  %s\n' ca456dccd502fa4eaa50851a64f9cc23e415e6d7210fc6c31a22a7bc14ff4733 "$here/assemble-signoff.py" | sha256sum --check --status
exec python3 -B "$here/assemble-signoff.py" replay --bundle "$here" "$@"
