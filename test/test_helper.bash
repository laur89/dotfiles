# shellcheck shell=bash
#
# Common setup for the bats suites; load w/ `load test_helper`.
# prov.sh is sourced, which only defines its functions & globals (see its entry
# point), so nothing gets installed.

bats_require_minimum_version 1.5.0  # for run's flags

_common_setup() {
    # shellcheck source=../prov.sh
    source "$BATS_TEST_DIRNAME/../prov.sh"
    # shellcheck disable=SC2034  # read by prov.sh functions
    TMP_DIR="$BATS_TEST_TMPDIR"
    export XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"  # e.g. prune_stale_installs' manifests
    cd "$BATS_TEST_TMPDIR" || return 1
    # helpers like is_f() check paths via `sudo test`; tests only touch their own files:
    sudo() { "$@"; }
}

# defines a function that's nested in another prov.sh function (so only exists while that one
# runs) by eval-ing its source; usage: _load_nested_fn name
_load_nested_fn() {
    local src
    src="$(sed -n "/^    $1() {/,/^    }/p" "$BATS_TEST_DIRNAME/../prov.sh")"
    [[ -n "$src" ]] || { echo "nested function [$1] not found in prov.sh" >&2; return 1; }
    eval "$src"
}
