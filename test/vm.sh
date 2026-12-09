#!/usr/bin/env bash
#
# Full install test in a local QEMU/KVM VM: unattended Debian testing install
# driven by our preseed (served from this working tree, so uncommitted changes to
# preseed, btrfs-setup.sh, post-preseed-setup.sh & prov.sh are what's tested),
# after which prov.sh is ran manually inside the VM, as it needs our secrets.
#
# usage: vm.sh [opts] <command>
#
# commands:
#   prepare  render the preseed & assemble the files to be served, w/o booting anything
#   install  (re)create the disk image & run the unattended install; snapshots the
#            result as 'installed'
#   run      boot the installed VM
#   reset    revert the VM to the 'installed' snapshot
#
# opts:
#   -d dir       work dir; default /data/nocow/prov-vm if /data/nocow exists (our btrfs-setup.sh
#                nocow subvol, kept out of snapper snapshots), else ~/.cache/prov-vm
#   -H hostname  VM hostname; prov.sh derives platform-specific config from it; default provtest
#   -u vid:pid   pass given host usb device (e.g. our LUKS usb) through to the VM on 'run';
#                note it needs rw access to the /dev/bus/usb device node
#   -m mem       VM memory; default 8G
#   -c cpus      VM cpus; default 4
#   -p port      port of the local http server serving the preseed; default 8765
#
# in the VM, log in w/ the printed credentials & run
#   ./prov.sh -F personal
# and then, to verify idempotency, e.g.:
#   ./idempotency-check.sh -U personal

set -o pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly REPO="${SELF_DIR%/*}"
readonly ISO_BASE='https://cdimage.debian.org/cdimage/weekly-builds/amd64/iso-cd'
readonly ISO_NAME='debian-testing-amd64-netinst.iso'
readonly EXPANDER='/data/scripts/preseed-expand-vars.sh'  # from our chezmoi repo
readonly OVMF_CODE='/usr/share/OVMF/OVMF_CODE_4M.fd'
readonly OVMF_VARS='/usr/share/OVMF/OVMF_VARS_4M.fd'
readonly GUEST_HOST_IP='10.0.2.2'  # host as seen from qemu user-mode networking
# throwaway test VM w/o inbound network access, so easy-to-type credentials are fine:
readonly PASSWD='test'  # root & user
readonly LUKS_PASSWD='test'
# urls our preseed & scripts pull this repo's files from:
readonly REPO_URLS=(
    'https://raw.githubusercontent.com/laur89/dotfiles/refs/heads/master/'
    'https://github.com/laur89/dotfiles/raw/master/'
)

WORK_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/prov-vm"  # default
[[ -d /data/nocow && -w /data/nocow ]] && WORK_DIR=/data/nocow/prov-vm
HOSTNAME_="provtest"
USB=''
MEM=8G
CPUS=4
PORT=8765


fail() {
    echo -e "ERR: $*" >&2
    exit 1
}


check_deps() {
    local i
    for i in qemu-system-x86_64 qemu-img xorriso python3 curl sha512sum; do
        command -v "$i" >/dev/null || fail "[$i] not found"
    done
    [[ -f "$OVMF_CODE" && -f "$OVMF_VARS" ]] || fail "OVMF firmware not found; install the [ovmf] package"
}


print_creds() {
    echo "  user: $USER / $PASSWD    (root: $PASSWD)"
    echo "  LUKS passphrase: $LUKS_PASSWD"
}


# point our repo urls in given file to the local http server
rewrite_urls() {
    local u
    for u in "${REPO_URLS[@]}"; do
        sed -i "s|$u|http://$GUEST_HOST_IP:$PORT/|g" "$1" || fail "rewriting urls in [$1] failed"
    done
}


# assemble served files into $WORK_DIR/www, mirroring the repo layout
prepare() {
    local www="$WORK_DIR/www" tmpl="$WORK_DIR/preseed.tmpl"

    [[ -x "$EXPANDER" ]] || fail "[$EXPANDER] not found; it comes from our chezmoi repo"
    rm -rf -- "$www"
    mkdir -p -- "$www/config_files/apt_conf" || fail
    cp -- "$REPO/prov.sh" "$REPO/btrfs-setup.sh" "$REPO/post-preseed-setup.sh" \
        "$SELF_DIR/idempotency-check.sh" "$www/" || fail "copying served files failed"
    cp -- "$REPO/config_files/apt_conf/"{00-main.pref,debian.sources} "$www/config_files/apt_conf/" || fail
    rewrite_urls "$www/post-preseed-setup.sh"

    # our preseed + overrides for automated partitioning, as the main one partitions manually:
    cat -- "$REPO/preseed.cfg" "$REPO/preseed-lvm-crypt-btrfs.cfg" > "$tmpl" || fail
    rewrite_urls "$tmpl"
    # also fetch the idempotency checker next to prov.sh:
    sed -i -E "s#^(\s+)in-target chmod 755 /home/\{USERNAME\}/prov.sh \|\| rc=1; \\\\\$#&\n\1in-target wget -q -O /home/{USERNAME}/idempotency-check.sh http://$GUEST_HOST_IP:$PORT/idempotency-check.sh || rc=1; \\\\\n\1in-target chown {USERNAME}: /home/{USERNAME}/idempotency-check.sh || rc=1; \\\\\n\1in-target chmod 755 /home/{USERNAME}/idempotency-check.sh || rc=1; \\\\#" "$tmpl" || fail
    grep -q 'chmod 755 /home/{USERNAME}/idempotency-check.sh || rc=1; \\$' "$tmpl" || fail "adding idempotency-check.sh to late_command failed"
    cat >> "$tmpl" <<EOF

### appended by ${0##*/} for unattended VM install:
d-i partman-crypto/passphrase password $LUKS_PASSWD
d-i partman-crypto/passphrase-again password $LUKS_PASSWD
d-i partman-crypto/weak_passphrase boolean true
d-i partman-auto-crypto/erase_disks boolean false
EOF

    "$EXPANDER" -t "file://$tmpl" -n 'Prov Test' -u "$USER" -p "$PASSWD" -o "$www/preseed.cfg" \
        || fail "expanding preseed template failed"
    if grep -Fn 'laur89/dotfiles' "$www/preseed.cfg" "$www/post-preseed-setup.sh" | grep -Ev '^[^:]+:[0-9]+:\s*#'; then
        fail "served files above still reference this repo on github, ie wouldn't test the local files"
    fi
    echo "served files assembled in [$www]"
}


# fetch the netinst iso if missing or outdated, and extract installer kernel & initrd from it
fetch_iso() {
    local sums expected

    sums="$(curl -fsSL "$ISO_BASE/SHA512SUMS")" || fail "fetching SHA512SUMS failed"
    expected="$(awk -v f="$ISO_NAME" '$2 == f {print $1}' <<< "$sums")"
    [[ "$expected" =~ ^[[:xdigit:]]{128}$ ]] || fail "no checksum for [$ISO_NAME] in SHA512SUMS"

    if [[ ! -f "$WORK_DIR/$ISO_NAME" ]] || ! sha512sum -c --status <<< "$expected  $WORK_DIR/$ISO_NAME"; then
        echo "downloading [$ISO_NAME]..."
        curl -fL -o "$WORK_DIR/$ISO_NAME.part" "$ISO_BASE/$ISO_NAME" || fail "downloading iso failed"
        sha512sum -c --status <<< "$expected  $WORK_DIR/$ISO_NAME.part" || fail "iso checksum mismatch"
        mv -- "$WORK_DIR/$ISO_NAME.part" "$WORK_DIR/$ISO_NAME" || fail
    fi

    rm -f -- "$WORK_DIR/vmlinuz" "$WORK_DIR/initrd.gz"
    xorriso -osirrox on -indev "$WORK_DIR/$ISO_NAME" \
        -extract /install.amd/vmlinuz "$WORK_DIR/vmlinuz" \
        -extract /install.amd/initrd.gz "$WORK_DIR/initrd.gz" 2>/dev/null || fail "extracting installer from iso failed"
    chmod u+w -- "$WORK_DIR/vmlinuz" "$WORK_DIR/initrd.gz"
}


start_http_server() {
    python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK_DIR/www" > "$WORK_DIR/http.log" 2>&1 &
    HTTP_PID=$!
    trap 'kill "$HTTP_PID" 2>/dev/null' EXIT
    sleep 1
    curl -fsS -o /dev/null "http://127.0.0.1:$PORT/preseed.cfg" || fail "http server didn't come up, see [$WORK_DIR/http.log]"
}


# shellcheck disable=SC2054  # commas are part of qemu args
qemu_common() {
    QEMU=(
        qemu-system-x86_64 -enable-kvm -machine q35 -cpu host -smp "$CPUS" -m "$MEM"
        -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
        -drive "if=pflash,format=raw,file=$WORK_DIR/ovmf_vars.fd"
        -drive "if=virtio,format=qcow2,file=$WORK_DIR/disk.qcow2"
        -nic user,model=virtio-net-pci
        -device virtio-vga -device qemu-xhci -device usb-tablet
    )
}


install() {
    [[ -c /dev/kvm && -w /dev/kvm ]] || fail "/dev/kvm not available/writable"
    prepare
    fetch_iso

    rm -f -- "$WORK_DIR/disk.qcow2"
    qemu-img create -q -f qcow2 "$WORK_DIR/disk.qcow2" 64G || fail "creating disk image failed"
    cp -- "$OVMF_VARS" "$WORK_DIR/ovmf_vars.fd" || fail

    start_http_server
    qemu_common
    echo "starting unattended install; VM exits when done (log of served requests in [$WORK_DIR/http.log])..."
    "${QEMU[@]}" -no-reboot \
        -drive "media=cdrom,readonly=on,file=$WORK_DIR/$ISO_NAME" \
        -kernel "$WORK_DIR/vmlinuz" -initrd "$WORK_DIR/initrd.gz" \
        -append "auto=true priority=critical url=http://$GUEST_HOST_IP:$PORT/preseed.cfg hostname=$HOSTNAME_ domain=internal" \
        || fail "qemu exited w/ $?"

    grep -q 'GET /idempotency-check.sh' "$WORK_DIR/http.log" \
        || fail "late_command never fetched our files - did the install complete?"
    qemu-img snapshot -c installed "$WORK_DIR/disk.qcow2" || fail "snapshotting disk failed"
    cp -- "$WORK_DIR/ovmf_vars.fd" "$WORK_DIR/ovmf_vars.installed.fd" || fail
    echo "install done & snapshotted as 'installed'; boot it via [${0##*/} run]. credentials:"
    print_creds
}


run() {
    local -a usb

    [[ -f "$WORK_DIR/disk.qcow2" ]] || fail "no disk image; run [${0##*/} install] first"
    if [[ -n "$USB" ]]; then
        [[ "$USB" =~ ^([[:xdigit:]]{4}):([[:xdigit:]]{4})$ ]] || fail "usb device needs to be in vid:pid form"
        usb=(-device "usb-host,vendorid=0x${BASH_REMATCH[1]},productid=0x${BASH_REMATCH[2]}")
    fi
    qemu_common
    echo "credentials:"
    print_creds
    "${QEMU[@]}" "${usb[@]}"
}


reset() {
    qemu-img snapshot -a installed "$WORK_DIR/disk.qcow2" || fail "reverting disk failed"
    cp -- "$WORK_DIR/ovmf_vars.installed.fd" "$WORK_DIR/ovmf_vars.fd" || fail
    echo "reverted to 'installed' snapshot"
}


main() {
    local opt attrs

    while getopts 'd:H:u:m:c:p:' opt; do
        case "$opt" in
            d) WORK_DIR="$OPTARG" ;;
            H) HOSTNAME_="$OPTARG" ;;
            u) USB="$OPTARG" ;;
            m) MEM="$OPTARG" ;;
            c) CPUS="$OPTARG" ;;
            p) PORT="$OPTARG" ;;
            *) exit 1 ;;
        esac
    done
    shift "$((OPTIND-1))"
    [[ "$#" -eq 1 ]] || fail "exactly one command expected, see the header of [$0]"

    check_deps
    mkdir -p -- "$WORK_DIR" || fail
    # no cow for vm images on btrfs; note only files created afterwards inherit the flag:
    if [[ "$(stat -f -c %T -- "$WORK_DIR")" == btrfs ]]; then
        chattr +C -- "$WORK_DIR"
        attrs="$(lsattr -d -- "$WORK_DIR")"
        [[ "${attrs%% *}" == *C* ]] \
            || echo "WARN: couldn't set nocow (+C) on [$WORK_DIR]; vm images there will be copy-on-write" >&2
    fi

    case "$1" in
        prepare) prepare ;;
        install) install ;;
        run)     run ;;
        reset)   reset ;;
        *) fail "unknown command [$1]" ;;
    esac
}

main "$@"
