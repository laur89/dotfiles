#!/usr/bin/env bats
#
# Unit tests for prov.sh's installation helpers.
#
# usage: bats test/   (all suites)
#
# shellcheck disable=SC2034  # globals set here are read by the prov.sh functions under test

load test_helper

setup() {
    _common_setup
}


#--- _var_expand ---

@test "_var_expand: expands all placeholders in file" {
    printf '%s\n' 'u={USER_PLACEHOLDER} id={UID_PLACEHOLDER}' '{USER_PLACEHOLDER}{USER_PLACEHOLDER}' > in

    run _var_expand in
    [ "$status" -eq 0 ]
    [ "$output" = "u=$USER id=$EUID"$'\n'"$USER$USER" ]
}

@test "_var_expand: reads stdin if no file given" {
    run _var_expand <<< 'x@{USER_PLACEHOLDER}-{UID_PLACEHOLDER}.service'
    [ "$output" = "x@$USER-$EUID.service" ]
}


#--- _var_expand_install ---

@test "_var_expand_install: installs expanded file w/ given perms" {
    echo 'user={USER_PLACEHOLDER}' > in

    run _var_expand_install -T -m600 in out
    [ "$status" -eq 0 ]
    [ "$(<out)" = "user=$USER" ]
    [ "$(stat -c %a out)" = 600 ]
    [ -z "$(find . -name '.expand-install-*')" ]  # tmpfile cleaned up
}

@test "_var_expand_install: installs into existing dest dir under input's name" {
    echo '{USER_PLACEHOLDER}' > in
    mkdir dest

    run _var_expand_install in dest
    [ "$status" -eq 0 ]
    [ "$(<dest/in)" = "$USER" ]
}

@test "_var_expand_install: -T refuses a dir dest" {
    echo x > in
    mkdir dest

    run _var_expand_install -T in dest
    [ "$status" -eq 1 ]
}

@test "_var_expand_install: non-dir dest needs -T or -D" {
    echo x > in

    run _var_expand_install in missing
    [ "$status" -eq 1 ]
    [ ! -e missing ]
}

@test "_var_expand_install: -V validates the expanded file" {
    echo 'user={USER_PLACEHOLDER}' > in

    run _var_expand_install -T -V "grep -qx 'user=$USER'" in out
    [ "$status" -eq 0 ]
    [ -f out ]
}

@test "_var_expand_install: returns 2 & installs nothing if -V validation fails" {
    echo x > in

    run _var_expand_install -T -V false in out
    [ "$status" -eq 2 ]
    [ ! -e out ]
    [ -z "$(find . -name '.expand-install-*')" ]
}


#--- _add_variant_dirs ---

@test "_add_variant_dirs: no-op on non-laptop non-native" {
    is_laptop() { return 1; }
    is_native() { return 1; }
    local -a dirs=(a)

    _add_variant_dirs dirs
    [ "${dirs[*]}" = a ]
}

@test "_add_variant_dirs: adds laptop/ before native/, incl. laptop/native/" {
    is_laptop() { return 0; }
    is_native() { return 0; }
    local -a dirs=(a 'b c')

    _add_variant_dirs dirs
    [ "${#dirs[@]}" -eq 8 ]
    [ "$(printf '%s|' "${dirs[@]}")" = 'a|b c|a/laptop|b c/laptop|a/native|b c/native|a/laptop/native|b c/laptop/native|' ]
}

@test "_add_variant_dirs: fails if a variant predicate isn't defined" {
    unset -f is_native
    is_laptop() { return 1; }
    local -a dirs=(a)

    run _add_variant_dirs dirs
    [ "$status" -ne 0 ]
    [[ "$output" == *'[is_native] not defined'* ]]
}


#--- _clone_tmp ---

_mk_repo() {
    git init -q repo
    echo hi > repo/f
    git -C repo add f
    git -C repo -c user.name=t -c user.email=t@t commit -qm init
}

@test "_clone_tmp: clones repo into new tempdir & prints its path" {
    local dir
    _mk_repo

    dir="$(_clone_tmp foo "file://$PWD/repo" 2>/dev/null)"
    [[ "$dir" == "$TMP_DIR"/foo-build.* ]]
    [ "$(<"$dir/f")" = hi ]
}

@test "_clone_tmp: -b clones into build/ subdir" {
    local dir
    _mk_repo

    dir="$(_clone_tmp -b foo "file://$PWD/repo" 2>/dev/null)"
    [[ "$dir" == "$TMP_DIR"/foo-build.*/build ]]
    [ -f "$dir/f" ]
}

@test "_clone_tmp: fails w/o printing a path on clone failure" {
    local dir rc=0

    dir="$(_clone_tmp foo "file://$PWD/nonexistent" 2>/dev/null)" || rc=$?
    [ "$rc" -eq 1 ]
    [ -z "$dir" ]
}


#--- exe ---

@test "exe: returns failing cmd's exit code" {
    run exe '(exit 3)'
    [ "$status" -eq 3 ]
}

@test "exe: -i ignores errors, -r retains the exit code" {
    run exe -i '(exit 3)'
    [ "$status" -eq 0 ]

    run exe -i -r '(exit 3)'
    [ "$status" -eq 3 ]
}

@test "exe: -c allows given exit codes" {
    run exe -c 0,1 '(exit 1)'
    [ "$status" -eq 0 ]
}

@test "exe: -s silences the command echo" {
    run exe true
    [[ "$output" == *'exe ['* ]]

    run exe -s true
    [ -z "$output" ]
}


#--- interactivity flags ---

@test "is_noninteractive/is_interactive follow NON_INTERACTIVE" {
    NON_INTERACTIVE=''
    run is_noninteractive
    [ "$status" -eq 1 ]
    is_interactive

    NON_INTERACTIVE=1
    is_noninteractive
    run is_interactive
    [ "$status" -eq 1 ]
}


#--- select_items (fzf-less prompt) ---

@test "select_items: single option is selected w/o prompting" {
    select_items -s only < /dev/null
    [ "${__SELECTED_ITEMS[*]}" = only ]
}

@test "select_items: multi-select collects checked items in order" {
    cmd_avail() { return 1; }

    select_items a b c <<< $'3\n1\n' > /dev/null 2>&1
    [ "$(printf '%s|' "${__SELECTED_ITEMS[@]}")" = 'a|c|' ]
}

@test "select_items: -s keeps only the last checked item" {
    cmd_avail() { return 1; }

    select_items -s a b c <<< $'1\n2\n' > /dev/null 2>&1
    [ "$(printf '%s|' "${__SELECTED_ITEMS[@]}")" = 'b|' ]
}

@test "select_items: returns false if nothing was selected" {
    cmd_avail() { return 1; }
    local rc=0

    select_items a b < /dev/null > /dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ]
    [ "${#__SELECTED_ITEMS[@]}" -eq 0 ]
}


#--- extract_tarball ---

_mk_tbz() {  # creates top/ w/ a & b.txt, archived as x.tbz
    mkdir -p src/top
    echo a > src/top/a
    echo b > src/top/b.txt
    tar -C src -cjf x.tbz top
}

@test "extract_tarball: -D returns the single extracted dir" {
    local dir
    _mk_tbz

    dir="$(extract_tarball -D x.tbz 2>/dev/null)"
    [[ "$dir" == "$TMP_DIR"/tarball-extract.*/top ]]
    [ -f "$dir/b.txt" ]
    [ ! -e x.tbz ]  # archive is removed
}

@test "extract_tarball: -n returns the single matching file" {
    local f
    _mk_tbz

    f="$(extract_tarball -n '*.txt' x.tbz 2>/dev/null)"
    [ "$(<"$f")" = b ]
}

@test "extract_tarball: -D after -n is rejected as mutually exclusive" {
    _mk_tbz

    run extract_tarball -n '*.txt' -D x.tbz
    [ "$status" -eq 1 ]
    [[ "$output" == *'mutually exclusive'* ]]
}

@test "extract_tarball: -n after -D overrides it" {
    local f
    _mk_tbz

    f="$(extract_tarball -D -n '*.txt' x.tbz 2>/dev/null)"
    [ "$(<"$f")" = b ]
}


#--- _git_aged_release ---

# args: tag age_days [prerelease] [draft]
_rls() {
    printf '{"tag_name":"%s","published_at":"%s","prerelease":%s,"draft":%s,"url":"u-%s"}' \
        "$1" "$(date -u -d "-$2 days" +%FT%TZ)" "${3:-false}" "${4:-false}" "$1"
}

_stub_forge() {  # releases list, newest first
    RELEASES="[$(_rls v5 1),$(_rls v4 3 false true),$(_rls v3 10 true),$(_rls v2 20),$(_rls v1 30)]"
    _git_forge_releases() { printf '%s' "$RELEASES"; }
    is_installed() { return 1; }
    GIT_RLS_MIN_AGE_DAYS=7
}

@test "_git_aged_release: returns latest release as-is if old enough" {
    _stub_forge
    _git_forge_releases() { return 1; }  # mustn't be needed

    run _git_aged_release github o/r .url "$(_rls v9 8)" id
    [ "$status" -eq 0 ]
    [ "$(jq -r .tag_name <<< "$output")" = v9 ]
}

@test "_git_aged_release: falls back to newest old-enough release, skipping drafts & pre-releases" {
    _stub_forge

    run --separate-stderr _git_aged_release github o/r .url "$(_rls v5 1)" id
    [ "$status" -eq 0 ]
    [ "$(jq -r .tag_name <<< "$output")" = v2 ]
}

@test "_git_aged_release: considers pre-releases if asked to" {
    _stub_forge

    run --separate-stderr _git_aged_release github o/r .url "$(_rls v5 1)" id 1
    [ "$(jq -r .tag_name <<< "$output")" = v3 ]
}

@test "_git_aged_release: returns 2 if a newer candidate is already installed" {
    _stub_forge
    is_installed() { [[ "$1" == u-v5 ]]; }

    run _git_aged_release github o/r .url "$(_rls v5 1)" id
    [ "$status" -eq 2 ]
}

@test "_git_aged_release: skip-installed-check flag bypasses the installed check" {
    _stub_forge
    is_installed() { return 0; }

    run --separate-stderr _git_aged_release github o/r .url "$(_rls v5 1)" id '' 1
    [ "$status" -eq 0 ]
    [ "$(jq -r .tag_name <<< "$output")" = v2 ]
}

@test "_git_aged_release: fails if no release is old enough" {
    _stub_forge
    GIT_RLS_MIN_AGE_DAYS=100

    run _git_aged_release github o/r .url "$(_rls v5 1)" id
    [ "$status" -eq 1 ]
}


#--- resolve_dl_urls ---

_stub_page() {
    PAGE='<a href="/dl/tool-1.2.0.tar.gz">old</a>
<a class="x" href='"'"'/dl/tool-1.10.0.tar.gz'"'"'>new</a>
<button data-download-url="https://cdn.example.com/dl/cli-3.0.AppImage" onclick="go()">Download</button>'
    wget() { printf '%s' "$PAGE"; }
    html2text() { cat; }
}

@test "resolve_dl_urls: extracts href urls, qualifying relative ones" {
    _stub_page

    run --separate-stderr resolve_dl_urls -M 'https://example.com/downloads/' 'tool-[0-9.]+tar.gz'
    [ "$status" -eq 0 ]
    [ "$output" = $'https://example.com/dl/tool-1.2.0.tar.gz\nhttps://example.com/dl/tool-1.10.0.tar.gz' ]
}

@test "resolve_dl_urls: -S picks the highest version, w/o it multiple matches fail" {
    _stub_page

    run --separate-stderr resolve_dl_urls -S 'https://example.com/' 'tool-[0-9.]+tar.gz'
    [ "$output" = https://example.com/dl/tool-1.10.0.tar.gz ]

    run resolve_dl_urls 'https://example.com/' 'tool-[0-9.]+tar.gz'
    [ "$status" -eq 1 ]
}

@test "resolve_dl_urls: -H extracts the url from given attribute instead of href" {
    _stub_page

    run resolve_dl_urls 'https://example.com/' 'cli-[0-9.]+AppImage'
    [ "$status" -eq 1 ]

    run --separate-stderr resolve_dl_urls -H data-download-url 'https://example.com/' 'cli-[0-9.]+AppImage'
    [ "$status" -eq 0 ]
    [ "$output" = https://cdn.example.com/dl/cli-3.0.AppImage ]
}

@test "resolve_dl_urls: rejects invalid attribute names" {
    _stub_page

    run resolve_dl_urls -H 'href|x' 'https://example.com/' 'tool-[0-9.]+tar.gz'
    [ "$status" -eq 1 ]
    [[ "$output" == *'invalid html attribute name'* ]]
}


#--- __report_restart_needed ---

_stub_systemctl() {  # active: a.service, b.service & instances t@x/t@y of t@.service
    _load_nested_fn __report_restart_needed
    systemctl() {
        echo "$*" >> systemctl.log
        case "$*" in
            *is-active*' -- a.service'|*is-active*' -- b.service') return 0 ;;
            *is-active*) return 3 ;;
            *list-units*' -- t@*.service') printf '%s\n' 't@x.service loaded active running X' 't@y.service loaded active running Y' ;;
            *list-units*) ;;
        esac
    }
}

@test "__report_restart_needed: reports running units & template instances, deduped" {
    _stub_systemctl

    run __report_restart_needed b.service stopped.service a.service t@.service b.service u@.service
    [ "$status" -eq 0 ]
    [[ "$output" == *'restart them for it to apply: a.service b.service t@x.service t@y.service' ]]
}

@test "__report_restart_needed: silent if none of the units is running" {
    _stub_systemctl

    run __report_restart_needed stopped.service u@.service
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run __report_restart_needed
    [ -z "$output" ]
}

@test "__report_restart_needed: --user queries the user manager" {
    _stub_systemctl

    run __report_restart_needed --user a.service t@.service
    [[ "$output" == *'running user units'* ]]
    [ "$(grep -c -- '--user' systemctl.log)" -eq 2 ]
}
