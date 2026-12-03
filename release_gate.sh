#!/usr/bin/env bash
# Sourced only after the gate verifies the source snapshot.

require_scenario_pass() {
    local scenario=$1 log=$2 count
    count=$(LC_ALL=C grep -aFxc -- "PASS $scenario" "$log") || return 1
    [[ $count == 1 ]]
}

expect_compile_rejection() {
    local code=0
    "$@" || code=$?
    if ((code == 1)); then
        return 0
    fi
    printf '[runner] expected compiler rejection (exit 1), got exit %d\n' "$code" >&2
    return 1
}
