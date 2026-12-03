#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
printf '%s  %s\n' 2c76d8b2c56d32fb4d5d47ca1ce165332910957a24dfd77a9f11b3d411e3b58d "$here/assemble-signoff.py" | sha256sum --check --status
exec python3 -B "$here/assemble-signoff.py" replay --bundle "$here" "$@"
