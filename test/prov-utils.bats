#!/usr/bin/env bats
#
# Unit tests for prov.sh's generic utility functions.
#
# usage: bats test/   (all suites)
#
# shellcheck disable=SC2034  # globals set here are read by the prov.sh functions under test

load test_helper

setup() {
    _common_setup
}


#--- download log ---

_log_setup() {
    GIT_RLS_LOG="$BATS_TEST_TMPDIR/install.log"
    GIT_RLS_PENDING=''
}

@test "add_to_dl_log: appends id, ver & date" {
    _log_setup

    add_to_dl_log foo 1.0
    [[ "$(<"$GIT_RLS_LOG")" =~ ^foo:$'\t'1\.0$'\t'[0-9]{2}\ [A-Z][a-z]{2}\ [0-9]{4}\ [0-9]{2}:[0-9]{2}$ ]]
}

@test "add_to_dl_log: replaces only the given id's previous entry" {
    _log_setup
    add_to_dl_log foo 1.0
    add_to_dl_log _foo 1.0
    add_to_dl_log foobar 1.0
    add_to_dl_log cht.sh 1.0
    add_to_dl_log chtXsh 1.0

    add_to_dl_log foo 2.0
    add_to_dl_log cht.sh 2.0
    [ "$(cut -f1,2 "$GIT_RLS_LOG" | LC_ALL=C sort)" = "$(printf '%s\t%s\n' _foo: 1.0 cht.sh: 2.0 chtXsh: 1.0 foo: 2.0 foobar: 1.0)" ]
}

@test "add_to_dl_log: writes through a symlinked log" {
    _log_setup
    touch real.log
    ln -s real.log "$GIT_RLS_LOG"

    add_to_dl_log foo 1.0
    add_to_dl_log foo 2.0
    [ -h "$GIT_RLS_LOG" ]
    [ "$(cut -f1,2 real.log)" = $'foo:\t2.0' ]
}

@test "is_installed: matches id & version exactly" {
    _log_setup
    add_to_dl_log foo 1.2.10

    is_installed 1.2.10 foo 2>/dev/null
    run is_installed 1.2.1 foo
    [ "$status" -eq 1 ]
    run is_installed 1.2.10 fo
    [ "$status" -eq 1 ]
}

@test "is_installed: returns 2 on missing args" {
    _log_setup

    run is_installed '' foo
    [ "$status" -eq 2 ]
    run is_installed 1.0
    [ "$status" -eq 2 ]
}

@test "_dl_log_pending: logs directly if no pending file is in use" {
    _log_setup

    _dl_log_pending /some/path foo 1.0
    is_installed 1.0 foo 2>/dev/null
}

@test "_dl_log_pending & dl_log_commit: entry is logged only once committed" {
    _log_setup
    GIT_RLS_PENDING="$BATS_TEST_TMPDIR/pending"

    _dl_log_pending /p/a foo 1.0
    _dl_log_pending /p/b bar 2.0
    [ ! -e "$GIT_RLS_LOG" ]

    dl_log_commit /p/a
    is_installed 1.0 foo 2>/dev/null
    run is_installed 2.0 bar
    [ "$status" -eq 1 ]
    [ "$(<"$GIT_RLS_PENDING")" = $'/p/b\tbar\t2.0' ]
}

@test "dl_log_commit: no-op for unknown path or missing pending file" {
    _log_setup
    GIT_RLS_PENDING="$BATS_TEST_TMPDIR/pending"

    run dl_log_commit /p/a
    [ "$status" -eq 0 ]
    _dl_log_pending /p/a foo 1.0
    run dl_log_commit /p/unknown
    [ "$status" -eq 0 ]
    [ ! -e "$GIT_RLS_LOG" ]
    [ "$(<"$GIT_RLS_PENDING")" = $'/p/a\tfoo\t1.0' ]
}


#--- lists & strings ---

@test "list_contains: matches whole elements only" {
    list_contains b a b c
    run list_contains b abc bc
    [ "$status" -eq 1 ]
    run list_contains b
    [ "$status" -eq 1 ]
    list_contains 'a b' x 'a b'
}

@test "remove_items_from_list: removes all given items" {
    run remove_items_from_list 'a b c b d' 'b d'
    [ "$output" = 'a c' ]
}

@test "remove_items_from_list: doesn't glob-expand items" {
    touch f1 f2

    run remove_items_from_list '* a' a
    [ "$output" = '*' ]
}

@test "remove_items_from_list: needs exactly 2 args" {
    run remove_items_from_list 'a b'
    [ "$status" -eq 1 ]
}

@test "join_by: joins w/ given delimiter" {
    [ "$(join_by , a b c)" = a,b,c ]
    [ "$(join_by ' | ' a b)" = 'a | b' ]
    [ "$(join_by , a)" = a ]
    [ -z "$(join_by ,)" ]
}

@test "build_comma_separated_list" {
    [ "$(build_comma_separated_list a b c)" = 'a, b, c' ]
}

@test "rgxesc: escapes regex metachars" {
    local s='a.b*c[d]^$(e)+?{f}|'

    grep -Eqx "$(rgxesc "$s")" <<< "$s"
    run grep -Eqx "$(rgxesc 'a.b')" <<< 'axb'
    [ "$status" -eq 1 ]
}

@test "is_single: true only for a single non-blank line" {
    is_single x
    is_single 'a b'
    run is_single ''
    [ "$status" -eq 1 ]
    run is_single ' '
    [ "$status" -eq 1 ]
    run is_single $'a\nb'
    [ "$status" -eq 1 ]
}

@test "is_digit & is_positive" {
    is_digit 0
    is_digit 42
    for i in -1 1a '' ' '; do
        run is_digit "$i"
        [ "$status" -eq 1 ]
    done

    is_positive 1
    run is_positive 0
    [ "$status" -eq 1 ]
    run is_positive -3
    [ "$status" -eq 1 ]
}

@test "is_valid_url" {
    is_valid_url 'https://example.com/a?b=c'  # quoted, as prov.sh enables nullglob
    is_valid_url ftp://h/f
    is_valid_url file:///tmp/x
    for u in example.com 'https://x/ y' "https://x/'; rm -rf ~" 'https://x/a;' gopher://x; do
        run is_valid_url "$u"
        [ "$status" -eq 1 ]
    done
}

@test "is_valid_ip" {
    is_valid_ip 1.2.3.4
    is_valid_ip 255.255.255.255
    is_valid_ip 0.0.0.0
    for i in 256.1.1.1 1.2.3.256 1.2.3 1.2.3.4.5 a.b.c.d ''; do
        run is_valid_ip "$i"
        [ "$status" -eq 1 ]
    done
}

@test "is_valid_json" {
    echo '{"a": 1}' > ok.json
    echo '{"a": ' > bad.json
    : > empty.json

    is_valid_json ok.json
    run is_valid_json ok.json bad.json
    [ "$status" -eq 1 ]
    run is_valid_json empty.json
    [ "$status" -eq 1 ]
    run is_valid_json
    [ "$status" -eq 2 ]
}

@test "is_same_json: ignores formatting & key order" {
    echo '{"a": 1, "b": [1, 2]}' > a.json
    printf '{\n"b":[1,2],\n"a":1}\n' > b.json
    echo '{"a": 1, "b": [2, 1]}' > c.json

    is_same_json a.json b.json
    run is_same_json a.json c.json
    [ "$status" -eq 1 ]
}


#--- files & dirs ---

@test "is_f: checks existence, -n emptiness & -x executability" {
    echo x > f
    : > empty
    mkdir d

    is_f f
    is_f -n f
    run is_f -n empty
    [ "$status" -eq 1 ]
    run is_f -x f
    [ "$status" -eq 1 ]
    chmod +x f
    is_f -x f
    run is_f f d
    [ "$status" -eq 1 ]
    [[ "$output" == *'[d] not a file (but it exists, and is [dir])'* ]]
}

@test "is_f & is_d: -q silences errors" {
    run is_f -q missing
    [ "$status" -eq 1 ]
    [ -z "$output" ]

    run is_d -q missing
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "is_d: checks existence & -n non-emptiness" {
    mkdir empty full
    touch full/.hidden f

    is_d empty full
    is_d -n full
    run is_d -n empty
    [ "$status" -eq 1 ]
    run is_d f
    [ "$status" -eq 1 ]
}

@test "is_dir_empty" {
    mkdir empty full
    touch full/.hidden f

    is_dir_empty empty
    run is_dir_empty full
    [ "$status" -eq 1 ]
    run is_dir_empty f
    [ "$status" -eq 2 ]
}

@test "ensure_d: creates missing dirs, optionally w/ given mode" {
    mkdir exists

    ensure_d exists a/b/c 2>/dev/null
    [ -d a/b/c ]
    ensure_d -m 700 m 2>/dev/null
    [ "$(stat -c %a m)" = 700 ]
}

@test "ensure_d: fails if a non-dir is in the way" {
    touch f

    run ensure_d f
    [ "$status" -eq 1 ]
    [ -f f ]
}

@test "file_type" {
    touch f
    mkdir d
    ln -s f l
    mkfifo p

    [ "$(file_type f)" = file ]
    [ "$(file_type d)" = dir ]
    [ "$(file_type l)" = symlink ]
    [ "$(file_type p)" = 'named pipe' ]
    [ "$(file_type missing)" = 'does not exist' ]
}

@test "mkt: creates tempdir under TMP_DIR, incl. nested templates" {
    local d

    d="$(mkt foo)"
    [[ "$d" == "$TMP_DIR"/foo.* && -d "$d" ]]
    d="$(mkt a/b/foo 2>/dev/null)"
    [[ "$d" == "$TMP_DIR"/a/b/foo.* && -d "$d" ]]
}

@test "create_link: links to given target path" {
    touch src

    create_link "$PWD/src" lnk 2>/dev/null
    [ "$(readlink lnk)" = "$PWD/src" ]
}

@test "create_link: target w/ trailing slash links into that dir" {
    touch src
    mkdir d

    create_link "$PWD/src" d/ 2>/dev/null
    [ "$(readlink d/src)" = "$PWD/src" ]

    run create_link "$PWD/src" missing/
    [ "$status" -eq 1 ]
}

@test "create_link: replaces existing symlinks, but not regular files" {
    touch a b f

    ln -s "$PWD/a" lnk
    create_link "$PWD/b" lnk 2>/dev/null
    [ "$(readlink lnk)" = "$PWD/b" ]

    run create_link "$PWD/b" f
    [ "$status" -eq 1 ]
    [ ! -h f ]
}

@test "create_link: -c links source dir's contents" {
    mkdir -p src/sub dest
    touch src/a src/b

    create_link -c "$PWD/src/" dest 2>/dev/null
    [ "$(readlink dest/a)" = "$PWD/src/a" ]
    [ "$(readlink dest/b)" = "$PWD/src/b" ]
    [ "$(readlink dest/sub)" = "$PWD/src/sub" ]
}

@test "create_symlinks: links files, but not dirs" {
    mkdir -p src/sub dest
    touch src/a 'src/b c'

    create_symlinks "$PWD/src" "$PWD/dest"
    [ "$(readlink dest/a)" = "$PWD/src/a" ]
    [ "$(readlink 'dest/b c')" = "$PWD/src/b c" ]
    [ ! -e dest/sub ]
}

@test "is_same: compares files & dirs" {
    mkdir -p d1 d2 d3
    echo x | tee f1 f2 d1/a d2/a > /dev/null
    echo y | tee f3 d3/a > /dev/null

    is_same f1 f2
    run is_same f1 f2 f3
    [ "$status" -eq 1 ]
    is_same d1 d2
    run is_same d1 d3
    [ "$status" -eq 1 ]
}

@test "is_same: rejects mixed node types & too few args" {
    touch f
    mkdir d

    run is_same f d
    [ "$status" -eq 1 ]
    run is_same f
    [ "$status" -eq 1 ]
}

@test "sumtree: depends on contents & names, not on dir location" {
    mkdir -p d1/s d2/s d3/s
    echo x | tee d1/s/a d2/s/a d3/s/b > /dev/null

    [ "$(sumtree d1)" = "$(sumtree d2)" ]
    [ "$(sumtree d1)" != "$(sumtree d3)" ]
}

@test "extract: extracts by file extension" {
    mkdir src
    echo x > src/f
    tar -czf a.tar.gz -C src f
    gzip -k src/f && mv src/f.gz .

    extract a.tar.gz
    [ "$(<f)" = x ]
    rm f
    extract f.gz
    [ "$(<f)" = x ]
    [ -f f.gz ]  # original is kept

    touch x.unknown
    run extract x.unknown
    [ "$status" -eq 1 ]
}

@test "verify_checksum: sha256 & sha512, case-insensitive" {
    echo x > f

    verify_checksum f "sha256:$(sha256sum f | cut -d' ' -f1)" 2>/dev/null
    verify_checksum f "sha256:$(sha256sum f | cut -d' ' -f1 | tr '[:lower:]' '[:upper:]')" 2>/dev/null
    verify_checksum f "sha512:$(sha512sum f | cut -d' ' -f1)" 2>/dev/null
}

@test "verify_checksum: fails on mismatch, bad algo or missing file" {
    echo x > f

    run verify_checksum f sha256:deadbeef
    [ "$status" -eq 1 ]
    run verify_checksum f "sha256:"
    [ "$status" -eq 1 ]
    run verify_checksum f "md5:$(md5sum f | cut -d' ' -f1)"
    [ "$status" -eq 1 ]
    run verify_checksum f "$(sha256sum f | cut -d' ' -f1)"  # no algo prefix
    [ "$status" -eq 1 ]
    run verify_checksum missing "sha256:$(sha256sum f | cut -d' ' -f1)"
    [ "$status" -eq 1 ]
}


#--- prune_stale_installs ---

@test "prune_stale_installs: first run only records the manifest" {
    touch a b

    prune_stale_installs t "$PWD/a" "$PWD/b"
    [ -f a ]
    [ -f b ]
    [ "$(<"$XDG_STATE_HOME/prov/manifests/t")" = "$PWD/a"$'\n'"$PWD/b" ]
}

@test "prune_stale_installs: removes installs no longer in the list" {
    touch a b c
    prune_stale_installs t "$PWD/a" "$PWD/b" "$PWD/c"

    prune_stale_installs t "$PWD/a" 2>/dev/null
    [ -f a ]
    [ ! -e b ]
    [ ! -e c ]
    [ "$(<"$XDG_STATE_HOME/prov/manifests/t")" = "$PWD/a" ]
}

@test "prune_stale_installs: keeps paths it failed to remove in the manifest" {
    mkdir ro
    touch a ro/b
    prune_stale_installs t "$PWD/a" "$PWD/ro/b"
    chmod 555 ro  # so removing ro/b fails

    prune_stale_installs t "$PWD/a" 2>/dev/null
    chmod 755 ro
    [ -f ro/b ]
    [ "$(<"$XDG_STATE_HOME/prov/manifests/t")" = "$PWD/a"$'\n'"$PWD/ro/b" ]
}

@test "prune_stale_installs: -c runs given cmd on each pruned path first" {
    touch a b
    prune_stale_installs t "$PWD/a" "$PWD/b"
    _on_prune() { echo "$1" >> pruned.log; }

    prune_stale_installs -c _on_prune t "$PWD/a" 2>/dev/null
    [ "$(<pruned.log)" = "$PWD/b" ]
}

@test "prune_stale_installs: removes emptied systemd drop-in dirs" {
    mkdir foo.service.d
    touch foo.service.d/a.conf keep
    prune_stale_installs t "$PWD/foo.service.d/a.conf" "$PWD/keep"

    prune_stale_installs t "$PWD/keep" 2>/dev/null
    [ ! -e foo.service.d ]
}

@test "prune_stale_installs: refuses to prune w/ empty install list" {
    touch a
    prune_stale_installs t "$PWD/a"

    run prune_stale_installs t
    [ "$status" -eq 1 ]
    [ -f a ]
    [ "$(<"$XDG_STATE_HOME/prov/manifests/t")" = "$PWD/a" ]
}


#--- misc ---

@test "check_progs_installed" {
    check_progs_installed bash
    run check_progs_installed bash no-such-prog-xyz
    [ "$status" -eq 1 ]
    [[ "$output" == *'[1] required program appears'* ]]
}

@test "confirm: interactive answers" {
    NON_INTERACTIVE=''

    confirm q <<< y 2>/dev/null
    confirm q <<< YES 2>/dev/null
    run confirm q <<< n
    [ "$status" -eq 1 ]
    confirm q <<< $'maybe\ny' 2>/dev/null  # re-asks on invalid answer
    run confirm q < /dev/null  # EOF
    [ "$status" -eq 1 ]
}

@test "confirm: non-interactive falls back to default answer" {
    NON_INTERACTIVE=1

    confirm -d y q < /dev/null 2>/dev/null
    run confirm -d n q < /dev/null
    [ "$status" -eq 1 ]
    run confirm q < /dev/null  # no default
    [ "$status" -eq 1 ]
    confirm -d n q <<< y 2>/dev/null  # given answer beats default
}

@test "retry: retries failing cmd until it succeeds" {
    sleep() { :; }
    _flaky() { (( ++calls >= 3 )); }
    calls=0

    retry 5 _flaky 2>/dev/null
    [ "$calls" -eq 3 ]
}

@test "retry N: gives up after N retries" {
    sleep() { :; }
    _fail() { (( ++calls )); false; }
    calls=0

    run retry 2 _fail
    [ "$status" -eq 1 ]
    retry 2 _fail 2>/dev/null || true
    [ "$calls" -eq 3 ]  # initial attempt + 2 retries
}

@test "funname: returns caller's name at given depth" {
    _inner() { funname; funname 1; }
    _outer() { _inner; }

    [ "$(_outer)" = _inner_outer ]
}

@test "is_function" {
    _f() { :; }

    is_function _f
    run is_function ls
    [ "$status" -eq 1 ]
    run is_function cd
    [ "$status" -eq 1 ]
}
