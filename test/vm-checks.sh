#!/usr/bin/env bash
#
# Verifies the system state our preseed (incl. btrfs-setup.sh & late_command)
# leaves behind. Ran as root inside the test VM by `vm.sh check`.
#
# usage: vm-checks.sh <user> <path to btrfs-setup.sh>
#
# btrfs-setup.sh is parsed for its default subvol mappings & mount opts, so
# the checks follow its config.

set -o pipefail

readonly USR="$1"
readonly BTRFS_SETUP="$2"
FAILS=0


pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }

# usage: check <description> <cmd> [args...]
check() {
    local desc="$1"; shift
    if "$@" > /dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}

in_group() { id -nG -- "$1" | tr ' ' '\n' | grep -qx -- "$2"; }
has_attr() { local a; a="$(lsattr -d -- "$1")" && [[ "${a%% *}" == *"$2"* ]]; }
mount_has_opt() { findmnt -n -M "$1" -o OPTIONS | tr ',' '\n' | grep -qx -- "$2"; }


[[ "$EUID" -eq 0 ]] || { echo "needs to run as root" >&2; exit 2; }
[[ -n "$USR" && -s "$BTRFS_SETUP" ]] || { echo "usage: ${0##*/} <user> <btrfs-setup.sh>" >&2; exit 2; }
home="$(getent passwd "$USR" | cut -d: -f6)"
[[ -d "$home" ]] || { echo "no home dir for user [$USR]" >&2; exit 2; }

echo "== late_command results"
for f in prov.sh idempotency-check.sh; do
    check "$home/$f is owned by $USR w/ mode 755" test "$(stat -c '%U %a' -- "$home/$f")" = "$USR 755"
done
sudoers='/etc/sudoers.d/disable_sudo_as_admin_successful_file_creation'
check "[$sudoers] has mode 440" test "$(stat -c %a -- "$sudoers")" = 440
check "sudoers config parses" visudo -c
check "$USR is in sudo group" in_group "$USR" sudo
check "$USR's shell is zsh" test "$(getent passwd "$USR" | cut -d: -f7)" = /bin/zsh
check "root's shell is zsh" test "$(getent passwd root | cut -d: -f7)" = /bin/zsh
check "systemd-resolved is active" systemctl is-active --quiet systemd-resolved
check "/etc/resolv.conf points to resolved's stub" test "$(readlink -f /etc/resolv.conf)" = /run/systemd/resolve/stub-resolv.conf
check "dns resolves" getent hosts deb.debian.org

echo "== post-preseed-setup.sh results"
check "debian.sources is installed" test -s /etc/apt/sources.list.d/debian.sources
check "00-main.pref is installed" test -s /etc/apt/preferences.d/00-main.pref

echo "== btrfs-setup.sh results"
mount_opts="$(sed -n "s/^BTRFS_MOUNT_OPTS='\([^']*\)'.*/\1/p" "$BTRFS_SETUP")"
[[ -n "$mount_opts" ]] || fail "couldn't parse BTRFS_MOUNT_OPTS from [$BTRFS_SETUP]"
# the default mappings are the quoted words in its 'if [ $# -eq 0 ]; then ... fi' block:
mappings="$(sed -n '/^if \[ \$# -eq 0 \]; then/,/^fi/p' "$BTRFS_SETUP" | grep -oE "'[^']+'" | tr -d "'")"
[[ -n "$mappings" ]] || fail "couldn't parse subvol mappings from [$BTRFS_SETUP]"

check "/ is a btrfs subvol" test "$(findmnt -n -M / -o FSTYPE)" = btrfs
while IFS=: read -r subvol mountpoint opts; do
    mp="/$mountpoint"
    check "$mp is mounted from btrfs subvol [$subvol]" mount_has_opt "$mp" "subvol=/$subvol"
    for o in ${mount_opts//,/ }; do
        [[ "$o" == defaults ]] && continue
        check "$mp is mounted w/ $o" mount_has_opt "$mp" "$o"
    done
    [[ "$opts" == *NOCOW* ]] && check "$mp is nocow (+C)" has_attr "$mp" C
    [[ "$opts" == *USROWN* ]] && check "$mp is owned by $USR" test "$(stat -c %U -- "$mp")" = "$USR"
done <<< "$mappings"

echo "== info"
echo "kernel cmdline: $(< /proc/cmdline)"
echo "hostname: $(hostname) (/etc/hostname: $(< /etc/hostname))"
echo "/etc/hosts: $(grep -v '^\s*#' /etc/hosts | grep 127.0.1.1)"
if command -v bootctl > /dev/null && bootctl is-installed > /dev/null 2>&1; then
    echo "bootloader: systemd-boot"
elif [[ -d /boot/grub ]]; then
    echo "bootloader: grub"
fi

echo
if [[ "$FAILS" -eq 0 ]]; then
    echo "all checks passed"
else
    echo "$FAILS check(s) failed"
    exit 1
fi
