#!/usr/bin/env bash
#
# Runs prov.sh w/ given args, snapshotting system state before & after, and
# shows what changed. Intended for a test VM (see test/vm.sh) where the same
# prov.sh mode has already been ran once: an idempotent prov.sh should then
# produce no changes.
#
# Note between-runs upstream releases (git releases, apt) legitimately show
# up as changes.
#
# usage: idempotency-check.sh <prov.sh args>, e.g. idempotency-check.sh -U personal

set -o pipefail

PROV="$(dirname -- "${BASH_SOURCE[0]}")/prov.sh"
readonly PROV
STATE_DIR="$HOME/idempotency-check-$(date +%F_%H%M%S)"
readonly STATE_DIR

# volatile/irrelevant files, as find(1) -path patterns:
readonly ETC_EXCLUDES=(
    /etc/ld.so.cache
    /etc/adjtime
    /etc/resolv.conf
    /etc/mtab
    /etc/.pwd.lock
    '/etc/*-'  # passwd-, shadow-, ... backups
    '/etc/cups/subscriptions.conf*'
)

# dirs listed w/ size & mtime, as opposed to hashed (might be big); re-installation of
# same version shows up as an mtime change:
readonly LISTED_DIRS=(/usr/local /opt /progs /data "$HOME/.local/bin")


snapshot() {
    local i
    local -a excl

    for i in "${ETC_EXCLUDES[@]}"; do
        excl+=(! -path "$i")
    done

    echo '## packages'
    dpkg-query -W -f '${binary:Package} ${Version} ${db:Status-Abbrev}\n' | sort

    echo '## /etc metadata'
    sudo find /etc -xdev "${excl[@]}" -printf '%M %u:%g %p %l\n' | sort -k3
    echo '## /etc content'
    sudo find /etc -xdev "${excl[@]}" -type f -print0 | sudo xargs -0 sha256sum | sort -k2

    for i in "${LISTED_DIRS[@]}"; do
        [[ -d "$i" ]] || continue
        echo "## $i"
        sudo find "$i" -xdev -printf '%M %u:%g %s %TF_%TT %p %l\n' | sort -k5
    done

    echo '## systemd system units'
    systemctl list-unit-files --no-legend --state=enabled,masked,static | sort
    echo '## systemd user units'
    systemctl --user list-unit-files --no-legend --state=enabled,masked | sort

    echo '## groups'
    id -nG | tr ' ' '\n' | sort
    echo '## crontab'
    crontab -l 2>/dev/null
}


main() {
    [[ "$#" -gt 0 ]] || { echo "usage: ${0##*/} <prov.sh args>" >&2; exit 1; }
    [[ -x "$PROV" ]] || { echo "[$PROV] not found or not executable" >&2; exit 1; }
    [[ "$EUID" -ne 0 ]] || { echo "run as the regular user, as prov.sh does" >&2; exit 1; }
    sudo -v || exit 1
    mkdir -p -- "$STATE_DIR" || exit 1

    echo "snapshotting state before..."
    snapshot > "$STATE_DIR/before" 2>/dev/null
    "$PROV" "$@"
    echo "prov.sh exited w/ $?; snapshotting state after..."
    snapshot > "$STATE_DIR/after" 2>/dev/null

    if diff -u "$STATE_DIR/before" "$STATE_DIR/after" > "$STATE_DIR/diff"; then
        echo "no changes; snapshots in [$STATE_DIR]"
        return 0
    fi
    echo "state changed, see [$STATE_DIR/diff] ($(grep -c '^[-+][^-+]' "$STATE_DIR/diff") lines):"
    grep '^[-+@]' "$STATE_DIR/diff" | head -n 100
    return 1
}

main "$@"
