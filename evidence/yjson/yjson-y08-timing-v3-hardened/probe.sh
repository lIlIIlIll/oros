# Container-retirement probe shared by launch, recover and seal.
#
# Positive proof only: podman's `container exists` returns 0 for present and 1
# for absent. Any other status (125 for inaccessible storage, CLI failure, signal)
# is indeterminate and must never be read as absence. The caller supplies
# `$container` and `fail`.

container_state() {
    local rc=0
    podman container exists "$container" >/dev/null 2>&1 || rc=$?
    case $rc in
        0) printf 'present\n' ;;
        1) printf 'absent\n' ;;
        *) printf 'indeterminate:%d\n' "$rc" ;;
    esac
}

require_absent() {
    local state
    state=$(container_state)
    [[ $state == absent ]] || fail "container retirement unproven ($state)"
}
