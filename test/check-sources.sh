#!/usr/bin/env bash
#
# Checks that the external sources prov.sh installs from still resolve, without
# installing anything:
#   - third-party apt repos & their keys can be set up (via prov.sh's own logic);
#   - every apt package prov.sh installs has an installation candidate;
#   - every git forge release asset pattern matches an asset of the release
#     prov.sh would pick (honouring GIT_RLS_MIN_AGE_DAYS); also lists assets
#     that can't be checksum-verified.
#
# if $INVENTORY_DIR is set, the resolved sources are also written there for
# test/scan-advisories.sh:
#   - codename      - debian testing's codename;
#   - apt-src.txt   - source package names of installable apt packages;
#   - git-assets.tsv - [url, checksum, prov.sh:line] of resolved release assets.
#
# It modifies apt config, so the checks only run inside a disposable
# debian:testing container: without args a container is started via
# podman/docker; CI runs this w/ --in-container from within a container job.
#
# GitHub API requests are authenticated w/ $GITHUB_TOKEN; locally it's
# resolved from netrc (same as prov.sh does), falling back to `gh auth token`.
#
# usage: check-sources.sh [--in-container] [apt] [git]   (default: all checks)

set -o pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly REPO="${SELF_DIR%/*}"
readonly IMAGE='docker.io/library/debian:testing'
# uncommented calls of git release fetching functions; groups: 2 - function name, 3 - args
readonly GIT_CALL_RGX='^([^#]*[[:space:](])?(install_bin_from_git|install_from_git|fetch_extract_tarball_from_git|fetch_release_from_git)[[:space:]]+(.*)$'

declare -a FAILURES NO_CHKSUM
SKIPPED=0
WORK_DIR=''


run_in_container() {
    local engine

    engine="$(command -v podman || command -v docker)" || { echo "podman or docker required" >&2; exit 1; }
    if [[ -z "$GITHUB_TOKEN" ]] && command -v getnetrc >/dev/null; then
        GITHUB_TOKEN="$(getnetrc curl@ghapi.com)" && GITHUB_TOKEN="${GITHUB_TOKEN#*:}"  # netrc entry is in user:token form
    fi
    if [[ -z "$GITHUB_TOKEN" ]] && command -v gh >/dev/null; then
        GITHUB_TOKEN="$(gh auth token 2>/dev/null)"
    fi
    [[ -z "$GITHUB_TOKEN" ]] && echo "WARN: no GitHub token found, API requests are rate-limited" >&2
    export GITHUB_TOKEN

    "$engine" pull -q "$IMAGE" >/dev/null || echo "WARN: pulling [$IMAGE] failed, going w/ cached one" >&2
    # note env vars are passed by name, keeping the token out of argv;
    # explicit --user, as e.g. podman might be configured w/ userns=keep-id:
    local -a inv_opts
    if [[ -n "$INVENTORY_DIR" ]]; then
        mkdir -p -- "$INVENTORY_DIR" || exit 1
        inv_opts=(-v "$(realpath -- "$INVENTORY_DIR"):/inventory" -e INVENTORY_DIR=/inventory)
    fi
    exec "$engine" run --rm --user 0:0 -e GITHUB_TOKEN -e GIT_RLS_MIN_AGE_DAYS "${inv_opts[@]}" \
        -v "$REPO:/repo:ro" "$IMAGE" /repo/test/check-sources.sh --in-container "$@"
}


section() {
    if [[ "$GITHUB_ACTIONS" == true ]]; then
        echo "::group::$1"
    else
        printf '\n=== %s ===\n' "$1"
    fi
}


section_end() {
    [[ "$GITHUB_ACTIONS" == true ]] && echo '::endgroup::'
}


fail_check() {
    FAILURES+=("$1")
    echo "FAIL: $1" >&2
}


# install deps & configure apt the same way prov.sh would
prepare_container() {
    export DEBIAN_FRONTEND=noninteractive

    # image's default sources first, as https sources need ca-certificates:
    apt-get -qq update && apt-get -qq install --no-install-recommends \
            ca-certificates curl wget jq gpg sudo gawk findutils >/dev/null \
        || { echo "installing deps failed" >&2; exit 1; }

    rm -f /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list
    # binary packages only; no need for deb-src:
    sed 's/^Types:.*/Types: deb/' "$REPO/config_files/apt_conf/debian.sources" > /etc/apt/sources.list.d/debian.sources
    install -m644 "$REPO/config_files/apt_conf/00-main.pref" /etc/apt/preferences.d/
    WORK_DIR="$(mktemp -d)"
}


# echo tokens of a prov.sh call's args (shell quoting honoured), up to the
# first '||', '&&', ';' or comment.
#
# $1 - call text following the function name
tokenize() {
    local rest="$1" out t
    local -a tokens

    rest="${rest%%)\"*}"  # dir="$(fun args)" || ...  form
    # xargs as opposed to eval, to tokenize w/o executing anything;
    # 2nd attempt w/o trailing comment, as it might contain unbalanced quotes:
    out="$(xargs printf '%s\n' <<< "$rest" 2>/dev/null)" \
        || out="$(sed -E 's/[[:space:]]+#.*$//' <<< "$rest" | xargs printf '%s\n' 2>/dev/null)" \
        || return 1
    mapfile -t tokens <<< "$out"

    for t in "${tokens[@]}"; do
        [[ "$t" == '||' || "$t" == '&&' || "$t" == ';' || "$t" == '#'* ]] && break
        [[ -n "$t" ]] && printf '%s\n' "$t"
    done
    return 0
}


# whether any token is a positional param or array expansion, ie a call
# from a wrapper function we can't resolve statically
is_dynamic() {
    local t
    for t; do
        [[ "$t" =~ ^\$(\{?[0-9@*]|\{[A-Za-z_]+\[[@*]\]\}) ]] && return 0
    done
    return 1
}


check_apt_sources() {
    local out

    section 'third-party apt sources'
    setup_additional_apt_keys_and_sources
    out="$(apt-get update 2>&1)" || fail_check "apt-get update failed"
    if grep -E '^(E|W|Err):' <<< "$out"; then
        fail_check "apt-get update reported errors/warnings, see above"
    fi
    section_end
}


# package lists of install_from_repo(), collected by running it w/ stubs
_collect_repo_blocks() (
    set -o noglob
    exe() { :; }
    confirm() { return 0; }
    is_native() { return 0; }
    install_block() {
        local opt OPTIND
        while getopts 'f' opt; do :; done
        shift "$((OPTIND-1))"
        # shellcheck disable=SC2086  # splitting intended
        printf '%s\n' $1
    }
    install_from_repo
)


# package lists of literal install_block calls elsewhere, collected from the source text
_collect_literal_blocks() {
    local line lineno acc t out
    local -a tokens
    local -
    set -o noglob

    lineno=0
    while IFS= read -r line; do
        (( lineno++ ))
        if [[ -n "$acc" ]]; then  # inside a multi-line quoted list
            acc+=" $line"
            [[ "$line" == *"'"* ]] || continue
            line="$acc"
            acc=''
        else
            [[ "$line" =~ ^[^#]*install_block[[:space:]]+(.*)$ ]] || continue
            line="${BASH_REMATCH[1]}"
            t="${line//[^\']/}"
            if [[ "${#t}" -eq 1 ]]; then
                acc="$line"
                continue
            fi
        fi

        out="$(tokenize "$line")" || { echo "WARN: couldn't parse install_block call @ prov.sh:$lineno" >&2; continue; }
        mapfile -t tokens <<< "$out"
        [[ "${tokens[0]}" == -f ]] && tokens=("${tokens[@]:1}")
        if [[ -z "${tokens[0]}" || "${tokens[0]}" == *'$'* ]]; then
            (( SKIPPED++ ))
            continue
        fi
        # shellcheck disable=SC2086  # splitting intended
        printf '%s\n' ${tokens[0]}
    done < "$REPO/prov.sh"
}


check_apt_pkgs() {
    local pkg avail
    local -a pkgs plain unavail installable

    section 'apt packages'
    _collect_repo_blocks > "$WORK_DIR/pkgs"
    _collect_literal_blocks >> "$WORK_DIR/pkgs"  # not in a pipe, as it counts $SKIPPED
    mapfile -t pkgs < <(sed 's|//.*||' "$WORK_DIR/pkgs" | sort -u)
    mapfile -t plain < <(printf '%s\n' "${pkgs[@]}" | grep -v /)

    echo "checking ${#pkgs[@]} packages..."
    # single apt-cache call for packages w/o target release, as per-package calls are slow;
    # same criteria as prov.sh's is_apt_pkg_avail(), which is used for the rest:
    avail="$(apt-cache -qq policy "${plain[@]}" 2>/dev/null \
        | awk '/^[^ ]/ {p = $1; sub(/:$/, "", p)}  /^  Candidate:/ && $2 != "(none)" {print p}')"
    for pkg in "${pkgs[@]}"; do
        if { [[ "$pkg" == */* ]] && is_apt_pkg_avail "$pkg"; } \
                || { [[ "$pkg" != */* ]] && grep -qxF -- "$pkg" <<< "$avail"; }; then
            installable+=("${pkg%%/*}")
        else
            unavail+=("$pkg")
        fi
    done
    [[ "${#unavail[@]}" -eq 0 ]] || fail_check "apt packages w/o installation candidate: ${unavail[*]}"
    [[ -n "$INVENTORY_DIR" ]] && _write_src_pkgs "${installable[@]}"
    section_end
}


# write source package names of given (installable) binary packages into the
# inventory; note apt-cache show fails outright if any of them is unknown.
_write_src_pkgs() {
    [[ "$#" -eq 0 ]] && return 0
    apt-cache show --no-all-versions -- "$@" \
        | awk '/^Package:/ {p = $2}  /^Source:/ {s = $2}
               /^$/ {if (p) print (s ? s : p); p = s = ""}  END {if (p) print (s ? s : p)}' \
        | sort -u > "$INVENTORY_DIR/apt-src.txt" \
        || fail_check "writing source packages into the inventory failed"
}


# run given prov.sh git call w/ downloads & installation stubbed out;
# writes [url<TAB>checksum] to fd 3 if asset was resolved.
_resolve_git_call() (
    _fetch_release_common() {  # keep opts in sync w/ the real one
        local opt OPTIND c
        while getopts 'UsDSf:n:c:' opt; do
            [[ "$opt" == c ]] && c="$OPTARG"
        done
        shift "$((OPTIND-1))"
        printf '%s\t%s\n' "$3" "${c:-none}" >&3
        echo /dev/null
    }
    install_file() { return 0; }
    "$@" >/dev/null
)


check_git_releases() {
    local line lineno fun args out res url chksum
    local -a tokens

    section "git release assets (min release age: ${GIT_RLS_MIN_AGE_DAYS} days)"
    GIT_RLS_LOG="$WORK_DIR/git-rls.log"  # empty, ie nothing is considered installed
    : > "$GIT_RLS_LOG"

    lineno=0
    while IFS= read -r line; do
        (( lineno++ ))
        [[ "$line" =~ $GIT_CALL_RGX ]] || continue
        fun="${BASH_REMATCH[2]}"
        args="${BASH_REMATCH[3]}"

        out="$(tokenize "$args")" || { fail_check "couldn't parse $fun call @ prov.sh:$lineno"; continue; }
        mapfile -t tokens <<< "$out"
        if is_dynamic "${tokens[@]}"; then
            (( SKIPPED++ ))
            continue
        fi

        res="$(_resolve_git_call "$fun" "${tokens[@]}" 3>&1 2>"$WORK_DIR/stderr")"
        if [[ -z "$res" ]]; then
            fail_check "prov.sh:$lineno [$fun ${tokens[*]}] didn't resolve"
            grep -v -- '-->' "$WORK_DIR/stderr" | tail -n3 | sed 's/^/        /' >&2
            continue
        fi
        IFS=$'\t' read -r url chksum <<< "$res"
        echo "ok   prov.sh:$lineno  ${url##*/}  [${chksum%%:*}]"
        [[ "$chksum" == none ]] && NO_CHKSUM+=("$url")
        [[ -n "$INVENTORY_DIR" ]] && printf '%s\t%s\t%s\n' "$url" "$chksum" "prov.sh:$lineno" >> "$INVENTORY_DIR/git-assets.tsv"
    done < "$REPO/prov.sh"
    section_end
}


summary() {
    local i

    {
        echo "## prov.sh source check"
        echo
        if [[ "${#FAILURES[@]}" -eq 0 ]]; then
            echo "All sources resolved."
        else
            echo "### Failures"
            for i in "${FAILURES[@]}"; do echo "- $i"; done
        fi
        echo
        echo "### Assets without checksum (${#NO_CHKSUM[@]})"
        for i in "${NO_CHKSUM[@]}"; do echo "- $i"; done
        echo
        echo "_${SKIPPED} dynamic calls (from wrapper functions or w/ variable args) skipped._"
    } | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"

    [[ "${#FAILURES[@]}" -eq 0 ]]
}


main() {
    local checks

    if [[ "$1" != --in-container ]]; then
        run_in_container "$@"
    fi
    shift
    [[ -f /.dockerenv || -f /run/.containerenv ]] || { echo "refusing to modify apt config outside a container" >&2; exit 1; }
    checks=" ${*:-apt git} "

    prepare_container
    if [[ -n "$INVENTORY_DIR" ]]; then
        mkdir -p -- "$INVENTORY_DIR" && INVENTORY_DIR="$(realpath -- "$INVENTORY_DIR")" || exit 1
        : > "$INVENTORY_DIR/git-assets.tsv"
        (. /etc/os-release && echo "$VERSION_CODENAME") > "$INVENTORY_DIR/codename"
    fi
    # shellcheck source=../prov.sh
    source "$REPO/prov.sh" || exit 1  # functions only, see its entry point

    if [[ "$checks" == *' apt '* ]]; then
        check_apt_sources
        check_apt_pkgs
    fi
    [[ "$checks" == *' git '* ]] && check_git_releases
    summary
}

main "$@"
