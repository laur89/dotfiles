#!/usr/bin/env bash
#
# shellcheck disable=SC2329
# - SC2164: pushd/popd are our own silenced wrappers & only used in paths that return anyway; guard any plain cd!
# - SC2043: single-item loops are intentional, as placeholders for adding more items
# - SC2155: `local x="$(cmd)"` masking cmd's exit code is only a problem if it's checked,
#           e.g. `local x="$(cmd)" || return 1`; declare & assign separately in those cases!
# shellcheck disable=SC2164,SC2043,SC2155
#
# base version taken from https://github.com/rastasheep/dotfiles/blob/master/script/bootstrap
#
# Base installation script intended to be executed on freshly installed
# Debian testing(!) release netinstall installation.
#
# Note that this is very user-specific installation, which is largely based on the
# configuration & scripts pulled via the chezmoi repo defined in this script.
#
# see also:
# - https://github.com/romkatv/dotfiles-public/blob/master/bin/setup-machine.sh
#   - has some WSL logic as well; note they install dbus-x11 if wsl - why's that?
# - ansible playbooks:
#   - https://gitlab.com/folliehiyuki/sysconfig
#   - not really ansible, but interesting source: https://github.com/alexmyczko/autoexec.bat
#
# Conventions (read before adding/changing functions):
# - global shell opts: pipefail, nullglob & extglob are on; set -e/-u are not. so:
#   - an unmatched glob expands to nothing, e.g. `for f in "$dir/"*` may loop zero times;
#   - don't pipe large output into an early-exiting reader, e.g. `dmesg | grep -q`, as the
#     writer's SIGPIPE fails the pipeline; capture the output first and grep that instead.
# - return codes: 0 - ok; 1 - failure; 2 - (for install_*/fetch_* & co.) already
#   installed/up-to-date, i.e. skipped (see is_installed()). when a callee may return 2,
#   propagate it w/ `|| return`, don't remap it via `|| return 1`.
#   name the local var capturing a return code `e` (e.g. `cmd || e=$?; ...; return "${e:-0}"`).
# - err() & report() print to stderr ($1 msg); fail() is err() + exit 1. their optional
#   $2 is the caller name to print, or -N to attribute the msg N stack frames further up
#   than err()'s caller, e.g. a helper validating its args uses -1 to name its own caller.
# - exe() eval's its single cmd *string* arg, so quote values inside it; it logs the cmd,
#   and returns the cmd's exit code. see its header for -i/-c/-r/-s opts.
# - install apt pkgs via install_block(), see its header.
# - sourcing this file only defines functions & globals (the bats tests in test/ rely on it).
#
#------------------------
#---   Configuration  ---
#------------------------
set -o pipefail
shopt -s nullglob  # unmatching globs to expand into empty string/list instead of being left unexpanded
shopt -s extglob   # enable extended pattern matching features

TMP_DIR=/tmp  # changeable via an option (e.g. in VMs /tmp tmpfs might not be large enough)
readonly KRING="$HOME/.local/share/kring.sala"  # note location is referenced in db's AutoOpen section/group
LUKS_USB=''  # mountpoint; defined once TMP_DIR is
KPXC_KRING_DB=''  # defined once TMP_DIR is
KPXC_DB=''  # will be defined downstream
readonly SHELL_ENVS="$HOME/.config/shell/env_vars"       # location of our shell vars; expected to be pulled in via dotfiles mngr;
                                                         # note that contents of that file are somewhat important, as some
                                                         # (script-related) configuration lies within.
#readonly BASH_COMPLETIONS=  # set later in flow
# TODO: sure we don't want ot use /usr/share/zsh/vendor-completions for zsh?
readonly ZSH_COMPLETIONS='/usr/local/share/zsh/site-functions'  # as per https://unix.stackexchange.com/a/607810/47501
readonly APT_KEY_DIR='/usr/local/share/keyrings'  # dir where per-application apt keys will be stored in
readonly PRIVATE_ENV="$HOME/.config/prov/site.env"  # private per-site values (e.g. LAN addresses, SSIDs) kept out of this public repo; deployed via chezmoi
SERVER_IP=''                                 # default server address in our LAN; defined in $PRIVATE_ENV
NM_DNS_CONNECTIONS=()                        # NetworkManager connections to configure our DNS for; defined in $PRIVATE_ENV
readonly NFS_SERVER_SHARE='/data'            # default node to share over NFS
readonly SSH_SERVER_SHARE='/data'            # default node to share over SSH

readonly BUILD_DOCK='deb-build-box'          # name of the build container; TODO: deprecate

readonly USER_AGENT='Mozilla/5.0 (X11; Linux x86_64; rv:155.0) Gecko/20100101 Firefox/155.0'
#------------------------
#--- Global Variables ---
#------------------------
# convention for boolean flags (globals & locals alike): true is 1, false is ''/unset;
# always test w/ [[ -n/-z ]]. never use 0 for false, as it'd test as true!
__SELECTED_ITEMS=''  # only select_items() *writes* into this one.
PROFILE=''           # work || personal
ALLOW_OFFLINE=''     # whether script is allowed to run when we're offline
CONNECTED=''         # are we connected to the web?
GIT_RLS_PENDING=''   # git release installations pending confirmation, see dl_log_commit()
GIT_RLS_LOG=''       # log of all installed/fetched assets from git releases/latest page; will be defined later on at init;
LOGGING_LVL=0                   # execution logging level (full install mode logs everything);
                                # don't set log level too soon; don't want to persist bullshit.
                                # levels are currently 0, 1 and 10; 0 being no logging, 1 being the lowest (from lvl 1 to 9 only execute() errors are logged)
NON_INTERACTIVE=''              # whether script's running non-attended

EXECUTION_LOG="$HOME/installation-execution-$(date +%d-%b-%y--%R).log"  # do not create logfile here! otherwise cleanup()
                                                                        # picks it up and reports of its existence, opening
                                                                        # up for false positives.
# NOTE: do not add '.log' suffix to these; it messes up how `bat` shows colorcodes; not the case for `less` tho:
SCRIPT_LOG="$HOME/installation-execution-term-$(date +%d-%b-%y--%R)"

APT_ENVS='NEEDRESTART_MODE=l'
APT_OPTS=''
#umask 0077  # keep this in sync with what we set via systemd & ~/.profile!
NPM_PRFX='NPM_CONFIG_IGNORE_SCRIPTS=true  NPM_CONFIG_MIN_RELEASE_AGE=7'  # also set in our ~/.npmrc, but duplicating here in case
GIT_RLS_MIN_AGE_DAYS="${GIT_RLS_MIN_AGE_DAYS:-7}"  # releases fetched from git forges need to be at least this old; same idea as npm's MIN_RELEASE_AGE
CURL_COMMON=(
    -fsSL
    -A "$USER_AGENT"
    --connect-timeout 3
    --max-time 120
    --retry-max-time 30
)

unset _IS_WIN _IS_VIRT _IS_VIRTUALBOX _IS_NATIVE DISPLAY_MANAGER_INSTALLED

#------------------------
#--- Global Constants ---
#------------------------
readonly BASE_DATA_DIR='/data'  # try to keep this value in sync with equivalent defined in $SHELL_ENVS;
readonly BASE_PROGS_DIR='/progs'
readonly BASE_BUILDS_DIR="$BASE_PROGS_DIR/custom_builds"  # hosts our built progs and/or their .deb packages;
readonly CZ_DOTFILES="$HOME/.local/share/chezmoi"
readonly FULL_INSTALL_MARKER='/var/lib/prov/full-install.done'  # written by full_install() once completed; see is_initial_setup()

readonly SELF="${0##*/}"

declare -A COLORS=(
    [RED]=$'\033[0;31m'
    [GREEN]=$'\033[0;32m'
    [BLUE]=$'\033[0;34m'
    [PURPLE]=$'\033[0;35m'
    [CYAN]=$'\033[0;36m'
    [WHITE]=$'\033[0;37m'
    [YELLOW]=$'\033[0;33m'
    [OFF]=$'\033[0m'
    [BOLD]=$'\033[1m'
)
NPMRC_BAK=''  # defined once TMP_DIR is; temp location where we _might_ move our npmrc to for the duration of this script;
readonly GIT_OPTS=(--depth 1 -j8)

declare -a MANUAL_STEPS=(  # note this list is potentially modified later on
    'via bb: intelliJ toolbox to [/progs/jetbrains-toolbox]'
    'install tmux plugins (prefix+I)'
    'ublock additional configs (EST, social media, ...)'
    'ublock whitelist, filters (should be saved somewhere)'
    'run install_keepassxc_unlock() interactively'
    'import keepassxc browser plugin config'
    'install/load chromium Surfingkeys plugin config from [https://github.com/laur89/surfingkeys-config/]'
    'update system firmware'
    'download seafile libraries'
    'setup Signal backup - follow reddit thread & finally _manually_ create link to our seafile lib'
)

#-----------------------
#---    Functions    ---
#-----------------------


print_usage() {
    printf "${SELF}:  install/provision system.
        usage: $SELF [-NFSUQO] [-P platform] [-L log_lvl] ] [-T /tmp/dir]  work|personal
          -N            non-interactive usage
          -F            full install mode
          -S            single task
          -U            update/quick refresh
          -Q            faster update
          -O            allow running in offline mode
          -P platform   force platform dots castle
          -L log_lvl    int, log level to use
          -T /tmp/dir/  path to temp dir to use, defaults to /tmp
    "
}


validate_and_init() {
    [[ "$EUID" -eq 0 ]] && fail "don't run as root"

    if is_noninteractive; then
        APT_ENVS+="${APT_ENVS:+ }DEBIAN_FRONTEND=noninteractive"
        APT_OPTS+="${APT_OPTS:+ }--yes"
    fi

    [[ -d "$TMP_DIR" ]] || fail "given tempdir [$TMP_DIR] is not a dir"
    [[ "$TMP_DIR" != /* ]] && fail "tempdir [$TMP_DIR] needs to be defined as a full path"
    check_connection && CONNECTED=1 || CONNECTED=''
    [[ -z "$CONNECTED" && -z "$ALLOW_OFFLINE" ]] && fail "no internet connection. abort."

    # ask for the admin password upfront:
    sudo --validate || fail 'is user in sudoers file? is sudo installed? if not, then [su && apt-get install sudo]'
    #clear

    # keep-alive: update existing `sudo` timestamp; search tags:  [keep sudo, keepsudo, sudo keep, sudokeep, stay sudo, staysudo, sudostay]
    while true; do sudo -n true; sleep 30; kill -0 "$$" || exit; done 2>/dev/null &
}


# check dependencies required for this installation script. some are installed if missing.
check_dependencies() {
    local dir prog
    local -A exec_to_pkg=(
        [gpg]=gnupg
        [keepassxc-cli]=keepassxc-full
        [ssh-add]=openssh-client
        [ssh-agent]=openssh-client
        [ansi2txt]=colorized-logs
        [pkg-config]=pkgconf
        [md5sum]=coreutils
    )

    for prog in \
            git cmp wc wget curl tar unzip atool \
            realpath dirname basename head tee jq \
            mktemp file date id html2text \
            pwd uniq sort xxd openssl mokutil \
            gpg keepassxc-cli ssh-add ssh-agent \
            ansi2txt pkg-config cryptsetup lsblk fzf \
            age md5sum \
                ; do
        if ! cmd_avail "$prog"; then
            report "[$prog] not installed yet, installing..."
            prog="${exec_to_pkg[$prog]:-$prog}"

            # TODO: currently does not fail even when prog is not avail!
            install_block "$prog" || fail "unable to install required prog [$prog] this script depends on. abort."
            report '...done'
        fi
    done

    # TODO: consider moving dir creation to chezmoi script; unsure whether it'd be better tho
    for dir in \
            "$BASE_DATA_DIR" \
            "$BASE_DATA_DIR/dev" \
            "$BASE_PROGS_DIR" \
                ; do
        if ! [[ -d "$dir" ]]; then
            if confirm -d Y "[$dir] mountpoint/dir does not exist; create a directory now? (answering 'no' aborts script)"; then
                ensure_d -s "$dir" || fail
                exe "sudo chown $USER:$USER -- '$dir'" || fail "unable to change [$dir] ownership to [$USER:$USER]. abort."
            else
                fail "expected [$dir] to be an already-existing dir. abort"
            fi
        fi
    done
}


# appends machine-variant subdirs ('laptop/', 'native/') of every dir in given array, in-place.
# native comes _after_ laptop, so we also get e.g. 'laptop/native/'.
# usage: _add_variant_dirs array_name
_add_variant_dirs() {
    local -n _avd_dirs="$1"
    local variant dir

    for variant in laptop native; do
        is_function "is_$variant" || fail "predicate [is_$variant] not defined"
        is_$variant || continue
        for dir in "${_avd_dirs[@]}"; do
            _avd_dirs+=("$dir/$variant")
        done
    done
}


install_acpi_events() {
    local file dir acpi_target
    local -a acpi_src installed

    readonly acpi_target='/etc/acpi/events'
    acpi_src=(
        "$CZ_DOTFILES/config_files/acpi_event_triggers"
        "$CZ_DOTFILES/config_files/by_platform/$PLATFORM/acpi_event_triggers"
    )
    _add_variant_dirs acpi_src

    is_d -m 'skipping acpi event triggers installation' "$acpi_target" || return 1

    for dir in "${acpi_src[@]}"; do
        is_d -qn "$dir" || continue
        for file in "$dir/"*; do
            [[ -f "$file" ]] || continue  # TODO: how to validate acpi event files? what are the rules?
            installed+=("$acpi_target/$(basename -- "$file")")
            _var_expand_install -sT "$file" "$acpi_target/$(basename -- "$file")" || return 1
        done
    done

    prune_stale_installs -s  acpi-events "${installed[@]}"
    exe 'sudo systemctl try-restart acpid.service'  # acpid only reads event files on startup; its unit has no reload
    return 0
}


setup_udev() {
    local udev_target file dir
    local -a udev_src installed

    readonly udev_target='/etc/udev/rules.d'
    udev_src=(
        "$CZ_DOTFILES/config_files/udev"
        "$CZ_DOTFILES/config_files/by_platform/$PLATFORM/udev"
    )
    _add_variant_dirs udev_src

    is_d -m 'skipping udev file(s) installation' "$udev_target" || return 1

    for dir in "${udev_src[@]}"; do
        is_d -qn "$dir" || continue
        for file in "$dir/"*; do
            [[ -s "$file" && "$file" == *.rules ]] || continue  # note we require '.rules' suffix
            installed+=("$udev_target/$(basename -- "$file")")
            # note names are resolved only at event time, as e.g. groups referenced might not exist yet:
            _var_expand_install -sT -V 'udevadm verify --resolve-names=late --no-style' \
                "$file" "$udev_target/$(basename -- "$file")" || { (( $? == 2 )) && continue; return 1; }
        done
    done

    prune_stale_installs -s  udev "${installed[@]}"
    exe "sudo udevadm control --reload-rules"

    return 0
}


# https://flatpak.org/setup/Debian
# https://docs.flathub.org/docs/for-users/verification
#   (note providing --user flag would make it per-user, skipping need for sudo)
#
# useful commands:
#   - flatpak list --show-details
#   - list remotes: `flatpak remotes -d`
#   - flatpak info --show-permissions com.github.PintaProject.Pinta
#   - flatpak permission-show com.github.PintaProject.Pinta
#   - `flatpak run --verbose org.ferdium.Ferdium --enable-logging=stderr --v=1` -- run verbosely
#   - `flatpak info --show-permissions <app-id>` - shows the overall permissions
#   - if flatpak run hangs with no output whatsoever, check if we have some
#     hanging mounts (e.g. keybase has caused issues in the back): `for d in /*; do timeout 3 stat -f "$d" >/dev/null || echo "stuck: $d"; done`
# fyi:
# - ~/.var/app/ contains per-user app config
# - ~/.local/share/flatpak/overrides/global -- flatpak main overrides
install_flatpak() {
    # - flatseal is GUI app to manage perms
    #   - also avail as flatpak: https://flathub.org/en/apps/com.github.tchx84.Flatseal
    # - xdg-desktop-portal provides sandboxed programs mediated D-Bus interfaces
    #   for file access, URI opening, printing and similar desktop integration features
    #   - gtk version is one of its implementing backends we've chosen
    # - xdg-native-messaging-proxy is Native Messaging proxy for browsers running as Flatpaks; see https://github.com/flatpak/xdg-desktop-portal/issues/655
    #   note as one of the comments mentions, it still requires e.g. keepassXC to run natively
    install_block 'flatpak flatseal xdg-desktop-portal xdg-desktop-portal-gtk xdg-native-messaging-proxy' || return 1
    #exe 'sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo'  # <- normal/non-verified-only remote

    # by default we install from the 'verified' repo, taken from this secureblue comment:
    # https://www.reddit.com/r/linux/comments/1bq9d3b/flathub_now_marks_unverified_apps/kx1adws/ :
    exe 'sudo flatpak remote-add --if-not-exists --subset=verified flathub-verified https://flathub.org/repo/flathub.flatpakrepo'
    exe 'sudo flatpak remote-add --if-not-exists                   flathub-main https://flathub.org/repo/flathub.flatpakrepo'
}


# see https://wiki.archlinux.org/index.php/S.M.A.R.T.
# NOTE: at boot time we still need to explicitly enable smart for individual
#       drives; we likely have a systemd service that does it
#
# TODO: maybe instead of systemctl, enable smartd via     sudo vim /etc/default/smartmontools. Uncomment the line start_smartd=yes.   ?
# TODO: enable smart on all drives if not enabled & remove logic from common_startup?
#
# some commands:
# - get temp:  $ sudo smartctl -A /dev/nvme0n1 | grep '^Temperature'
# - check system service:  $ sudo systemctl status smartd.service
setup_smartd() {
    local conf notif tmpfile c

    conf='/etc/smartd.conf'
    notif="$BASE_DATA_DIR/scripts/smartdnotify"
    tmpfile="$TMP_DIR/.smartd_setup-$RANDOM"

    # - The -M test option causes a test email to be sent each time the smartd daemon starts (set in /etc/smartd.conf):
    #          DEVICESCAN -m address@domain.com -M test
    # - note -M still requires the usage of -m flag as well to function
    # - If  a  word  of  the  comma separated list to -m opt has the form '@plugin', a custom script
    #   /etc/smartmontools/smartd_warning.d/plugin is run and the word is removed from the list before sending mail
    # - -m <nomailer> -M exec /path/script  --  mailing is ignored completely
    # - -n standby,q  -- do not spin up platters if drive is in standby or sleep mode; q suppresses message stating check is skipped
    # - the -s option there schedules a short self-test every day between 2-3am, and an extended self test weekly on Saturdays between 3-4am
    # - -W 4,35,40 -- log changes of 4deg+, log when temp reaches 35deg, and log/mail warning when temp reaches 40
    #c='DEVICESCAN -a -o on -S on -n standby,q -s (S/../.././02|L/../../6/03) -W 4,35,40 -m smart_mail_alias -M exec /usr/local/bin/smartdnotify'  # TODO: create the script! from there we mail & notify; note script shouldn't write anything to stdout/stderr, otherwise it ends up in syslog
    is_f -nxm 'cannot configure smart' "$notif" || return 1
    c="DEVICESCAN -a -o on -S on -n standby,q -s (S/../.././02|L/../../6/03) -W 4,35,40 -m <nomailer> -M exec $notif"

    is_f -nm 'cannot configure smartd' "$conf" || return 1
    exe "cat '$conf' >| $tmpfile" || return 1
    exe "sed -i --follow-symlinks '/^DEVICESCAN.*$/d' '$tmpfile'"  # nuke previous setting
    exe "echo '$c' >> '$tmpfile'" || return 1
    exe "sudo install -m644 -CT '$tmpfile' '$conf'" || { err "installing [$tmpfile] failed w/ $?"; return 1; }

    exe 'sudo systemctl enable smartmontools.service'  # TODO needed or not, as in does the pkg by default install&enable this unit?
    exe 'sudo systemctl try-reload-or-restart smartmontools.service'  # apply our conf
}


# needed for wayland, see https://github.com/swaywm/sway/wiki/GTK-3-settings-on-Wayland
# also read this: https://wiki.archlinux.org/title/GTK#Wayland_backend
# - per https://michael.stapelberg.ch/posts/2026-01-04-wayland-sway-in-2026#font-rendering :
#   > under Wayland, GTK3 ignores the ~/.config/gtk-3.0/settings.ini configuration file and uses dconf exclusively
# - to see current gnome settings, do `dconf dump / | bat`
#  - note related to dconf is gsettings cmd that sets/gets values directly from the db
setup_gtk() {
    true  # TODO
}


# TODO: set up msmtprc for system (/etc/msmtprc ?) so sendmail works; don't forget to add aliases,
# eg 'smart_mail_alias' if we added smartd.conf DEVICESCAN option [-m smart_mail_alias]; refer to arch wiki for more info
setup_mail() {
    local acc
    local -a lieer_accounts

    # note this represents the dir under $mail_root, notmuch profile, and kpcx entry
    lieer_accounts=(
        'personal-gmailieer'
        'work-gmailieer'
    )

    is_noninteractive && { report "not running ${FUNCNAME[0]}() in non-interactive mode"; return 1; }

    if ! is_pkg_installed lieer; then
        err "lieer pkg not installed"; return 1
    fi

    confirm "NOTE PULLING THE MAIL CAN TAKE AGES -- continue?" || return
    select_items -h 'choose accounts to initialize' "${lieer_accounts[@]}" || return

    for acc in "${__SELECTED_ITEMS[@]}"; do
        _setup_lieer_account "$acc"
    done
}


# https://github.com/gauteh/lieer
# TODO: quite sure we can't continue with our recovered credentials and have
#       to re-auth, see https://github.com/gauteh/lieer/issues/298
_setup_lieer_account() {
    local acc="$1" acc_root nm_conf i marker

    # note we store mail in our nocow subvolume as some syncing tools perform
    # crazy amount of writes, see https://github.com/gauteh/lieer/issues/309
    # note this is also referenced in muttrc!
    acc_root="$BASE_DATA_DIR/nocow/mail/$acc"

    nm_conf="$HOME/.config/notmuch/$acc/config"

    is_f -nm "cannot setup account for [$acc]" "$nm_conf" || return 1
    # note we can't gate on .notmuch/, as the very first step creates it:
    marker="$acc_root/.prov-setup-done"
    [[ -f "$marker" ]] && { report "[$marker] exists, assuming mailbox set up"; return 0; }

    NOTMUCH_CONFIG="$nm_conf" notmuch new || { err "[notmuch new] failed w/ $?"; return 1; }  # note this will create necessary dir(s), including .notmuch
    exe "mkdir -p $acc_root/mail/{new,tmp,cur}"  # without this `gmi set -C $acc_root` complains "local repository not initialized: could not find mail dir structure"

    for i in .gmailieer.json .credentials.gmailieer.json; do
        [[ -e "$acc_root/$i" ]] && continue
        define_secret || return 1
        ( umask 077
          keepassxc-cli attachment-export -q -- "$KPXC_DB" "$acc" "$i" "$acc_root/$i" <<< "$KPXC_PASS"
        ) || { err "[$i] export for [$acc_root] failed w/ $?"; return 1; }
    done

    #NOTMUCH_CONFIG="$nm_conf" gmi init -C "$acc_root" || { err "[gmi init] failed w/ $?"; return 1; }
    #NOTMUCH_CONFIG="$nm_conf" gmi init -C $acc_root -c /path/to/our-lieer-google-oauth.secret.json  our.user@gmail.com || { err "[gmi init] failed w/ $?"; return 1; }
    #   - this is not needed/will fail if .gmailieer.json already exists (which it should)

    # to (re)-auth or oauth client (optionally append -f flag to force):
    #NOTMUCH_CONFIG="$nm_conf" gmi auth -C "$acc_root" -c <(keepassxc-cli attachment-export --stdout -q -- "$KPXC_DB" "$acc" 'google-oauth-credentials.json' <<< "$KPXC_PASS")

    NOTMUCH_CONFIG="$nm_conf" gmi pull -C "$acc_root" || { err "[gmi pull -C $acc_root] failed w/ $?"; return 1; }
    #   - performs the initial pull; after that [sync] command should be preferred
    NOTMUCH_CONFIG="$nm_conf" notmuch new || { err "[notmuch new] failed w/ $?"; return 1; }  # note this will create necessary dir(s), including .notmuch
    exe "sudo systemctl enable --no-warn 'checkmail@${acc}:gmailieer.timer'" || return 1  # note account:mbox_type is tied to checkmail service logic!
    touch -- "$marker"
}


# TODO: how does it compare to monit that debian appears to mention? https://www.debian.org/releases/trixie/release-notes/upgrading.en.html#stop-monitoring-systems
#       nope, monit is general process moniror, see https://mmonit.com/
setup_needrestart() {
    local target_confdir file dir filename
    local -a src_dirs

    readonly target_confdir='/etc/needrestart/conf.d'
    src_dirs=(
        "$CZ_DOTFILES/config_files/needrestart"
    )
    _add_variant_dirs src_dirs

    is_d -m 'skipping needrestart file(s) installation' "$target_confdir" || return 1

    for dir in "${src_dirs[@]}"; do
        is_d -qn "$dir" || continue
        for file in "$dir/"*; do
            [[ -s "$file" && "$file" =~ \.(conf)$ ]] || continue  # note we require certain suffix
            filename="$(basename -- "$file")"
            filename="$(_var_expand <<< "$filename")"  # replace the placeholder in filename in case it's templated servicefile
            _var_expand_install -sT "$file" "$target_confdir/$filename" || return 1
        done
    done
}


setup_logind() {
    local logind_conf logind_confd file

    readonly logind_conf='/etc/systemd/logind.conf'
    readonly logind_confd='/etc/systemd/logind.conf.d'
    file="$CZ_DOTFILES/config_files/logind.conf"

    is_f -m 'skipping configuring logind' "$logind_conf" "$file" || return 1

    if ! grep -Fq "$logind_confd" "$logind_conf"; then  # sanity; note drop-ins are still read if it's changed
        err "[$logind_confd] is not referenced/mentioned in [$logind_conf]! something's changed?"
    fi

    exe "sudo install -m644 -CTD '$file' '$logind_confd/custom.conf'" || { err "installing [$file] failed w/ $?"; return 1; }
    # logind is Type=notify-reload, so this doesn't affect running sessions (unlike a restart):
    exe 'sudo systemctl reload systemd-logind.service'
}


# expands our placeholders in given file(s) (or stdin if none given) to stdout.
# note $EUID is our regular user's, as this script refuses to run as root.
_var_expand() {
    sed --follow-symlinks -e "s/{USER_PLACEHOLDER}/$USER/g" -e "s/{UID_PLACEHOLDER}/$EUID/g" "$@"
}


# usage: _var_expand_install [-s] [-D|-T] [-m perms] [-V validate_cmd] infile dest
#   -V: command validating the var-expanded tmpfile (appended as its last arg)
#       before installing; returns 2 if validation fails.
_var_expand_install() {
    local OPTIND opt sudo install_opts perms validate_cmd in dest tmpfile

    install_opts='-C'
    perms=644  # default
    while getopts 'sDTm:V:' opt; do
        case "$opt" in
            s) sudo=1 ;;
            D|T) install_opts+="$opt" ;;
            m) perms="$OPTARG" ;;
            V) validate_cmd="$OPTARG" ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    in="$1"; dest="$2"
    tmpfile="$TMP_DIR/.expand-install-$RANDOM"

    is_f -nm "cannot install it into [$dest]" "$in" || return 1
    if [[ "$install_opts" == *T* ]]; then
        [[ -d "$dest" ]] && { err "with -T opt dest [$dest] cannot be a dir, but a target file"; return 1; }
    elif ! [[ -d "$dest" ]]; then
        [[ -e "$dest" ]] && { err "dest [$dest] is not a dir, but exists and is [$(file_type "$dest")]"; return 1; }
        [[ "$install_opts" != *D* ]] && { err "dest [$dest] is not a dir and -D flag not provided"; return 1; }
    else
        dest+="/${in##*/}"  # otherwise it'd be installed under our tmpfile's name
    fi
    exe "_var_expand '$in' >| '$tmpfile'" || { err "expanding vars in [$in] failed"; return 1; }
    if [[ -n "$validate_cmd" ]]; then
        exe "$validate_cmd '$tmpfile'" || { err "[$in] failed validation [$validate_cmd], not installing it"; rm -- "$tmpfile"; return 2; }
    fi
    exe "${sudo:+sudo }install -m$perms $install_opts '$tmpfile' '$dest'" || { err "installing [$in] to [$dest] failed"; return 1; }
    rm -- "$tmpfile"
    return 0
}


# to temporarily disable lid-switch events:   systemd-inhibit --what=handle-lid-switch sleep 1d
# Note: for env variables, see https://wiki.archlinux.org/title/Systemd/User#Environment_variables
#       likely reasonable to create .conf file in ~/.config/environment.d/ dir
#       alternatively, we already call $ systemctl --user --wait import-environment
#       from our .xsession file
# cmds:
# - see failed services:  sudo systemctl --failed
setup_systemd() {
    local global_sysd_target usr_sysd_target dir i
    local -a global_sysd_src usr_sysd_src
    local -a installed_global installed_user  # (attempted) installations, appended to by __process()
    local -a changed_global changed_user  # units whose unit file or drop-ins changed, see __changed()

    readonly global_sysd_target='/etc/systemd/system'  # from https://wiki.debian.org/systemd#Creating_or_altering_services
    readonly usr_sysd_target="$HOME/.config/systemd/user"
    global_sysd_src=(
        "$CZ_DOTFILES/config_files/systemd/global"
    )
    usr_sysd_src=(
        "$CZ_DOTFILES/config_files/systemd/user"
    )
    _add_variant_dirs global_sysd_src
    _add_variant_dirs usr_sysd_src

    is_d -m 'skipping systemd file(s) installation' "$global_sysd_target" || return 1
    ensure_d "$usr_sysd_target" || return 1

    __unit_links() {  # usage: __unit_links my-unit[@].<type>  -> NUL-delimited paths on stdout
        local unit="$1" dir="$2"

        local pat=${unit//\\/\\\\}  # escape backslashes for find's glob matching
        local name=$pat
        [[ $unit == *@.* ]] && name=${pat/@./@*.}  # template unit

        find "$dir" -maxdepth 2 -type l -lname "*/$pat" \
          \( \
               \( ! -path "$dir/*/*" ! -name "$pat" \) \
            -o -path "$dir/*.wants/$name" \
            -o -path "$dir/*.requires/$name" \
            -o -path "$dir/*.upholds/$name" \
          \) -print0
    }

    # remove existing unit links, and re-enable this unit (or its instances, if
    # processing a templated unit)
    __clean_links_and_enable() {
        local user sudo unit dir
        local -a links instances

        [[ "$1" == --user ]] && { readonly user='--user'; shift; } || sudo=sudo
        unit="$1"; dir="$2"
        mapfile -d '' links < <(__unit_links "$unit" "$dir")
        #printf '%s\n' "${links[@]}"  # dry-run: show what would be removed
        if [[ "$unit" == *@.* ]]; then
            # Record unique enabled template instance names (dependency links only, not aliases)
            local l base
            local -A seen
            for l in "${links[@]}"; do
                [[ $l == */*.@(wants|requires|upholds)/* ]] || continue  # note this needs extglob
                base=${l##*/}
                [[ -z ${seen[$base]} ]] && { seen[$base]=1; instances+=("$base"); }
            done
        else
            instances=("$unit")  # if not a template unit, then always track for enabling
        fi
        #printf 'instances: %s\n' "${instances[@]}"  # dry-run/debug

        # Delete all links:
        (( ${#links[@]} )) && $sudo rm -- "${links[@]}"
        # Re-enable unit (including template instance(s)!):
        # note do not use the '--now' flag with `systemctl enable`, as some units
        # might be listening on something like sleep.target or battery.target - those shouldn't be started like that!
        if (( ${#instances[@]} )); then
            exe "${sudo:+sudo }systemctl ${user:+--user }enable --no-reload --no-warn -- ${instances[*]}" || err "enabling ${user:+user}${sudo:+global} systemd unit [$unit] failed w/ [$?]"
        fi
    }

    # warn-only, as it also fails if e.g. a unit's executable isn't installed (yet):
    __verify_unit() {
        local inf="$1" unit="$2" user="$3" sudo=sudo d out

        [[ "$unit" == *@.* ]] && return 0  # templates can't be verified as-is
        # verify system units as root, as e.g. executability of ExecStart= binaries is
        # checked w/ the caller's perms, and some are only executable by their service user:
        [[ -n "$user" ]] && unset sudo
        d="$(mkt sysd-verify)" || return 0
        _var_expand "$inf" > "$d/$unit" \
            && out="$($sudo systemd-analyze ${user:+--user} verify --man=no -- "$d/$unit" 2>&1)" \
            || err "[$unit] failed [systemd-analyze verify], installing anyway:\n$out"
        rm -rf -- "$d"
    }

    __installed() {
        [[ -n "$user" ]] && installed_user+=("$1") || installed_global+=("$1")
    }

    # records a unit whose config changed, so running ones can be reported for restarting
    # (we don't restart them ourselves, e.g. restarting keepassxc locks its dbs):
    __changed() {
        [[ -n "$user" ]] && changed_user+=("$1") || changed_global+=("$1")
    }

    # reports which of given units are running, ie need restarting for their changed config to
    # apply; for template units their running instances are reported:
    __report_restart_needed() {  # usage: __report_restart_needed [--user] unit...
        local user unit
        local -a active instances

        [[ "$1" == --user ]] && { user=--user; shift; }
        for unit in "$@"; do
            if [[ "$unit" == *@.* ]]; then
                mapfile -t instances < <(systemctl $user list-units --plain --no-legend --state=active -- "${unit/@./@*.}" | awk '{print $1}')
                active+=("${instances[@]}")
            else
                systemctl $user is-active --quiet -- "$unit" && active+=("$unit")
            fi
        done

        (( ${#active[@]} )) || return 0
        report "running ${user:+user }units w/ changed config, restart them for it to apply: $(printf '%s\n' "${active[@]}" | sort -u | paste -sd ' ')"
    }

    # stops & disables a unit we're about to prune; for drop-ins only records their unit as
    # changed. complements __clean_links_and_enable(), which only handles units still in our repo:
    __disable_stale() {  # usage: __disable_stale [--user] /path/to/unit/or/dropin
        local user sudo=sudo unit d
        local -a links

        [[ "$1" == --user ]] && { user=--user; unset sudo; shift; }
        d="${1%/*}"
        [[ "$d" == *.d ]] && { d="${d##*/}"; __changed "${d%.d}"; return 0; }
        [[ "$1" == *.@(service|socket|timer|path|mount|automount|swap|target|slice) ]] || return 0
        unit="${1##*/}"

        if [[ "$unit" == *@.* ]]; then
            # a template can't be stopped itself, only its (running) instances:
            $sudo systemctl $user stop -- "${unit/@./@*.}"
            # instances' enable-links, as found by __unit_links (also used by __clean_links_and_enable):
            mapfile -d '' links < <(__unit_links "$unit" "${1%/*}")
            (( ${#links[@]} )) && $sudo rm -f -- "${links[@]}"
        fi
        $sudo systemctl $user disable --now -- "$unit"
    }

    __process() {
        local user sudo dir tdir node unit t f

        [[ "$1" == --user ]] && { readonly user='--user'; shift; } || sudo='-s'
        readonly dir="$1"; readonly tdir="$2"  # indir, target_dir

        is_d -nq "$dir" || return 1
        for node in "$dir/"*; do
            unit="$(basename -- "$node")"  # or  unit=${node##*/}
            unit="$(_var_expand <<< "$unit")"  # replace the placeholder in filename in case it's templated servicefile

            # valid systemd units listed @ https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html
            # as of '25 they are (ctrl+f following line in above page): ".service", ".socket", ".device", ".mount", ".automount", ".swap", ".target", ".path", ".timer", ".slice", or ".scope".
            # note .device & .scope should not be allowed
            if [[ -f "$node" && "$node" == *.@(service|socket|timer|path|mount|automount|swap|target|slice) ]]; then
                __verify_unit "$node" "$unit" "$user"
                __installed "$tdir/$unit"
                cmp -s -- <(_var_expand "$node") "$tdir/$unit" || __changed "$unit"
                _var_expand_install $sudo -T "$node" "$tdir/$unit" || continue
                __clean_links_and_enable $user "$unit" "$tdir"
            elif [[ "$node" == *.d ]] && is_d -nq "$node"; then
                t="$tdir/$unit"
                for f in "$node/"*; do
                    [[ "$f" == *.conf ]] && is_f -n "$f" || continue  # note we require certain suffix
                    __installed "$t/$(basename -- "$f")"
                    ensure_d $sudo "$t" || continue
                    cmp -s -- <(_var_expand "$f") "$t/$(basename -- "$f")" || __changed "${unit%.d}"
                    _var_expand_install $sudo -T "$f" "$t/$(basename -- "$f")" || continue  # or  ${f##*/}
                done
            fi
        done
    }

    # global/system systemd files:
    for dir in "${global_sysd_src[@]}"; do
        __process "$dir" "$global_sysd_target" || continue
    done
    prune_stale_installs -s -c __disable_stale  systemd-global "${installed_global[@]}"

    # user systemd files:
    #
    # Note that user services will only run while a user is logged in unless we
    # explicitly enable them to run at boot with `sudo loginctl enable-linger $USER`;
    # "linger" means remain after logout, but also start at boot.
    #
    # Without linger, logging out of our last session stops user@$EUID.service and removes /run/user/$EUID,
    # so the dbus bind mounts go stale on the next login, so systemd system/global units binding it would
    # fail (we might bind that dir for dbus, e.g. to send notifications).
    # Lingering keeps the user manager and its runtime directory alive across logouts.
    exe "sudo loginctl enable-linger $USER"

    for dir in "${usr_sysd_src[@]}"; do
        __process --user "$dir" "$usr_sysd_target" || continue
    done
    prune_stale_installs -c '__disable_stale --user'  systemd-user "${installed_user[@]}"

    # enable our dbus proxy instances:
    for i in notify signal copyq; do
        i="dbus-proxy@${i}.service"
        is_d -m 'cannot enable its systemd unit' "$HOME/.config/systemd/user/${i}.d" || continue
        exe "systemctl --user enable --no-warn '$i'"
    done
    # ...and disable the ones whose rules drop-in got pruned above:
    for i in "$HOME/.config/systemd/user/"*.wants/dbus-proxy@*.service; do
        i="${i##*/}"
        [[ -d "$HOME/.config/systemd/user/${i}.d" ]] || exe "systemctl --user disable --now --no-warn '$i'"
    done

    # reload the rules in case existing rules changed:
    exe 'systemctl --user daemon-reload'  # --user flag manages the user services under ~/.config/systemd/user/
    exe 'sudo systemctl daemon-reload'

    __report_restart_needed "${changed_global[@]}"
    __report_restart_needed --user "${changed_user[@]}"

    unset __process __clean_links_and_enable __unit_links __verify_unit __installed __changed __disable_stale __report_restart_needed
}


# SS is the keyring implementation
# - to see which program acts as secret service: `busctl --user status org.freedesktop.secrets`
#
setup_secret_service() {
    if is_pkg_installed  gnome-keyring; then
        MANUAL_STEPS+=('setup default keyring via seahorse if using gnome-keyring (TODO: think keyring needs to be named login)')
        setup_gnome_keyring_pam_module
    else
        setup_keepassxc_ss
    fi
}


setup_keepassxc_ss() {
    local t="${XDG_DATA_HOME:-${HOME}/.local/share}/dbus-1/services/org.freedesktop.secrets.service"

    # make sure gnome-keyring is not installed, as it depends to be
    # suggestion/recommendation of _many_ pkgs; note this implies we
    # have some other secret service implementation in use.
    exe "sudo apt-mark hold  gnome-keyring libpam-gnome-keyring"

    # make secret service d-bus activatable. {{{
    # without it, running $ secret-tool lookup nheko user    will error:
    #    > secret-tool: The name org.freedesktop.secrets was not provided by any .service files
    # ...instead of launching keepassxc.

    # from https://github.com/keepassxreboot/keepassxc/issues/6274#issuecomment-810983553 or
    # https://keepassxc.org/docs/KeePassXC_UserGuide#_enabling_the_integration :
    #cat >| "$t" <<EOF
#[D-BUS Service]
#Name=org.freedesktop.secrets
#Exec=/usr/bin/keepassxc
#EOF
    # instead of directly exec'ing keepassxc, we start systemd service per https://stackoverflow.com/a/31725112/1803648 :
    install -DCTm644 <(cat <<EOF
[D-BUS Service]
Name=org.freedesktop.secrets
Exec=/bin/false
SystemdService=keepassxc.service
EOF
) "$t" || err "installing into [$t] failed w/ $?"
    # }}}

    # copy over fresh keyring db if it doesn't exist:
    if ! [[ -s "$KRING" ]]; then
        if [[ -d "$LUKS_USB" ]]; then
            # TODO: why are we running this as sudo?:
            exe "sudo install -m600 -CT --group=$USER --owner=$USER '$KPXC_KRING_DB' '$KRING'"
        else
            err "USB [$LUKS_USB] not mounted, cannot init our secret service/keyring db; make sure to do this manually!"
        fi
    fi
}

# unlock default keyring on login, only needed if using gnome-keyring.
# note your keyring passwd needs to match user login passwd.
#
# - consider ssh integration, see https://wiki.archlinux.org/title/GNOME/Keyring#SSH_keys
#
# see also: https://wiki.gnome.org/Projects/GnomeKeyring/Pam/Manual
#
# TODO: should we perhaps see if the line exists, but is commented out?
#       note hyphen might be a valid comment-character for PAM files
setup_gnome_keyring_pam_module() {
    # per https://wiki.archlinux.org/title/GNOME/Keyring#PAM_step
    # this should only be used if not using DM/display manager:
    [[ -n "$DISPLAY_MANAGER_INSTALLED" ]] && return

    local f='/etc/pam.d/login'

    is_f "$f" || return 1
    install_block 'libpam-gnome-keyring' || return 1  # PAM module to unlock the GNOME keyring upon login

    # note also check the common-* files login @includes, as the pkg's pam-auth-update profile may add them there:
    if ! grep -Eqs '^auth\s+optional\s+pam_gnome_keyring.so' "$f" /etc/pam.d/common-auth; then
        exe "echo 'auth       optional     pam_gnome_keyring.so' | sudo tee -a '$f' > /dev/null"
    fi

    if ! grep -Eqs '^session\s+optional\s+pam_gnome_keyring.so\s+auto_start' "$f" /etc/pam.d/common-session; then
        exe "echo 'session    optional     pam_gnome_keyring.so auto_start' | sudo tee -a '$f' > /dev/null"
    fi

    # to update keyring's passwd during user passwd change, make sure "password optional	pam_gnome_keyring.so" is somewhere in /etc/pam.d/*passw*;
    # note it's not necessarily under $f, could be in file(s) sourced by it:
    f='/etc/pam.d/passwd'
    is_f "$f" || return 1
    if ! grep -REq '^password\s+optional\s+pam_gnome_keyring.so' /etc/pam.d/; then
        exe "echo 'password	optional	pam_gnome_keyring.so' | sudo tee -a '$f' > /dev/null"
    fi
}


# https://github.com/google/xsecurelock/#special-notes-for-freebsd-and-netbsd
# without this setuid bit setting you'll get following err in journal:
# > authproto_pam[163261]: pam_unix(common-auth:account): setuid failed: Operation not permitted
# - see also: https://github.com/google/xsecurelock/issues/186
# TODO: x11
setup_xsecurelock() {
    local f='/usr/libexec/xsecurelock/authproto_pam'
    is_pkg_installed  xsecurelock || return 1
    is_f "$f" || return 1
    exe "sudo chmod u+s '$f'" || return 1
    exe -c 0,2 "sudo dpkg-statoverride --add root root 4755 '$f'"  # exits w/ 2 if override already exists
}


# https://wiki.debian.org/AppArmor/HowToUse
# note profiles from apparmor-profiles are not installed by default; to do that, don
# $ sudo cp /usr/share/apparmor/extra-profiles/usr.bin.example /etc/apparmor.d/   # to install profile
# $ sudo aa-complain /etc/apparmor.d/usr.bin.example   # set profile to complain mode
#
# good resource: https://documentation.ubuntu.com/server/how-to/security/apparmor/index.html
# note minor changes to profiles can be done under /etc/apparmor.d/local/
# some commands:
#   - view current status of aa profles:
#     sudo apparmor_status
#   - place profile into complain mode:
#     sudo aa-complain /path-to-bin
#   - place profile into enforce mode:
#     sudo aa-enforce /path-to-bin
#   - load a profile into kernel; -r option makes modifications to take effect:
#     sudo apparmor_parser -r /etc/apparmor.d/profile.name
#   - reload all profiles:
#     sudo systemctl reload apparmor.service
#   - scan apparomor audit messages, review them & update the profiles:
#     sudo aa-logprof
setup_apparmor() {
    [[ "$(</sys/module/apparmor/parameters/enabled)" != Y ]] && err 'apparmor not enabled!'  # sanity
    add_to_group  adm  # adm used for system monitoring tasks; members can read log files etc

    # disable the (complain-mode only, so protection-less) notify-send profile: it fails connect()
    # to sockets bind-mounted into systemd service namespaces with EACCES ("Failed name lookup -
    # disconnected path"), even in complain mode; this breaks notifications from our sandboxed services
    # going through dbus-proxy@notify (e.g. earlyoom). Fixing it would need the attach_disconnected
    # profile flag, which can't be set via local/ includes.
    local profile='/etc/apparmor.d/notify-send'
    if [[ -s "$profile" && ! -e "/etc/apparmor.d/disable/${profile##*/}" ]]; then
        exe "sudo ln -s '$profile' /etc/apparmor.d/disable/" && exe "sudo apparmor_parser -R '$profile'"
    fi

    # our aa-notify.service user unit reads auditd's log as an adm group member, w/o the sudo that
    # https://wiki.debian.org/AppArmor/HowToUse suggests. Debian's auditd already defaults to
    # 'log_group = adm' (and sets the log dir/file perms accordingly); this just enforces it:
    if is_pkg_installed 'auditd'; then
        local auditd_conf='/etc/audit/auditd.conf'

        if is_f -m 'cannot set auditd log_group' "$auditd_conf" && ! sudo grep -Eq '^log_group\s*=\s*adm$' "$auditd_conf"; then
            exe "sudo sed -i --follow-symlinks -E 's/^(log_group\s*=).*/\1 adm/' '$auditd_conf'" \
                && exe 'sudo service auditd restart'  # auditd refuses systemctl restart (RefuseManualStop=yes)
        fi
    fi
}


# bubblebox being our own bubblewrap launcher
#
# other alternatives:
# - firejail; larger attack surface (https://madaidans-insecurities.github.io/linux.html#firejail), but _way_ easier to use
#   - https://github.com/netblue30/firejail
#   - comparison to bubblewrap, docker etc: https://github.com/netblue30/firejail/wiki/Frequently-Asked-Questions#how-does-it-compare-with-docker-lxc-nspawn-bubblewrap
# - am: (appimage package manager that also does sandboxing)  https://github.com/ivan-hc/AM
#   - somewhat similar is https://github.com/mijorus/gearlever (avail as flatpak lol)
# - systemd-nspawn
# - good hackernews on the topic: https://news.ycombinator.com/item?id=36681912
# see also:
# - https://github.com/igo95862/bubblejail
# - https://gist.github.com/ageis/f5595e59b1cddb1513d1b425a323db04  (hardening via systemd)
setup_bubblebox() {
    exe "systemctl enable --user --no-warn 'ai-agent-ssh-agent@dev-work.service'"
    exe "systemctl enable --user --no-warn 'ai-agent-ssh-agent@dev-personal.service'"
}


setup_hosts() {
    local file tmpfile current_hostline

    readonly file="$CZ_DOTFILES/config_files/hosts-header.tmpl"
    readonly tmpfile="$TMP_DIR/hosts.head-$RANDOM"

    _extract_current_hostname_line() {
        local current="$(grep -E '^127\.0\.1\.1\s+' "$1")"
        if ! is_single "$current"; then
            err "[$1] contained either more or less than 1 line(s) containing our hostname. check manually."
            return 1
        fi
        echo "$current"
    }

    is_f -m "won't install [$file]" "$file" /etc/hosts || return 1
    current_hostline="$(_extract_current_hostname_line /etc/hosts)" || return 1
    exe "sed -e 's/{HOSTS_LINE_PLACEHOLDER}/$current_hostline/g' -e 's/{HOSTNAME}/$HOSTNAME/g' '$file' >| '$tmpfile'" || { err; return 1; }

    exe "sudo install -m644 -CT --backup=numbered '$tmpfile' /etc/hosts.head" || { err "installing [$tmpfile] failed w/ $?"; return 1; }
    exe "rm -- '$tmpfile'"
    unset _extract_current_hostname_line
}


setup_sudoers() {
    local sudoers_dest file

    sudoers_dest='/etc/sudoers.d'
    file="$CZ_DOTFILES/config_files/00_sudoers_first"

    is_d -m 'skipping sudoers file installation' "$sudoers_dest" || return 1
    is_f -m "won't install it" "$file" || return 1

    _var_expand_install -sT -m440 -V 'sudo visudo -cqf' "$file" "$sudoers_dest/sudoers"
}


# https://wiki.debian.org/UnattendedUpgrades for unattended-upgrades setup
#   - note this link redirects to https://wiki.debian.org/PeriodicUpdates as of '26
# NOTE: some resources actually recommend _against_ unattended-upgrades on testing! (as described in 02periodic hdr)
setup_apt_dpkg() {
    local apt_dir file dest i

    readonly apt_dir='/etc/apt'

    is_d -m 'skipping apt conf installation' "$apt_dir" || return 1
    for i in \
            "00-main.pref:$apt_dir/preferences.d" \
            "debian.sources:$apt_dir/sources.list.d" \
            "02periodic:$apt_dir/apt.conf.d" \
            'dpkg-excludes:/etc/dpkg/dpkg.cfg.d' \
                ; do
        file="$CZ_DOTFILES/config_files/apt_conf/${i%%:*}"
        dest="${i#*:}"
        is_f -nm "won't install it" "$file" || continue
        exe "sudo install -m644 -C '$file' '$dest'" || { err "installing [$file] failed w/ $?"; return 1; }
    done

    # debian installer writes its own entries into sources.list; next to our debian.sources
    # they'd be duplicates (apt warns about targets configured multiple times), so move it
    # aside, but only if all its active entries point to debian's own repos:
    file="$apt_dir/sources.list"
    if [[ -s "$apt_dir/sources.list.d/debian.sources" ]] && grep -Eq '^\s*deb(-src)?\s' "$file" 2>/dev/null; then
        if grep -E '^\s*deb(-src)?\s' "$file" | grep -Evq '\s(https?|mirror\+[a-z]+)://([a-z0-9.-]+\.)?debian\.org/'; then
            err "[$file] has active non-debian.org entries; not moving it aside, review it manually"
        else
            exe "sudo mv -- '$file' '${file}.bak'" || { err "moving [$file] aside failed w/ $?"; return 1; }
        fi
    fi

    retry 2 "sudo apt-get ${APT_OPTS:+$APT_OPTS }update" || err "apt-get update failed with $?"

    if [[ "$MODE" -eq 1 ]]; then
        retry 2 "sudo apt-get upgrade --without-new-pkgs ${APT_OPTS:+$APT_OPTS }" || err "[apt-get upgrade] failed with $?"
        retry 2 "sudo apt-get dist-upgrade ${APT_OPTS:+$APT_OPTS }" || err "[apt-get dist-upgrade] failed with $?"
    fi
}


# symlinked crontabs don't work!
# TODO: DEPRECATED
setup_crontab() {
    local cron_dir weekly_crondir file i

    readonly cron_dir='/etc/cron.d'  # where crontab will be installed at
    readonly file="$CZ_DOTFILES/config_files/crontab"
    readonly weekly_crondir='/etc/cron.weekly'

    is_d -m 'skipping crontab installation' "$cron_dir" || return 1

    if is_f -m "won't install it" "$file"; then
        _var_expand_install -sT "$file" "$cron_dir/$(basename -- "$file")" || return 1
    fi

    # install/link weekly scripts:
    is_d -m 'skipping weekly scripts installation' "$weekly_crondir" || return 1
    for i in \
            hosts-block-update \
                ; do
        i="$BASE_DATA_DIR/scripts/$i"
        is_f -nm "can't dump into $weekly_crondir" "$i" || continue

        #create_link -s "$i" "${weekly_crondir}/"  # linked crontabs don't work!
        exe "sudo install -m644 -CT '$i' '$weekly_crondir/$(basename -- "$i")'" || { err "installing [$i] failed w/ $?"; return 1; }
    done
}


# pass '-s' or '--sudo' as first arg to execute as sudo
# TODO: {mv, cp, ln, install} commands have --backup option (eg. --backup=numbered)
#
backup_original_and_copy_file() {
    local sudo file dest_dir filename i

    [[ "$1" == -s || "$1" == --sudo ]] && { shift; readonly sudo=sudo; }
    readonly file="$1"          # full path of the file to be copied
    readonly dest_dir="${2%/}"  # full path of the destination directory to copy to

    readonly filename="$(basename -- "$file")"

    $sudo test -d "$dest_dir" || { err "second arg [$dest_dir] was not a dir"; return 1; }
    [[ "$dest_dir" == *.d ]] && err "sure we want to be backing up in [$dest_dir]?"  # sanity

    # back up the destination file, if it already exists and differs from new content:
    if $sudo test -f "$dest_dir/$filename"; then
        $sudo cmp -s "$file" "$dest_dir/$filename" && return 0  # same contents, bail
        local -a old_suffixes

        # collect older .orig files' suffixes and increment latest value for the new file:
        while IFS= read -r -d $'\0' i; do
            i="${i##*.}"
            is_digit "$i" && old_suffixes+=("$i")
        done < <($sudo find -L "$dest_dir/" -maxdepth 1 -mindepth 1 -type f -regextype posix-extended -regex ".*/${filename}\.orig\.[0-9]+$" -print0)

        i=0  # default
        if [[ ${#old_suffixes[@]} -gt 0 ]]; then
            i="$(printf '%d\n' "${old_suffixes[@]}" | sort -rn | head -n1)"  # take largest (ie latest) suffix value
            is_digit "$i" || { err "last found suffix was not digit: [$i]; setting suffix to RANDOM"; i="$RANDOM"; } && (( i++ ))  # note (( i++ )) errors if i=0, but it increments just fine
        fi

        exe "$sudo cp -- '$dest_dir/$filename' '$dest_dir/${filename}.orig.$i'"  # TODO: should we mv instead?
    fi

    exe "$sudo cp -- '$file' '$dest_dir'"
}


# !! note the importance of optional trailing slash for $install_dir param;
clone_repo_subdir() {
    local repo path install_dir hub tmpdir

    readonly repo="$1"  # 'user/repo' format
    readonly path="${2#/}"  # note remove leading slash
    install_dir="$3"  # if has trailing / then $(basename $path) won't be appended, i.e. install_dir itself gets replaced by $path; so don't pass e.g. './'
    readonly hub=${4:-github.com}  # OPTIONAL; defaults to github.com;

    [[ -z "$install_dir" ]] && { err "need to provide target directory."; return 1; }
    [[ "$install_dir" != */ ]] && install_dir+="/$(basename -- "$path")"

    tmpdir="$(mkt clone-repo-subdir)" || return 1
    exe "git clone -n --depth=1 --filter=tree:0 https://$hub/${repo}.git '$tmpdir'" || { err "cloning [$hub/$repo] failed w/ $?"; return 1; }
    exe "git -C '$tmpdir' sparse-checkout set --no-cone $path" || return 1
    exe "git -C '$tmpdir' checkout" || return 1
    [[ -e "$tmpdir/$path" ]] || { err "[$path] not found in [$hub/$repo]"; return 1; }

    # only replace existing installation once the new one has been fetched:
    if [[ -d "$install_dir" ]]; then
        rm -rf -- "$install_dir" || { err "removing existing install_dir [$install_dir] failed w/ $?"; return 1; }
    fi
    exe "mv -- '$tmpdir/$path' '$install_dir'" || return 1
    rm -rf -- "$tmpdir"
    #exe "git -C '$install_dir' pull" || return 1
}


# !! note the importance of optional trailing slash for $install_dir param;
clone_or_pull_repo() {
    local repo install_dir hub

    readonly repo="$1"  # 'user/repo' format
    install_dir="$2"  # if has trailing / then $repo won't be appended, eg pass './' to clone to $PWD
    readonly hub=${3:-github.com}  # OPTIONAL; defaults to github.com;

    [[ -z "$install_dir" ]] && { err "need to provide target directory."; return 1; }
    [[ "$install_dir" != */ ]] && install_dir+="/${repo##*/}"  # append the repo part, i.e. sans org/user

    if ! [[ -d "$install_dir/.git" ]]; then
        exe "git clone --recursive -j8 https://$hub/${repo}.git '$install_dir'" || { err "cloning [$hub/$repo] failed w/ $?"; return 1; }

        exe "git -C '$install_dir' remote set-url origin git@${hub}:${repo}.git" || return 1
        exe "git -C '$install_dir' remote set-url --push origin git@${hub}:${repo}.git" || return 1
    elif is_ssh_key_loaded; then
        exe "git -C '$install_dir' pull" || { err "git pull for [$hub/$repo] failed w/ $?"; return 1; }  # TODO: retry?
        exe "git -C '$install_dir' submodule update --init --recursive" || return 1  # make sure to pull submodules
    else
        err "cannot pull [$hub/$repo] -- ssh keys not loaded"
        return 1
    fi
}


# tip: run "exportfs -v" to show all exported nfs shares
# loads of mounting examples also @ https://help.ubuntu.com/community/Fstab
install_nfs_server() {
    local nfs_conf client_ip share

    readonly nfs_conf='/etc/exports'

    confirm "wish to install & configure NFS server?" || return 1
    is_laptop && ! confirm "you're on laptop; sure you wish to install NFS server?" && return 1

    install_block 'nfs-kernel-server' || { err "unable to install nfs-kernel-server. aborting NFS server install/config."; return 1; }

    is_f -m 'skipping NFS server installation' "$nfs_conf" || return 1

    while true; do
        confirm "$(report "add ${client_ip:+another }client IP for the exports list?")" || break

        read -rp "enter client ip: " client_ip
        is_valid_ip "$client_ip" || { err "not a valid ip: [$client_ip]"; continue; }

        read -rp "enter share to expose (leave blank to default to [$NFS_SERVER_SHARE]): " share
        share=${share:-"$NFS_SERVER_SHARE"}
        [[ "$share" != /* ]] && { err "share needs to be defined as full path."; continue; }
        is_d "$share" || continue

        # TODO: automate multi client/range options:
        # entries are basically:         directory machine1(option11,option12) machine2(option21,option22)
        # to set a range of ips, then:   directory 192.168.0.0/255.255.255.0(ro)
        # Other interesting options (see https://dietpi.com/blog/?p=3581#improving_security & https://wiki.archlinux.org/title/NFS):
        # - root_squash - Maps requests from the root user on the client to an anonymous user
        # - all_squash - Maps all user and group IDs to the anonymous user
        if ! grep -q "${share}.*${client_ip}" "$nfs_conf"; then
            report "adding [$share] for $client_ip to $nfs_conf"
            exe "echo $share ${client_ip}\(rw,sync,no_subtree_check\) | sudo tee -a $nfs_conf > /dev/null"
        else
            report "an entry for exposing [$share] to $client_ip is already present in $nfs_conf"
        fi
    done

    # exports the shares:
    exe 'sudo exportfs -ra'

    return 0
}


# fstab entries are ok only if we're a desktop, and the NFS server is _always_ on
# TODO: consider moving from fstab to systemd mount @ /run/systemd/generator/
_install_nfs_client_stationary() {
    local fstab mountpoint nfs_share default_mountpoint server_ip prev_server_ip changed

    readonly fstab='/etc/fstab'
    readonly default_mountpoint='/mnt/nfs'

    local -a mounted_shares used_mountpoints

    is_f -m 'cannot add fstab entry' "$fstab" || return 1

    prev_server_ip="$SERVER_IP"  # default

    while true; do
        confirm "$(report "add ${server_ip:+another }NFS server entry to fstab?")" || break

        read -rp "enter server ip${prev_server_ip:+ (leave blank to default to [$prev_server_ip])}: " server_ip
        : "${server_ip:=$prev_server_ip}"
        is_valid_ip "$server_ip" || { err "not a valid ip: [$server_ip]"; continue; }

        read -rp "enter local mountpoint to mount NFS share to (leave blank to default to [$default_mountpoint]): " mountpoint
        : "${mountpoint:=$default_mountpoint}"
        list_contains "$mountpoint" "${used_mountpoints[@]}" && { report "selected mountpoint [$mountpoint] has already been used for previous definition"; continue; }
        create_mountpoint "$mountpoint" || continue

        read -rp "enter remote share to mount (leave blank to default to [$NFS_SERVER_SHARE]): " nfs_share
        : "${nfs_share:=$NFS_SERVER_SHARE}"
        list_contains "${server_ip}${nfs_share}" "${mounted_shares[@]}" && { report "selected [${server_ip}:${nfs_share}] has already been used for previous definition"; continue; }
        [[ "$nfs_share" != /* ]] && { err "remote share needs to be defined as full path."; continue; }

        # note no timeo/rsize/wsize: those were NFSv2/UDP-era values, kernel defaults/negotiation are better;
        # default 'hard' is intentional for stationary hosts, as 'soft' risks silent data corruption on rw mounts (see nfs(5)):
        if ! grep -q "${server_ip}:${nfs_share}.*${mountpoint}" "$fstab"; then
            report "adding [${server_ip}:$nfs_share] mounting to [$mountpoint] in $fstab"
            exe "echo ${server_ip}:${nfs_share} ${mountpoint} nfs noauto,x-systemd.automount,x-systemd.mount-timeout=10,_netdev,x-systemd.device-timeout=10,x-systemd.idle-timeout=1min,nosuid,nodev 0 0 \
                    | sudo tee -a $fstab > /dev/null"
            changed=1
        else
            err "an NFS share entry for [${server_ip}:${nfs_share}] in $fstab already exists."
        fi

        prev_server_ip="$server_ip"
        used_mountpoints+=("$mountpoint")
        mounted_shares+=("${server_ip}${nfs_share}")
    done

    # force fstab reload & mount the new remote share(s):
    [[ -n "$changed" ]] && exe 'sudo systemctl daemon-reload' && exe "sudo systemctl restart remote-fs.target local-fs.target"

    return 0
}


# more lax mounting than fstab mountpoints
_install_nfs_client_laptop() {
    local autofs_d root_confd filename i changed target

    readonly autofs_d='/etc/auto.master.d'
    readonly root_confd="$CZ_DOTFILES/config_files/autofs"

    install_block 'autofs' || { err "unable to install autofs. aborting NFS client install/config."; return 1; }

    is_d -m 'cannot add autofs NFS config' "$autofs_d" || return 1
    is_d -nq "$root_confd" || return 0

    for i in "$root_confd/servers/"*; do
        [[ -f "$i" ]] || continue
        filename="$(basename -- "$i")"
        [[ "$filename" == auto.* ]] || { err "incorrect filename for autofs server definition: [$filename]"; continue; }
        target="/etc/$filename"
        cmp -s "$i" "$target" && continue  # no changes
        exe "sudo install -m644 -CT '$i' '$target'" || { err "installing [$i] failed w/ $?"; return 1; }
        changed=1
    done

    for i in "$root_confd/master.d/"*; do
        [[ -f "$i" ]] || continue
        filename="$(basename -- "$i")"
        [[ "$filename" == *.autofs ]] || { err "incorrect filename for autofs master.d definition: [$filename]"; continue; }
        target="$autofs_d/$filename"
        cmp -s "$i" "$target" && continue  # no changes
        exe "sudo install -m644 -CT '$i' '$target'" || { err "installing [$i] failed w/ $?"; return 1; }
        changed=1
    done

    [[ -n "$changed" ]] && exe 'sudo service autofs reload'

    return 0
}


install_nfs_client() {
    confirm 'wish to install & configure NFS client?' || return 1

    install_block 'nfs-common' || { err "unable to install nfs-common. aborting NFS client install/config."; return 1; }

    if is_laptop; then
        _install_nfs_client_laptop
    else
        _install_nfs_client_stationary
    fi
}


# as for security, look:
#  - https://linux-audit.com/audit-and-harden-your-ssh-configuration/
#  - https://www.debian.org/doc/manuals/securing-debian-howto/
#  - https://wiki.debian.org/SELinux/Setup
#  - http://adeptus-mechanicus.com/codex/sudoctrl/sudoctrl.html
#  - https://vincent.bernat.ch/en/blog/2017-linux-bridge-isolation
#  - https://github.com/CISOfy/lynis - security audit script
install_ssh_server() {
    local sshd_confdir config banner

    readonly sshd_confdir='/etc/ssh'
    readonly config="$CZ_DOTFILES/config_files/sshd_config"
    readonly banner="$CZ_DOTFILES/config_files/ssh_banner"

    confirm "wish to install & configure SSH server?" || return 1
    is_laptop && ! confirm "you're on laptop; sure you wish to install SSH server?" && return 1

    install_block 'openssh-server' || { err "unable to install openssh-server. aborting SSHD install/config."; return 1; }

    is_d -m 'skipping SSHD conf installation' "$sshd_confdir" || return 1

    # install ssh banner (referenced by our config):
    if is_f -nm "won't install it" "$banner"; then
        exe "sudo install -m644 -C '$banner' '$sshd_confdir'" || { err "installing [$banner] failed w/ $?"; return 1; }
    fi

    # install sshd config as a drop-in, so package's own config stays intact:
    is_f -nm 'aborting SSHD config' "$config" || return 1
    grep -Eq '^Include /etc/ssh/sshd_config\.d/' "$sshd_confdir/sshd_config" \
        || { err "[$sshd_confdir/sshd_config] doesn't Include sshd_config.d/, aborting SSHD config"; return 1; }
    exe "sudo install -m644 -CT '$config' '$sshd_confdir/sshd_config.d/10-local.conf'" || { err "installing [$config] failed w/ $?"; return 1; }
    if ! exe 'sudo sshd -t'; then
        err "sshd config validation failed, removing our drop-in"
        exe "sudo rm -f -- '$sshd_confdir/sshd_config.d/10-local.conf'"
        return 1
    fi

    exe "sudo systemctl enable ssh.service"  # note sshd.service is only an alias, which can't be enabled
    exe 'sudo systemctl try-reload-or-restart ssh.service'

    return 0
}


create_mountpoint() {
    local mountpoint="$1"

    [[ -z "$mountpoint" ]] && { err "cannot pass empty mountpoint arg"; return 1; }
    ensure_d -s "$mountpoint" || return 1
    exe "sudo chmod 755 -- '$mountpoint'"
}


# TODO: consider moving from fstab to systemd mount @ /run/systemd/generator/
install_sshfs() {
    local fuse_conf mountpoint default_mountpoint fstab server_ip remote_user ssh_port
    local prev_server_ip ssh_share identity_file

    readonly fuse_conf="/etc/fuse.conf"
    readonly default_mountpoint="/mnt/ssh"
    readonly fstab="/etc/fstab"
    readonly ssh_port=443
    readonly identity_file="$HOME/.ssh/id_rsa_only_for_server_connect"
    local -a mounted_shares used_mountpoints
    local -A sel_ips_to_user

    confirm "wish to install and configure SSHFS & mount external SSH share(s)?" || return 1
    is_f -m 'cannot add an fstab entry!' "$fstab" || return 1
    [[ -s "$identity_file" ]] || confirm "[$identity_file] SSH key does not exist; still continue?" || return 1
    install_block 'sshfs' || { err "unable to install SSHFS. aborting SSHFS install/config."; return 1; }

    # note that 'user_allow_other' uncommenting makes sense only if our related fstab
    # entry has the 'allow_other' opt:
    if ! [[ -r "$fuse_conf" && -f "$fuse_conf" ]]; then
        err "[$fuse_conf] is not readable; cannot uncomment '#user_allow_other' prop in it."
    elif grep -Eq '^#user_allow_other' "$fuse_conf"; then  # hasn't been uncommented yet
        exe "sudo sed -i --follow-symlinks 's/#user_allow_other/user_allow_other/g' $fuse_conf" || { err "uncommenting '#user_allow_other' in [$fuse_conf] failed"; return 2; }
    elif grep -Eq '^user_allow_other' "$fuse_conf"; then
        true  # do nothing; already uncommented, all good;
    else
        err "[$fuse_conf] appears not to contain config value [user_allow_other]; check manually what's up; not aborting"
    fi

    prev_server_ip="$SERVER_IP"  # default

    while true; do
        confirm "$(report "add ${server_ip:+another }SSHFS entry to fstab?")" || break

        read -rp "enter server ip${prev_server_ip:+ (leave blank to default to [$prev_server_ip])}: " server_ip
        : "${server_ip:=$prev_server_ip}"
        is_valid_ip "$server_ip" || { err "not a valid ip: [$server_ip]"; continue; }

        read -rp "enter remote user to log in as (leave blank to default to your local user [$USER]): " remote_user
        : "${remote_user:=$USER}"

        read -rp "enter local mountpoint to mount SSHFS share to (leave blank to default to [$default_mountpoint]): " mountpoint
        : "${mountpoint:=$default_mountpoint}"
        list_contains "$mountpoint" "${used_mountpoints[@]}" && { report "selected mountpoint [$mountpoint] has already been used for previous definition"; continue; }
        create_mountpoint "$mountpoint" || continue

        read -rp "enter remote share to mount (leave blank to default to [$SSH_SERVER_SHARE]): " ssh_share
        : "${ssh_share:=$SSH_SERVER_SHARE}"
        list_contains "${server_ip}${ssh_share}" "${mounted_shares[@]}" && { report "selected remote [${server_ip}:${ssh_share}] has already been used for previous definition"; continue; }
        [[ "$ssh_share" != /* ]] && { err "remote share needs to be defined as full path."; continue; }

        if ! grep -Eq "${remote_user}@${server_ip}:${ssh_share}.*${mountpoint}" "$fstab"; then
            report "adding [${server_ip}:$ssh_share] mounting to [$mountpoint] in $fstab..."
            # - as automount mounts it as root, uid/gid present remote files as owned by our user (idmap=user
            #   would map them to root instead), and default_permissions has the kernel enforce their mode
            #   bits, as otherwise allow_other would give all local users full access; see https://wiki.archlinux.org/index.php/SSHFS
            exe "echo ${remote_user}@${server_ip}:${ssh_share} $mountpoint fuse.sshfs port=${ssh_port},noauto,x-systemd.automount,_netdev,users,uid=$(id -u),gid=$(id -g),default_permissions,follow_symlinks,IdentityFile=${identity_file},allow_other,reconnect 0 0 \
                    | sudo tee -a $fstab > /dev/null"

            sel_ips_to_user["$server_ip"]="$remote_user"
        else
            err "an SSH share entry for [${server_ip}:${ssh_share}] in $fstab already exists."
        fi

        prev_server_ip="$server_ip"
        used_mountpoints+=("$mountpoint")
        mounted_shares+=("${server_ip}${ssh_share}")
    done

    #report "sudo ssh-ing to entered IPs [${!sel_ips_to_user[*]}], so our root would have the remote in the /root/.ssh/known_hosts ..."
    #report "select [yes] if asked whether to add entry to known hosts"

    for server_ip in "${!sel_ips_to_user[@]}"; do
        remote_user="${sel_ips_to_user[$server_ip]}"
        #report "testing SSH connection to ${remote_user}@${server_ip}..."
        #exe "sudo ssh -p ${ssh_port} -o ConnectTimeout=7 ${remote_user}@${server_ip} echo ok"

        if [[ -f "${identity_file}.pub" ]]; then
            if confirm "try to ssh-copy-id public key to [$server_ip]?"; then
                # install public key on ssh server:
                ssh-copy-id -i "${identity_file}.pub" -p "$ssh_port" "${remote_user}@${server_ip}" || err "ssh-copy-id to [${remote_user}@${server_ip}] failed with $?"
            fi
        fi

        # add $server_ip to root's known_hosts, if not already present:
        check_progs_installed  ssh-keygen ssh-keyscan || { err "some necessary SSH tools not installed, check that out; skipping remote addition to root's known_hosts"; return 1; }
        local kh_host="$server_ip"
        [[ "$ssh_port" != 22 ]] && kh_host="[$server_ip]:$ssh_port"  # known_hosts format for non-default ports
        if [[ -z "$(sudo ssh-keygen -F "$kh_host")" ]]; then
            exe "sudo install -d -m700 /root/.ssh && sudo ssh-keyscan -p '$ssh_port' -H '$server_ip' | sudo tee -a /root/.ssh/known_hosts > /dev/null" \
                || err "adding host [$kh_host] to /root/.ssh/known_hosts failed"
        fi
        # note2: also could circumvent known_hosts issue by adding 'StrictHostKeyChecking=no'; it does add a bit insecurity tho
    done

    # force fstab reload & mount the new remote share(s):
    [[ "${#sel_ips_to_user[@]}" -gt 0 ]] && exe 'sudo systemctl daemon-reload' && exe "sudo systemctl restart remote-fs.target local-fs.target"

    return 0
}


# "deps" as in git repos/py modules et al our system setup depends on;
# if equivalent is avaialble at deb repos, its installation should be
# moved to  install_from_repo()
#
# aslo, should we extract python modules out?
install_deps() {
    _install_tmux_deps() {
        local plugins_dir dir

        readonly plugins_dir="$XDG_CONFIG_HOME/tmux/plugins"

        if ! [[ -d "$plugins_dir/tpm" ]]; then
            clone_or_pull_repo "tmux-plugins/tpm" "$plugins_dir"
            report "don't forget to install tmux plugins by running <prefix + I> in tmux later on." && sleep 4
        elif ! is_dir_empty "$plugins_dir"; then
            # update all the tmux plugins, including the plugin manager itself:
            for dir in "$plugins_dir"/*; do
                [[ -d "$dir" && -d "$dir/.git" ]] && exe "git -C '$dir' pull"
            done
        fi

        # install tmux-fingers plugin binary counterpart:
        # note there's rust port of fingers
        # - https://github.com/fcsonline/tmux-thumbs - but appears to be unmaintained ('25) & working poorly
        install_bin_from_git -N tmux-fingers  Morantron/tmux-fingers '-linux-x86_64'  # expected binary name from https://github.com/Morantron/tmux-fingers/blob/master/tmux-fingers.tmux
    }

    # see also/consider:
    # - https://github.com/monkeyxite/muttlook
    _install_mutt_deps() {
        # similar to t-prot (see https://github.com/Konfekt/mutt-trim/issues/5)
        install_from_url  mutt-trim 'https://raw.githubusercontent.com/Konfekt/mutt-trim/refs/heads/master/mutt-trim'  # https://github.com/Konfekt/mutt-trim

        # goobook - Access your Google contacts from the command line;  tags: email,
        #                                                               similar to: abook, khard
        py_install goobook  # https://gitlab.com/goobook/goobook
    }

    # see also: https://github.com/romkatv/zsh4humans
    #           https://github.com/zimfw/zimfw (yes, for real that's the name)
    # essentially the same installer stanza we have at the header of .zshrc
    #
    # from within zsh, upgrade plugins via  $ `zinit update [--parallel]`  # tags: upgrade zsh plugin upgrade
    _install_zsh_deps() {
        clone_or_pull_repo  zdharma-continuum/zinit "$BASE_PROGS_DIR"  # https://github.com/zdharma-continuum/zinit#manual
    }

    _install_vifm_deps() {
        local plugins_dir plugin

        readonly plugins_dir="$HOME/.config/vifm/plugins"
        is_d -m "can't install vifm plugin(s)" "$plugins_dir" || return 1

        # https://github.com/vifm/vifm/tree/master/data/plugins/ueberzug
        for plugin in ueberzug; do
            clone_repo_subdir  vifm/vifm "data/plugins/$plugin" "$plugins_dir"
        done
    }

    _install_laptop_deps() {  # TODO: does this belong in install_deps()?
        is_laptop || return

        __install_wifi_driver() {
            local wifi_info rtl_driver

            # TODO: deprecated installation method, we should install via DKMS
            #       instead: https://github.com/lwfinger/rtw88#installation-using-dkms-
            __install_rtlwifi() {  # custom driver installation, pulling from github
                local repo tmpdir

                err "lwfinger github-hosted driver logic is out-dated in our script, have to abort until we've updated it :("
                return 1

                # TODO: different repo for different card series! e.g. there's also /rtw89
                repo='https://github.com/lwfinger/rtw88'

                report "installing Realtek rtw88 series driver for card [$rtl_driver]"
                tmpdir="$(_clone_tmp -b realtek-driver "$repo")" || return 1
                exe "pushd $tmpdir" || return 1
                exe "make clean" || return 1

                #create_deb_install_and_store realtek-wifi-github  # doesn't work with checkinstall
                exe "sudo make install" || err "[$rtl_driver] realtek wifi driver make install failed"

                exe "popd"
                exe "sudo rm -rf -- $tmpdir"
            }

            # consider using   lspci -vnn | grep -A5 WLAN | grep -qi intel
            wifi_info="$(sudo lshw -C network | grep -iA 5 'Wireless interface')"

            # TODO: with one intel card we had some UNCLAIMED in lspci output, instead of
            # wireless interface'; went ok after intel drivers were installed tho
            if grep -iq 'vendor.*Intel' <<< "$wifi_info"; then
                report "we have intel wifi; installing intel drivers..."
                install_block 'firmware-iwlwifi'
            elif grep -iq 'vendor.*Realtek' <<< "$wifi_info"; then
                report "we have realtek wifi; installing realtek drivers..."
                install_block 'firmware-realtek'                     # either from repos, or...
                # ...this; note the rtl\w+ driver check is only needed for it, as current cards bind to rtw88/89 drivers:
                #rtl_driver="$(grep -Poi '\s+driver=\Krtl\w+(?=\s+\S+)' <<< "$(sudo lshw -C network)")"
                #is_single "$rtl_driver" || { err "realtek driver from lshw output was [$rtl_driver]"; return 1; }
                #__install_rtlwifi; unset __install_rtlwifi
            else
                err "can't detect Intel nor Realtek wifi; whose card do we have?"
            fi
        }

        # xinput is for input device configuration; see  https://wiki.archlinux.org/index.php/Libinput
        # note [evtest] can display pressure and placement of touchpad input in realtime; note it cannot run together w/ xserver, so better ctrl+alt+F2 to another tty; it's EOL so not installing anymore
        # TODO: xinput = x11
        # TODO: doesn't xinput depend on synaptic driver, ie it doesnt work with the newer libinput driver?
        #       fyi: "xinput is utility to list available input devices, query information about a device and change input device settings"
        #       note some of our scripts depend on xinput
        # TODO: consider using https://github.com/pythops/bluetui - TUI for managing bluetooth on Linux
        install_block '
            libinput-tools
            xinput
            evemu-tools
            bluez
            blueman
        '
        # old removed ones:
        #   - xfce4-power-manager

        # batt output (requires spark):
        clone_or_pull_repo "laur89/Battery" "$BASE_PROGS_DIR"  # https://github.com/laur89/Battery
        create_link "${BASE_PROGS_DIR}/Battery/battery" "$HOME/bin/battery"

        __install_wifi_driver && sleep 5; unset __install_wifi_driver  # keep last, as this _might_ restart wifi kernel module
    }

    # ls colors:  # https://github.com/trapd00r/LS_COLORS
    # used by both bash & zsh
    # see also:
    #   - https://github.com/sharkdp/vivid - themeable LS_COLORS generator
    clone_or_pull_repo trapd00r/LS_COLORS "$BASE_PROGS_DIR"

    # prettyping:  # https://github.com/denilsonsa/prettyping
    # see also: gping
    install_from_url  prettyping 'https://raw.githubusercontent.com/denilsonsa/prettyping/master/prettyping'

    # bash-git-prompt:
    # alternatively consider https://github.com/starship/starship !!
    clone_or_pull_repo "magicmonty/bash-git-prompt" "$BASE_PROGS_DIR"

    # bash-preexec:  # https://github.com/rcaloras/bash-preexec
    # note this is known dependency of some functions/programs, such as
    # - atuin
    # - fancy-ctrl-z()
    clone_or_pull_repo rcaloras/bash-preexec "$BASE_PROGS_DIR"

    # bars (as in bar-charts) in shell:
    #  note: see also https://github.com/sindresorhus/sparkly-cli
    clone_or_pull_repo "holman/spark" "$BASE_PROGS_DIR"  # https://github.com/holman/spark
    create_link "${BASE_PROGS_DIR}/spark/spark" "$HOME/bin/spark"

    # imgur uploader:
    clone_or_pull_repo "ram-on/imgurbash2" "$BASE_PROGS_DIR"  # https://github.com/ram-on/imgurbash2
    create_link "${BASE_PROGS_DIR}/imgurbash2/imgurbash2" "$HOME/bin/imgurbash2"

    # imgur uploader 2:
    #clone_or_pull_repo "tangphillip/Imgur-Uploader" "$BASE_PROGS_DIR"  # https://github.com/tangphillip/Imgur-Uploader
    #create_link "${BASE_PROGS_DIR}/Imgur-Uploader/imgur" "$HOME/bin/imgur-uploader"

    # replace bash tab completion w/ fzf:
    # alternatively consider https://github.com/rockandska/fzf-obc
    clone_or_pull_repo "lincheney/fzf-tab-completion" "$BASE_PROGS_DIR"  # https://github.com/lincheney/fzf-tab-completion

    # fasd - shell navigator similar to autojump:
    # note we're using whjvenyl's fork instead of original clvv, as latter was last updated 2015 (orig: https://github.com/clvv/fasd.git)
    # alternatives:
    #   - https://github.com/ajeetdsouza/zoxide
    #   - https://github.com/wyne/fasder - reimplementation in go
    #   - https://github.com/andrewferrier/memy
    #     - lists bunch of alternatives @ https://github.com/andrewferrier/memy#comparison-with-similar-tools
    #clone_or_pull_repo "whjvenyl/fasd" "$BASE_PROGS_DIR"  # https://github.com/whjvenyl/fasd
    #create_link "$BASE_PROGS_DIR/fasd/fasd" "$HOME/bin/fasd"
    #ensure_d "$XDG_DATA_HOME/fasd"  # referenced by ~/.config/fasd/config

    # maven bash completion:
    clone_or_pull_repo "juven/maven-bash-completion" "$BASE_PROGS_DIR"  # https://github.com/juven/maven-bash-completion
    create_link "${BASE_PROGS_DIR}/maven-bash-completion/bash_completion.bash" "$BASH_COMPLETIONS/mvn.bash"

    # gradle shell completion:  # https://github.com/gradle/gradle-completion/blob/master/README.md#installation-for-zsh-50
    clone_or_pull_repo "gradle/gradle-completion" "$BASE_PROGS_DIR"
    create_link "${BASE_PROGS_DIR}/gradle-completion/gradle-completion.bash" "$BASH_COMPLETIONS/gradle.bash"
    create_link -s "${BASE_PROGS_DIR}/gradle-completion/_gradle" "$ZSH_COMPLETIONS/_gradle"

    # leiningen shell completion:  # https://codeberg.org/leiningen/leiningen/src/branch/main
    #
    #clone_or_pull_repo leiningen/leiningen "$BASE_PROGS_DIR" codeberg.org
    #create_link "${BASE_PROGS_DIR}/leiningen/bash_completion.bash" "$BASH_COMPLETIONS/lein.bash"
    #create_link -s "${BASE_PROGS_DIR}/leiningen/zsh_completion.zsh" "$ZSH_COMPLETIONS/_lein"
    install_from_url -Ad "$BASH_COMPLETIONS" lein.bash 'https://codeberg.org/leiningen/leiningen/raw/branch/main/bash_completion.bash'
    install_from_url -Ad "$ZSH_COMPLETIONS"  _lein     'https://codeberg.org/leiningen/leiningen/raw/branch/main/zsh_completion.zsh'

    # git-fuzzy (yet another git fzf tool)   # https://github.com/bigH/git-fuzzy
    clone_or_pull_repo "bigH/git-fuzzy" "$BASE_PROGS_DIR"

    # TODO: find alternative. note we have some scripts currently depending on it
    # notify-send with additional features  # https://github.com/M3TIOR/notify-send.sh
    # note it depends on libglib2.0-bin (should be already installed):   install_block libglib2.0-bin
    #clone_or_pull_repo  M3TIOR/notify-send.sh "$BASE_PROGS_DIR"
    #create_link "${BASE_PROGS_DIR}/notify-send.sh/src/notify-send.sh" "$HOME/bin/"


    # forgit - fzf-fueled git tool:  # https://github.com/wfxr/forgit
    clone_or_pull_repo 'wfxr/forgit' "$BASE_PROGS_DIR"

    # dynamic colors loader: (TODO: deprecated by pywal right?)
    #clone_or_pull_repo "sos4nt/dynamic-colors" "$BASE_PROGS_DIR"  # https://github.com/sos4nt/dynamic-colors
    #create_link "${BASE_PROGS_DIR}/dynamic-colors" "$HOME/.dynamic-colors"
    #create_link "${BASE_PROGS_DIR}/dynamic-colors/bin/dynamic-colors" "$HOME/bin/dynamic-colors"

    # base16 shell colors:
    #clone_or_pull_repo "chriskempson/base16-shell" "$BASE_PROGS_DIR"  # https://github.com/chriskempson/base16-shell
    #create_link "${BASE_PROGS_DIR}/base16-shell" "$HOME/.config/base16-shell"


    _install_tmux_deps; unset _install_tmux_deps
    _install_mutt_deps; unset _install_mutt_deps
    _install_zsh_deps; unset _install_zsh_deps

    # vifm plugins:
    # note ueberzug plugin commented out atm as we're using scripts from https://github.com/thimc/vifmimg
    #_install_vifm_deps; unset _install_vifm_deps

    # vifm filetype icons: https://github.com/thimc/vifm_devicons
    install_from_url -Ad "$HOME/.config/vifm"  favicons.vifm 'https://raw.githubusercontent.com/thimc/vifm_devicons/refs/heads/master/favicons.vifm'

    # cheat.sh:  # https://github.com/chubin/cheat.sh#installation
    # see also:
    # - https://github.com/cheat/cheat
    install_from_url  cht.sh 'https://cht.sh/:cht.sh'

    # TODO: following are not deps, are they?:

    py_install scdl          # https://github.com/scdl-org/scdl (soundcloud downloader)
                             # note yt-dl also supports soundcloud
                             # ! as of v3 this script is a wrapper around yt-dlp
    #py_install rtv           # https://github.com/michael-lazar/rtv (reddit reader)  # TODO: active development has ceased; alternatives @ https://gist.github.com/michael-lazar/8c31b9f637c3b9d7fbdcbb0eebcf2b0a
    py_install tuir-continued  # https://gitlab.com/Chocimier/tuir  (now-discontinued rtv continuation)
    #py_install tldr          # https://github.com/tldr-pages/tldr-python-client [tldr (short manpages) reader]
                             # note tealdeer is a rust alternative
    py_install vit           # https://github.com/vit-project/vit (curses-based interface for taskwarrior (a todo list mngr we install from apt; executable is called 'task'))
                                                                                      #   note its conf is in bash_env_vars
    py_install httpstat       # https://github.com/reorx/httpstat  curl wrapper to get request stats (think chrome devtools)
    py_install yamllint       # https://github.com/adrienverge/yamllint
    #py_install awscli         # https://docs.aws.amazon.com/en_pv/cli/latest/userguide/install-linux.html#install-linux-awscli

    # colorscheme generator:
    # alternatives to pywal:
    #   - rust: https://codeberg.org/explosion-mental/wallust
    #   - c: https://github.com/danihek/hellwal
    # see also:
    #   - https://www.npmjs.com/package/themer
    py_install pywal16          # https://github.com/eylles/pywal16/wiki/Installation#pip-install

    # consider also perl alternative @ https://github.com/pasky/speedread
    #rb_install speed_read  # https://github.com/sunsations/speed_read  (spritz-like terminal speedreader)

    py_install update-conf.py  # https://github.com/rarylson/update-conf.py  (generate config files from conf.d dirs)
    #py_install starred     # https://github.com/maguowei/starred  - create list of your github starts; note it's updated by CI so no real reason to install it locally

    # rofi-based emoji picker
    # change rofi command to something like [-modi combi#ssh#emoji:rofimoji] to use.
    # alternatives:
    # - https://github.com/vemonet/EmojiMart (avail as flatpak)
    py_install rofimoji  # https://github.com/fdw/rofimoji

    # keepass cli tool
    # alternatives: kpcli
    # - some useful commands:
    #   $ ph grep -i someforum.net
    #   $ ph show Internet/forums/SomeForum.net [--field password]
    py_install passhole     # https://github.com/Evidlo/passhole

    # keepass rofi/demnu tool (similar to passhole (aka ph), but w/ rofi/yofi/dmenu/etc gui)
    # install deps (https://github.com/firecat53/keepmenu/blob/main/docs/install.md#requirements):
    install_block 'python3-pykeepass python3-pynput'
    py_install keepmenu     # https://github.com/firecat53/keepmenu

    #if is_native; then
        ## mopidy-spotify        # https://mopidy.com/ext/mpd/
        ##py_install Mopidy-MPD
        #install_block  mopidy-mpd

        ##  TODO: spotify extensions need to be installed globally??
        ## mopidy-youtube        # https://mopidy.com/ext/youtube/
        #install_block  gstreamer1.0-plugins-bad
        #py_install Mopidy-Youtube

        ## mopidy-local        # https://mopidy.com/ext/local/
        ## (provides us with 'mopidy local scan' command)
        ##py_install Mopidy-Local
        #install_block  mopidy-local

        ## mopidy-soundcloud     # https://mopidy.com/ext/soundcloud/
        ##py_install Mopidy-SoundCloud
        #install_block  mopidy-soundcloud

        ## mopidy-spotify        # https://mopidy.com/ext/spotify/
        ##py_install Mopidy-Spotify
        #install_block  mopidy-spotify
    #fi

    # some py deps requred by scripts:  # TODO: should we not install these via said scripts' requirements.txt file instead?
    #py_install exchangelib vobject icalendar arrow
    # note: if exchangelib fails with something like
                #In file included from src/kerberos.c:19:0:
                #src/kerberosbasic.h:17:27: fatal error: gssapi/gssapi.h: No such file or directory
                ##include <gssapi/gssapi.h>
                                            #^
                #compilation terminated.
                #error: command 'x86_64-linux-gnu-gcc' failed with exit status 1
    # you'd might wanna install  libkrb5-dev (or whatever ver avail at the time)   https://github.com/ecederstrand/exchangelib/issues/404

    # Google Calendar CLI       # https://github.com/insanum/gcalcli
    py_install gcalcli  # tag: gagenda

    # flashfocus - flash window when focus changes  https://github.com/fennerm/flashfocus
    # note on X systems it requires a compositor (e.g. picom) to be effective.
    # TODO: x11? project page mentions it's working on sway, but it has xcb dependencies, so...
    # alternatives:
    # - https://github.com/moustacheful/glimmer
    install_block 'libxcb-render0-dev libffi-dev python3-cffi'
    py_install flashfocus

    is_native && py_install bctl  # brightness control, https://github.com/laur89/bctl

    # bubblewrap/bwrap sandbox script  # https://github.com/haridusministeerium/bubblebox
    install_from_url  bb 'https://raw.githubusercontent.com/haridusministeerium/bubblebox/refs/heads/master/bb.py'

    # work deps:  # TODO remove block?
    #if [[ "$PROFILE" == work ]]; then
        ## cx toolbox/vagrant env deps:  # TODO: deprecate? at least try to find what is _really_ required.
        #rb_install \
            #puppet puppet-lint bundler nokogiri builder
    #fi

    # laptop deps:
    is_native && is_laptop && _install_laptop_deps; unset _install_laptop_deps

    # install _global_ npm_modules:
    # https://github.com/neovim/node-client  # TODO: consider removal
    # https://github.com/FredrikNoren/ungit  # note: electron pkgs also avail under /releases
    # https://github.com/sindresorhus/fast-cli  # TODO: consider removal
    #
    # TODO: if node is managed by mise, then we could/should install global
    # tools in the [tools] section of ~/.config/mise/config.toml (see https://github.com/jdx/mise/discussions/15772#discussioncomment-19650865)
    #
    # - to update all global pkgs: `npm update -g`
    # - rebuild already-installed pkgs: `npm rebuild -g` -- e.g. when we upgrade nodejs ver and must recompile all C++ addons with the new binary
    exe "$NPM_PRFX npm install -g \
        neovim \
        ungit \
        fast-cli \
    "
}


# TODO: instead of creation here, consider creating .gitkeep in our dotfiles repo
#       wherever possible
setup_dirs() {
    local dir opts

    # create dirs:
    for dir in \
            $TMP_DIR \
            $HOME/bin \
            $BASH_COMPLETIONS \
            $XDG_DATA_HOME \
            $XDG_DATA_HOME/rlwrap \
            "${ZSH_COMPLETIONS}:R" \
            $BASE_DATA_DIR/.calendars \
            $BASE_DATA_DIR/.calendars/work \
            $BASE_DATA_DIR/tmp \
            $BASE_PROGS_DIR \
            $BASE_BUILDS_DIR \
            $BASE_DATA_DIR/dev \
            $BASE_DATA_DIR/repositories \
            $BASE_DATA_DIR/repositories/maven/host \
            $BASE_DATA_DIR/repositories/maven/sandbox \
            $BASE_DATA_DIR/repositories/gradle/host \
            $BASE_DATA_DIR/repositories/gradle/sandbox \
            $BASE_DATA_DIR/repositories/nodejs/host \
            $BASE_DATA_DIR/repositories/nodejs/sandbox \
            $BASE_DATA_DIR/repositories/python/host \
            $BASE_DATA_DIR/repositories/python/sandbox \
            $BASE_DATA_DIR/Downloads \
            $BASE_DATA_DIR/Downloads/mutt \
            $BASE_DATA_DIR/Videos \
            $BASE_DATA_DIR/Music \
            $BASE_DATA_DIR/Documents \
            $XDG_CACHE_HOME/mutt \
                ; do
        IFS=: read -r dir opts <<< "$dir"
        [[ "$opts" == *R* ]] && ensure_d -s "$dir" || ensure_d "$dir"
    done
    ensure_d -s -m700 /etc/cryptsetup-keys.d  # luks keyfiles; TODO: is it used? If not, consider removing.

    # create logdir ($CUSTOM_LOGDIR defined in $SHELL_ENVS):
    if [[ -z "$CUSTOM_LOGDIR" ]]; then
        err "[CUSTOM_LOGDIR] env var is undefined. abort."; sleep 5
    elif ! [[ -d "$CUSTOM_LOGDIR" ]]; then
        report "[$CUSTOM_LOGDIR] does not exist, creating..."
        ensure_d -s -m770 -o "root:$USER" "$CUSTOM_LOGDIR"
    fi

    # create our xdg dirs (config read from ~/.config/user-dirs.dirs):
    exe 'xdg-user-dirs-update --force'
}


# https://github.com/twpayne/chezmoi
#
# also avail in apt, at least @ unstable
#
# see also:
# - 3rd party terminal GUI: https://github.com/matmaer/chezmoi-mousse
#
# returns 1 if any of the installs failed, 0 otherwise (also if all were already installed)
install_chezmoi() {
    local e

    unhold_pkg  chezmoi
    install_from_git twpayne/chezmoi '_linux_amd64.deb'
    (( $? == 1 )) && e=1
    # put package on hold so they don't get overridden by apt-upgrade:
    exe 'sudo apt-mark hold chezmoi'
    #install_bin_from_git -N chezmoi twpayne/chezmoi 'linux_amd64.tar.gz'

    # install 3rd party extensions; cz project lists them @ https://www.chezmoi.io/links/related-software/ {{{
    install_bin_from_git -N chezmoi_modify_manager VorpalBlade/chezmoi_modify_manager 'x86_64-unknown-linux-gnu.tar.gz'  # https://github.com/VorpalBlade/chezmoi_modify_manager
    (( $? == 1 )) && e=1
    # }}} /3rd-party

    return "${e:-0}"
}


setup_ssh() {
    is_proc_running  ssh-agent || eval "$(ssh-agent)" || { err 'starting ssh-agent failed'; return 1; }
    is_ssh_key_loaded && report 'SSH already set up' && return 0

    define_secret || return 1

    report "!!! loading SSH key(s)..."
    command install -Tm500 <(echo -e "#!/usr/bin/env bash\nkeepassxc-cli show -q --attributes password -- '$KPXC_DB' 'master-ssh-key' <<< \"\$KPXC_PASS\"") "$TMP_DIR/.kps" || return 1
    # TODO: keep an eye on keepassxc-cli, at one point it'll likely gain ssh-agent support.
    # NOTE: we run in a subshell just so the export is not global:
    ( export KPXC_PASS; keepassxc-cli attachment-export --stdout -q -- "$KPXC_DB" \
            'master-ssh-key' priv_key <<< "$KPXC_PASS" | SSH_ASKPASS_REQUIRE=force SSH_ASKPASS="$TMP_DIR/.kps"  ssh-add - ) \
            || { err "pulling SSH key from pass db failed w/ $?; skipping ssh keys import"; rm -f -- "$TMP_DIR/.kps"; return 1; }
    rm -f -- "$TMP_DIR/.kps"

    # following bit only needed if systemd is decrypting some partition/drive and its key is needed to be copied over: {{{
    #keepassxc-cli attachment-export -- "$KPXC_DB" 'backup-USB-thumb' keyfile.bin /tmp/usb_thumb_1.key
    #exe "sudo install -m600 -C '/tmp/usb_thumb_1.key' '/etc/cryptsetup-keys.d'"
    #exe "rm -f -- '/tmp/usb_thumb_1.key'"
    # }}}

    # sanity:
    if ! is_ssh_key_loaded; then
        err "couldn't import our SSH key(s)"
        confirm -d N "do you wish to generate SSH key?" || return
        generate_ssh_key || return 1
        report 'loading generated key...'
        exe  ssh-add

        # sanity:
        if ! is_ssh_key_loaded; then
            err "ssh key(s) still not loaded after generating 'em"
            return 1
        fi
    fi
}


import_chezmoi_key() {
    local t="$HOME/.config/chezmoi/.key.txt"  # referenced by chezmoi config ~/.config/chezmoi/chezmoi.toml

    define_secret || return 1
    report 'loading chezmoi key...'
    ensure_d "$(dirname -- "$t")" || return 1
    ( umask 077; keepassxc-cli attachment-export -q -- "$KPXC_DB" 'chezmoi-key' key.txt "$t" <<< "$KPXC_PASS" ) \
        || { err "[chezmoi-key] import failed w/ $?"; return 1; }
}


# sets global KPXC_DB; note this also sets global passwd var
define_secret() {
    if ! [[ -s "$KPXC_DB" ]]; then
        while true; do
            read -rp 'enter kpxc db location: ' KPXC_DB || { err 'EOF on stdin'; return 1; }
            is_f -nm 'try again' "$KPXC_DB" && break
            unset KPXC_DB
        done
    fi

    # NOTE: do not `export` KPXC_PASS!
    if [[ -z "$KPXC_PASS" ]]; then
        while true; do
            read -rsp 'enter kpxc pass: ' KPXC_PASS || { err 'EOF on stdin'; return 1; }
            # test the pass:
            keepassxc-cli ls -q "$KPXC_DB" <<< "$KPXC_PASS" > /dev/null && break
            err 'incorrect pass, try again'
            unset KPXC_PASS
        done
    fi
    return 0
}


# restore our gpg key(s) from backups
setup_gpg() {
    local keyring_pass

    # cannot check the existence of $GNUPGHOME itself, as dotfiles likely created it already:
    [[ -e "$GNUPGHOME/pubring.kbx" ]] && report 'gpg already set up' && return 0

    define_secret || return 1

    _import_gpg() {
        local key="$1"  # key entry name in KPXC
        if ! gpg --batch --pinentry-mode loopback --import-options restore \
                --passphrase-file <(keepassxc-cli show -q --attributes password -- "$KPXC_KRING_DB" "$key" <<< "$keyring_pass") \
                --import <(keepassxc-cli attachment-export --stdout -q -- "$KPXC_KRING_DB" "$key" backupkeys.pgp <<< "$keyring_pass"); then
            err "importing [$key] gpg keys from backup failed; skipping setting up gpg"
            rm -rf -- "$GNUPGHOME"   # as even failed restoration sets up scaffolding
            return 1
        fi
    }

    report "restoring GPG keys from backup..."
    if ! keyring_pass="$(keepassxc-cli show -q --attributes password -- "$KPXC_DB" 'secret-service-db' <<< "$KPXC_PASS")"; then
        err "pulling keyring pass from pass db failed; skipping setting up gpg"
        return 1
    fi
    _import_gpg  main-gpg || return 1
    _import_gpg  github-gpg || return 1
    # restore trust db:
    rm -f -- "$GNUPGHOME/trustdb.gpg"
    gpg --import-ownertrust < <(keepassxc-cli attachment-export --stdout -q -- "$KPXC_KRING_DB" 'main-gpg' otrust.txt <<< "$keyring_pass") || err "importing gpg trust db failed w/ $?"
}


# https://www.chezmoi.io/quick-start/
setup_chezmoi() {
    local force

    install_chezmoi || return 1
    report "initializing our chezmoi store; note some data will be queried..."

    is_noninteractive && force=1

    # do not add --verbose flag to following command, as the massive diff in
    # stdout screeches the term to a halt:
    #
    # NOTE: this first [init --apply] will ask for an encryption key passphrase
    #       if we're using encryption:
    # TODO: init takes currently ages, some 3+ minutes. find out why
    exe "chezmoi init --apply ${force:+--force }ssh://git@codeberg.org/laur/dots.git" || return 1  # pull & install dotfiles

    # note modify_mngr doctor can only be ran _after_ init, as otherwise it'll complain about missing $CZ_DOTFILES:
    exe 'chezmoi_modify_manager --doctor'  # verify all's well from manager's perspective
}


# NOTE: think .bash_env_vars needs to be a link, as otherwise our
#       modified envs don't get propagated to /etc quick enough, right?
#       counterpoint, we need to make sure all the sandboxes/systd-hardened
#       services have bind mappings also to the link _targets_
setup_global_shell_links() {
    local global_dir file target
    local -ar real_file_locations=(
        "${SHELL_ENVS}:.bash_env_vars"
        "$HOME/.config/shell/.global-bash-init"
    )
    readonly global_dir='/etc'  # so our env vars would have user-agnostic location as well;
                                # that location will be used by various scripts.
    for file in "${real_file_locations[@]}"; do
        IFS=':' read -r file target <<< "$file"
        is_f -m "can't link it to ${global_dir}/" "$file" || continue
        create_link -s "$file" "${global_dir}/$target"  # note $target may be empty
    done

    ## OR alternatively to the links, `install` 'em:
    #exe "sudo install -m644 -CT '$SHELL_ENVS' '$global_dir/.bash_env_vars'" || return 1
    #exe "sudo install -m644 -CT '$HOME/.config/shell/.global-bash-init' '$global_dir/.global-bash-init'" || return 1
}


# force private assets' (such as netrc) permissions private (only accessible by its owner);
# note this list would be best kept in sync with files in our common post-checkout githook;
setup_private_asset_perms() {
    local i

    for i in \
            ~/.ssh \
            ~/.netrc \
            ~/.pypirc \
            ~/.electrum \
            "$XDG_CONFIG_HOME/chezmoi/" \
            "$XDG_CONFIG_HOME/gcalcli/" \
            "$XDG_CONFIG_HOME/neomutt/" \
            "$XDG_DATA_HOME/goobook_auth.json" \
            "$XDG_CACHE_HOME/goobook_cache" \
            "$XDG_CONFIG_HOME/msmtp/" \
            ~/.irssi \
            "$XDG_CONFIG_HOME/weechat" \
            ~/.aider.conf.yml \
            "$GNUPGHOME" \
            ~/.bash_hist \
            ~/.bash_history_eternal \
            "$XDG_DATA_HOME/atuin/" \
            "$XDG_CONFIG_HOME/revolut-py/" \
            "$XDG_CONFIG_HOME/zsh/" \
            "$XDG_STATE_HOME/zsh/" \
            "$XDG_STATE_HOME/neomutt/" \
            "$XDG_CACHE_HOME/neomutt/" \
            "$RLWRAP_HOME" \
            "$XDG_STATE_HOME/memy/" \
            "$XDG_CONFIG_HOME/containers/auth.json" \
            "$BASE_DATA_DIR/nocow/mail/" \
                ; do
        [[ -e "$i" ]] || { err "expected to find [$i] for permission sanitization, but it doesn't exist; is it normal?"; continue; }
        [[ -d "$i" && "$i" != */ ]] && i+='/'
        find -L "$i" -maxdepth 25 \( -type f -o -type d \) -exec chmod 'u=rwX,g=,o=' -- '{}' \+
    done
}


# sets:
# - global PS1
# - shell init glue code under /etc
setup_global_bash_settings() {
    local global_bashrc ps1

    readonly global_bashrc='/etc/bash.bashrc'
    readonly ps1='PS1="\[\033[0;37m\]\342\224\214\342\224\200\$([[ \$? != 0 ]] && echo \"[\[\033[0;31m\]\342\234\227\[\033[0;37m\]]\342\224\200\")[$(if [[ ${EUID} -eq 0 ]]; then echo "\[\033[0;33m\]\u\[\033[0;37m\]@\[\033[0;31m\]\h"; else echo "\[\033[0;33m\]\u\[\033[0;37m\]@\[\033[0;96m\]\h"; fi)\[\033[0;37m\]]\342\224\200[\[\033[0;32m\]\w\[\033[0;37m\]]\n\[\033[0;37m\]\342\224\224\342\224\200\342\224\200\342\225\274 \[\033[0m\]"  # own-ps1-def-marker'

    is_f -m 'cannot modify it' "$global_bashrc" || return 1

    ## setup prompt:
    # just in case first delete previous global PS1 def:
    exe "sudo sed -i --follow-symlinks '/^PS1=.*# own-ps1-def-marker$/d' '$global_bashrc'"
    exe "echo '$ps1' | sudo tee -a $global_bashrc > /dev/null"

    ## add the script shell init glue code under /etc for convenience/global access:
    # note this one only covers _interactive_ shells:
    exe "sudo sed -i --follow-symlinks '/^source .*global_init_marker$/d' '$global_bashrc'"
    exe "echo 'source /etc/.global-bash-init  # global_init_marker' | sudo tee -a $global_bashrc > /dev/null"
}


# setup system config files (the ones _not_ living under $HOME, ie not linked by chezmoi)
# has to be invoked AFTER chezmoi has been set up!
#
# note that this block overlaps logically a bit with post_install_progs_setup()
# (not really tho, as p_i_p_s() requires specific progs to be installed beforehand)
setup_config_files() {

    #setup_swappiness
    setup_apt_dpkg
    #setup_crontab
    setup_sudoers
    setup_hosts
    setup_systemd
    setup_logind
    is_native && setup_udev
    #is_native && install_kernel_modules   # TODO: does this belong in setup_config_files()?
    setup_global_shell_links
    setup_private_asset_perms
    setup_global_bash_settings
    override_locale_time
}


# network manager wrapper script;
# see:
# - https://blogs.oracle.com/linux/post/networkmanager-dispatcher-scripts
# - https://manpages.debian.org/unstable/network-manager/NetworkManager-dispatcher.8.en.html
install_nm_dispatchers() {
    local nm_wrapper_dest f
    local -a dispatchers

    readonly nm_wrapper_dest='/etc/NetworkManager/dispatcher.d'
    readonly dispatchers=(
        "$BASE_DATA_DIR/scripts/network_manager_SSID_checker_wrapper.sh"
    )

    is_d -m "NM dispatcher script(s) won't be installed" "$nm_wrapper_dest" || return 1

    for f in "${dispatchers[@]}"; do
        is_f -nm "this NM dispatcher won't be installed" "$f" || continue
        exe "sudo install -m744 -C '$f' '$nm_wrapper_dest'" || { err "installing [$f] failed w/ $?"; return 1; }
    done
}


source_shell_conf() {
    local i

    # source own functions and env vars:
    if [[ "$__ENV_VARS_LOADED_MARKER_VAR" != 'loaded' ]]; then
        # shellcheck disable=SC2066,SC1090  # single-item loop intended; sourced files are user-specific
        for i in \
                "$SHELL_ENVS" \
                    ; do  # note the sys-specific env_vars_overrides! also make sure env_vars are fist to be imported;
            [[ ! -s "$i" ]] || source "$i"
        done

        if [[ -d "$HOME/.bash_env_vars_overrides" ]]; then
            for i in "$HOME/.bash_env_vars_overrides/"*; do
                # shellcheck disable=SC1090
                [[ ! -s "$i" ]] || source "$i"
            done
        fi
    fi
    # shellcheck disable=SC1090
    [[ -s "$PRIVATE_ENV" ]] && source "$PRIVATE_ENV"

    # skip common funs import - we don't need 'em, and might cause conflicts:
    #[[ -r "$HOME/.config/shell/funcs.sh" ]] && source "$HOME/.config/shell/funcs.sh"

    # now we can define vars that potentially depend on imported shell env vars:
    # --------------------------------------------------------------------------
    # note these aren't readonly, as we may be called twice, e.g. choose_single_task() -> setup()

    # could also use /usr/share/bash-completion/completions
    # NOTE: this location is used/picked up by the `bash-completion` package, per https://github.com/scop/bash-completion#faq
    #
    # native bash completions dir could be found via `pkg-config --variable=completionsdir bash-completion`
    BASH_COMPLETIONS="$XDG_DATA_HOME/bash-completion/completions"  # note this path is likely referenced also in/from our bubblebox config

    BB_OLAY_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/bubblebox/common/overlays"  # configured/set in ~/.config/bubblebox/config.yaml
    # shellcheck disable=SC2034  # not referenced atm, kept to document the location
    BB_DATA_ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/bubblebox/common/app-bind"  # configured/set in ~/.config/bubblebox/config.yaml
}


setup_install_log_file() {
    if [[ -z "$GIT_RLS_LOG" ]]; then
        # log of all installed debs/binaries from git releases/latest page; it's state (what's
        # installed), so it lives next to our other state, e.g. prune_stale_installs() manifests:
        readonly GIT_RLS_LOG="${XDG_STATE_HOME:-$HOME/.local/state}/prov/install.log"
        ensure_d "${GIT_RLS_LOG%/*}" || fail "couldn't create [${GIT_RLS_LOG%/*}]"
    fi
    GIT_RLS_PENDING="$TMP_DIR/.git-rls-pending"
}


# see https://wiki.debian.org/SecureBoot#MOK_-_Machine_Owner_Key
setup_mok() {
    local target_dir cert_file
    # !! careful with changing dir or filename, as our dkms' use_user_mok.conf references them
    target_dir='/var/lib/shim-signed/mok'
    cert_file="$target_dir/MOK.der"

    ensure_d -s "$target_dir" || return 1
    if ! is_dir_empty "$target_dir"; then
        report "[$target_dir] not empty, assuming MOK keys already created; testing key enrollment..."
        # NOTE: mokutil here exits w/ 1 on success, so cannot use w/ pipefail:
        #sudo mokutil --test-key "$cert_file" | grep -q 'is already enrolled' || { err "[$cert_file] not enrolled, verify MOK!"; return 1; }
        local i="$(sudo mokutil --test-key "$cert_file")"
        grep -qF 'is already enrolled' <<< "$i" && return 0
        err "[$cert_file] not enrolled, verify MOK!"
        return 1
    fi

    is_noninteractive && { err "do not exec ${FUNCNAME[0]}() in non-interactive mode; make sure to manually re-run this step!"; return 1; }

    exe "sudo openssl req -nodes -new -x509 -newkey rsa:2048 -keyout $target_dir/MOK.priv -outform DER -out $cert_file -days 36500 -subj '/CN=Laur Aliste/'" || return $?
    exe "sudo openssl x509 -inform der -in $cert_file -out $target_dir/MOK.pem" || return $?

    report "enrolling MOK, enter password to use for enrollment during next reboot..."
    exe "sudo mokutil --import $cert_file" || return $?  # prompts for one-time password

    _instruct_dkms_to_use_keys() {  # TODO: refactor out into setup_dkms() ?
        local conf_dir f
        conf_dir='/etc/dkms/framework.conf.d'
        f="$CZ_DOTFILES/config_files/use_user_mok.conf"

        is_d -m 'cannot setup DKMS to use our MOK keys' "$conf_dir" || return 1
        is_f -nm 'skipping DKMS config to use our MOK keys' "$f" || return 1

        exe "sudo install -m644 -C '$f' '$conf_dir'" || { err "installing [$f] to [$conf_dir] failed w/ $?"; return 1; }
    }

    _instruct_dkms_to_use_keys
    MANUAL_STEPS+=('enroll secureboot MOK - needs reboot')
}


# see also:
# - https://github.com/purarue/mpv-sockets
setup_mpv() {
    local script_d="$HOME/.config/mpv/scripts"

    # https://github.com/wis/mpvSockets#linux--unixes
    # TODO: can consider committing this script to our dotfiles instead
    ensure_d "$script_d" || return 1
    install_from_url -Ad "$script_d"  mpvSockets.lua  'https://raw.githubusercontent.com/wis/mpvSockets/master/mpvSockets.lua'
}


# note this also sets global KPXC_DB
mount_usb() {
    local -a partitions

    while true; do
        readarray -t partitions < <(lsblk --noheadings --filter 'TYPE=="part" && RM==1' --output PATH)
        if [[ -z "${partitions[*]}" ]]; then
            confirm "couldn't find any removable drives - do you want to skip mounting luks usb?" && return
            continue
        fi

        lsblk --filter 'RM==1'
        select_items -s -h 'select the luks partition' "${partitions[@]}"
        if [[ -n "$__SELECTED_ITEMS" ]]; then
            report "pass for our LUKS-encrypted USB drive is now asked..."
            exe "sudo cryptsetup open ${__SELECTED_ITEMS} luksvol1" || { err "decrypting [$__SELECTED_ITEMS] failed w/ $?"; continue; }
            # note close the mapping on failure, as otherwise a retry fails on cryptsetup open, and
            # cleanup() only closes it if $LUKS_USB exists:
            exe "sudo mkdir -p -- '$LUKS_USB'" || { sudo cryptsetup close luksvol1; continue; }
            exe "sudo mount /dev/mapper/luksvol1 '$LUKS_USB'" || { sudo rmdir -- "$LUKS_USB"; sudo cryptsetup close luksvol1; continue; }
            KPXC_DB="$LUKS_USB/passdb/passwd_db.kdbx"
            # note unmount is done from cleanup()
            return
        else
           confirm "no items were selected; skip mounting luks usb?" && return
        fi
    done
}


setup() {
    if is_initial_setup; then
        mount_usb  # later on the USB likely isn't at hand; define_secret() then asks for the kpxc db location
        import_chezmoi_key
    fi
    # setup_chezmoi() & some git clones need our ssh key; no-op if it's already loaded:
    { is_initial_setup || { is_interactive && [[ "$MODE" -eq 1 ]]; }; } && setup_ssh
    is_interactive && setup_chezmoi  # interactive as templates might prompt for data
    source_shell_conf  # so we get our env vars after dotfiles are pulled in
    is_initial_setup && setup_gpg  # call after source_shell_conf()

    setup_install_log_file

    setup_config_files

    setup_dirs  # has to come after $SHELL_ENVS sourcing so the env vars are in place
    [[ "$MODE" -eq 1 ]] && install_flatpak
    setup_additional_apt_keys_and_sources

    [[ "$PROFILE" == work && -s $HOME/.npmrc ]] && mv -- $HOME/.npmrc "$NPMRC_BAK"  # work npmrc might define private registry
    # following npm hack is superseded by temporarily getting rid of ~/.npmrc above:
    #if [[ "$MODE" -eq 1 && "$PROFILE" == work && -z "$NODE_EXTRA_CA_CERTS" ]]; then
        #NPM_PRFX+=' NODE_TLS_REJECT_UNAUTHORIZED=0'  # certs might've not been init'd yet; NODE_TLS_REJECT_UNAUTHORIZED not working, so far only '$npm config set strict-ssl' false has had any effect
        #local _cert="$TMP_DIR/wh_${RANDOM}.crt"
        #curl "${CURL_COMMON[@]}" --insecure --output "$_cert" \
                #https://git.nonprod.williamhill.plc/profiles/profile_wh_sslcerts/raw/master/files/wh_chain_sc1wnpresc03.crt \
                #&& export NODE_EXTRA_CA_CERTS=$_cert
    #fi
}


# logic to pull current time from a pre-configured site, and set it as our system
# clock time if ours deviates from it by some margin.
# This is needed on vbox systems during install-time, the time can deviate quite a bit.
update_clock() {
    local src remote_time diff

    src='http://1.1.1.1'  # external source whose http headers to extract time from
    #src='http://www.google.com'  # external source whose http headers to extract time from

    if [[ -z "$CONNECTED" ]]; then
        report "we're not connected to net, skipping ${FUNCNAME[0]}()..."
        return 0
    fi

    remote_time="$(curl -skf --connect-timeout 5 --max-time 5 --head "$src" 2>&1 \
            | grep -ioP '^date:\s*\K.*' | { read -r t; [[ -z "$t" ]] && return 1; date +%s -d "$t"; })"

    is_digit "$remote_time" || { err "resolved remote [$src] time was not digit: [$remote_time]"; return 1; }
    diff="$(( $(date +%s) - remote_time ))"

    if [[ "${diff#-}" -gt 30 ]]; then
        report "system time diff to remote source is [${diff}s] - updating clock..."
        exe "sudo date -s '$(date -d @${remote_time} '+%Y-%m-%d %H:%M:%S')'" || { err "setting system time w/ date failed w/ $?"; return 1; }
    fi

    return 0
}


# verify all primary keys in keyring/keyfile $1 are among comma-separated fingerprints $2
_verify_key_fprs() {
    local f="$1" fprs i got

    fprs=",${2^^},"; fprs="${fprs// /}"
    got="$(gpg --no-tty --batch --show-keys --with-colons -- "$f" 2>/dev/null \
        | awk -F: '$1 == "pub" {p=1; next} $1 == "fpr" && p {print $10; p=0}')"
    [[ -n "$got" ]] || { err "no keys found in [$f]"; return 1; }
    for i in $got; do
        [[ "$fprs" == *",$i,"* ]] || { err "key [$i] in [$f] is not among pinned fingerprints [${fprs:1:-1}]"; return 1; }
    done
    return 0
}


# install an apt signing key & a deb822 .sources file for given repo
#
# -k srv    - $2 is a keyserver; srv is the key id to receive from it
# -g        - $2 is a file containing the PGP key among other content, e.g. an installer script
# -f fprs   - comma-separated fingerprints the key needs to match
# -a        - limit the source to amd64 arch
# $1        - source/key name
# $2        - key url (or keyserver, w/ -k); may be comma-separated list
# $3        - URIs:
# $4        - Suites:; if it ends w/ a slash, it's a path & $5 must be empty
# $5        - Components:
create_apt_source() {
    local name key_url uris suites components keyfile keyfiles
    local f target_src k i c grp_ptrn arch fprs opt OPTIND

    while getopts 'gak:f:' opt; do
        case "$opt" in
            # TODO: deprecate -g opt:
            g) grp_ptrn='-----BEGIN PGP PUBLIC KEY BLOCK-----.*END PGP PUBLIC KEY BLOCK-----' ;;  # PGP is embedded in a file at $key_url and needs to be grepped out from it
            a) arch=amd64 ;;
            k) k="$OPTARG" ;;  # means $key_url is a keyserver
            f) fprs="$OPTARG" ;;  # comma-separated fingerprints of expected (primary) keys; get via  $ gpg --show-keys keyfile
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    name="$1"
    key_url="$2"  # either keyfile or keyserver, depending on whether -k is used; with -g flag it's a file that contains the PGP key, together with other content (likely an installer script)
                  # spearate by comma for multiple keys
    uris="$3"  # 3-5 are already for the source file definition
    suites="$4"
    components="$5"

    if [[ "$suites" == */ ]]; then
        [[ -z "$components" ]] || { err "if [Suites:] is a path (i.e. ends w/ a slash), then [Components:] must be empty"; return 1; }
    else
        [[ -n "$components" ]] || { err "if [Suites:] is not a path (i.e. doesn't end w/ a slash), then [Components:] must be included"; return 1; }
    fi

    # create (arbitrary) dir for our apt keys:
    ensure_d -s "$APT_KEY_DIR" || return 1

    c=0
    IFS=, read -ra key_url <<< "$key_url"
    for i in "${key_url[@]}"; do
        if [[ "$c" -eq 0 ]]; then
            keyfile="$APT_KEY_DIR/${name}.gpg"
            keyfiles="$keyfile"
        else
            keyfile="$APT_KEY_DIR/${name}-${c}.gpg"
            keyfiles+=" $keyfile"  # deb822 multi-value fields are whitespace-separated
        fi

        f="$TMP_DIR/.apt-key_${name}-${RANDOM}.gpg"
        if [[ -n "$k" ]]; then
            exe "sudo gpg --no-default-keyring --keyring $f --keyserver $i --recv-keys $k" || return 1
        elif [[ -n "$grp_ptrn" ]]; then
            exe "wget --user-agent='$USER_AGENT' -q -O - '$i' | grep -Pzo -- '(?s)$grp_ptrn' | gpg --no-tty --batch --dearmor | sudo tee $f > /dev/null" || return 1
        else
            # either single-conversion command, if it works...:
            exe "wget --user-agent='$USER_AGENT' -q -O - '$i' | gpg --no-tty --batch --dearmor | sudo tee $f > /dev/null" || return 1

            # ...or lengthier (but safer?) multi-step conversion:
            #local tmp_ring
            #tmp_ring="$TMP_DIR/temp-keyring-${RANDOM}.gpg"
            #exe "curl -fsL -o '$f' '$i'" || return 1

            #exe "gpg --no-default-keyring --keyring $tmp_ring --import $f" || return 1
            #rm -- "$f"  # unsure if this is needed or not for the following gpg --output command
            #exe "gpg --no-default-keyring --keyring $tmp_ring --export --output $f" || return 1
            #rm -- "$tmp_ring"
        fi

        [[ -s "$f" ]] || { err "imported keyfile [$f] does not exist"; return 1; }
        if [[ -n "$fprs" ]]; then
            _verify_key_fprs "$f" "$fprs" || { err "[$name] signing key from [$i] failed fingerprint check"; return 1; }
        else
            report "no fingerprint pinned for [$name] signing key, trusting [$i] as-is"
        fi
        exe "sudo install -m644 -CT '$f' '$keyfile'" || { err "installing [$f] to [$keyfile] failed w/ $?"; return 1; }
        (( c++ ))
    done

    # finally write the source file itself:
    target_src="/etc/apt/sources.list.d/${name}.sources"
    f="$TMP_DIR/.apt-src_${name}-$RANDOM"
    cat <<EOF >| "$f"
Types: deb
URIs: $uris
Suites: $suites
Signed-By: $keyfiles
EOF
    [[ -n "$components" ]] && echo "Components: $components" >> "$f"
    [[ -n "$arch" ]] && echo "Architectures: $arch" >> "$f"
    exe "sudo install -m644 -CT '$f' '$target_src'" || { err "installing [$f] to [$target_src] failed w/ $?"; return 1; }
}


# apt-key is deprecated! instead we follow instructions from https://askubuntu.com/a/1307181
#  (https://bugs.debian.org/cgi-bin/bugreport.cgi?bug=968148)
#
# note if you need to grep embedded key from a (maybe an installer?) file, then do
#   $ grep -Pzo -- '(?s)-----BEGIN PGP PUBLIC KEY BLOCK-----.*END PGP PUBLIC KEY BLOCK-----'  file
setup_additional_apt_keys_and_sources() {

    # mopidy: (from https://docs.mopidy.com/en/latest/installation/debian/):
    # deb-line is from https://apt.mopidy.com/trixie.sources
    #create_apt_source  mopidy  https://apt.mopidy.com/mopidy-archive-keyring.gpg  https://apt.mopidy.com trixie 'main contrib non-free'

    # spotify: (from https://www.spotify.com/download/linux/):
    # consider also https://github.com/SpotX-Official/SpotX-Bash to patch the client
    #create_apt_source  spotify  https://download.spotify.com/debian/pubkey_5384CE82BA52C83A.asc  https://repository.spotify.com/ stable non-free

    # charles: (from https://www.charlesproxy.com/documentation/installation/apt-repository/):
    #create_apt_source  charles  https://www.charlesproxy.com/packages/apt/charles-repo.asc  https://www.charlesproxy.com/packages/apt/ charles-proxy main

    # opentofu:  (from https://opentofu.org/docs/intro/install/deb/#set-up-the-opentofu-repository):
    # (open source terraform)
    create_apt_source -a -f E3E6E43D84CB852EADB0051D0C0AF313E5FD9F80,F4AF70F66EAC4337EEECC97407D3DFCD4C61499F  opentofu  https://get.opentofu.org/opentofu.gpg,https://packages.opentofu.org/opentofu/tofu/gpgkey  https://packages.opentofu.org/opentofu/tofu/any/ any main

    # openvpn3:  (from https://community.openvpn.net/Pages/OpenVPN3Linux#stable-repository-debian-ubuntu):
    #create_apt_source -a  openvpn  https://packages.openvpn.net/packages-repo.gpg  https://packages.openvpn.net/openvpn3/debian trixie main

    # signal: (from https://signal.org/en/download/):
    create_apt_source -a -f DBA36B5181D0C816F630E889D980A17457F6FB06  signal  https://updates.signal.org/desktop/apt/keys.asc  https://updates.signal.org/desktop/apt/ xenial main

    # estonian open eid: (from https://installer.id.ee/media/install-scripts/install-open-eid.sh):
    # latest/current key can be found from https://installer.id.ee/media/install-scripts/
    #
    # note you'll likely want to use the latest ubuntu LTS or latest, period, codename for repo.
    # just use whatever codename the upstream install-open-eid.sh debian logic references.
    #create_apt_source -g  estonian-eid  https://raw.githubusercontent.com/open-eid/linux-installer/master/install-open-eid.sh  https://installer.id.ee/media/ubuntu/ resolute main
    create_apt_source -f 16A4D8047F6FD921EE24D3F9E9AB214DC6C83D68  estonian-eid  https://installer.id.ee/media/install-scripts/C6C83D68.pub  https://installer.id.ee/media/ubuntu/ resolute main

    # mozilla/firefox:  https://support.mozilla.org/en-US/kb/install-firefox-linux#w_install-firefox-deb-package-for-debian-based-distributions-recommended
    #create_apt_source  mozilla  https://packages.mozilla.org/apt/repo-signing-key.gpg  https://packages.mozilla.org/apt/ mozilla main

    # gh: (from https://github.com/cli/cli/blob/trunk/docs/install_linux.md#debian-ubuntu-linux-raspberry-pi-os-apt):
    #create_apt_source -a  gh  https://cli.github.com/packages/githubcli-archive-keyring.gpg  https://cli.github.com/packages/ stable main

    # wezterm: (from https://wezterm.org/install/linux.html):
    create_apt_source -f 0CA603116C960BAFB2BF310BD7BA31CF90C4B319  wezterm  https://apt.fury.io/wez/gpg.key  https://apt.fury.io/wez/ '*' '*'

    # nushell: https://www.nushell.sh/book/installation.html#package-managers
    create_apt_source -f F7939B750FA1789832D67A809E755FC365BF00D5  nushell  https://apt.fury.io/nushell/gpg.key  https://apt.fury.io/nushell/  /

    # tailscale: https://tailscale.com/download/linux/debian-bookworm
    # for params see also https://pkgs.tailscale.com/stable/debian/trixie.list & https://tailscale.com/install.sh
    #create_apt_source  tailscale  https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg  https://pkgs.tailscale.com/stable/debian trixie main

    # cloudflare warp client: https://pkg.cloudflareclient.com/#debian
    create_apt_source -f C068A2B5771775193CBE1F2F6E2DD2174FA1C3BA  cloudflare-warp  https://pkg.cloudflareclient.com/pubkey.gpg  https://pkg.cloudflareclient.com/ trixie main

    exe 'sudo apt-get --yes update'
}


# to add additional locales, uncomment wanted locale in /etc/locale.gen and run `sudo locale-gen`;
#
# - to display current active locale settings, run  $ locale
override_locale_time() {
    local conf_file loc_file i modified

    readonly conf_file='/etc/default/locale'
    readonly loc_file='/etc/locale.gen'

    is_f -m 'cannot change our locale config' "$conf_file" || return 1

    # generate missing locales: {{{
    is_f -nm 'cannot add locales' "$loc_file" || return 1
                #'et_EE.UTF-8' \
    for i in \
                'en_GB.UTF-8' \
                'en_US.UTF-8' \
            ; do
        if ! grep -qE "^$i" "$loc_file"; then
            exe "sudo sed -i --follow-symlinks 's|^# $i|$i|' '$loc_file'" || return 1
            modified=1
        fi
    done
    [[ -n "$modified" ]] && exe 'sudo locale-gen'
    # }}}

    # change our LC_TIME, so first day of week is Mon (from https://wiki.debian.org/Locale#First_day_of_week);
    # en-gb gives us 24h clock & Monday as first day of the week. note `update-locale`
    # validates the locale, so it needs to be generated first:
    if ! grep -qE '^LC_TIME=.?en_GB\.UTF-8' "$conf_file"; then
        exe 'sudo update-locale LC_TIME=en_GB.UTF-8' || return 1
    fi

    return 0
}


install_progs() {
    exe 'sudo apt-get --yes update'

    install_setup_mise
    install_uv  # install as one of the first tools so pipx backend will default to `uv`
    install_webdev
    install_from_repo
    install_from_flatpak
    install_own_builds  # has to be after install_from_repo()

    is_native && install_gpu_drivers
    is_native && install_cpu_microcode_pkg
    #is_native && install_games

    post_install_progs_setup
}


# TODO: avail as flatpak: https://flathub.org/en/apps/org.xonotic.Xonotic
install_xonotic() {
    local url

    # note we're selecting a mirror URL here:
    url="$(curl "${CURL_COMMON[@]}" --retry 2 'https://xonotic.org/download/' \
        | grep -Po '<a href="\Khttps://dl\.xonotic.org/xonotic-[0-9.]+\.zip(?="><i class=".*"></i>\s*xonotic.org</a>.*DE)')" \
        || { err "couldn't resolve xonotic version"; return 1; }
    install_from_url -D -d "$BASE_PROGS_DIR" xonotic "$url" || return 1

    # TODO: use glx or sdl script? best try both and benchmark w/ included 'the-big-benchmark'
    create_link "$BASE_PROGS_DIR/xonotic/xonotic-linux-glx.sh" "$HOME/bin/xonotic"

    ######################################
    # TODO: this doesn't work atm, as it fetches also older versions' urls:
    #install_from_any -D -d "$BASE_PROGS_DIR" xonotic 'https://xonotic.org/download/' 'https://dl\.xonotic.org/xonotic-[0-9.]+\.zip'
    #create_link "$BASE_PROGS_DIR/xonotic/xonotic-linux-glx.sh" "$HOME/bin/xonotic"
}


install_games() {
    #install_xonotic
    #install_block openttd  # openttd = transport tycoon deluxe
    true
}


# https://github.com/fwupd/fwupd
# depends on the fwupd package
#
# note this is only manually executed, not during automatic install/upgrades
upgrade_firmware() {
    local e

    # display all devices detected by fwupd:
    exe -c 0,2 'fwupdmgr get-devices' || return 1

    # download latest metadata from LVFS:
    exe -c 0,2 'fwupdmgr refresh' || return 1  # note it can exit w/ 2, and saying it was refreshed X time ago; not the case if passing '--force' flag to it

    # if updates are available, they'll be displayed:
    exe -c 0,2 -r 'fwupdmgr get-updates'
    e=$?
    if [[ $e -eq 2 ]]; then
        report "no updates avail"
        return 0
    elif [[ $e -ne 0 ]]; then
        return $e
    fi

    # downlaod and apply all updates (will be prompted first)
    exe 'fwupdmgr update'
}


# TODO: /etc/modules is still supported by debian, but is an older system/mechanic; perhaps
# start using /etc/modules-load.d/ instead? as of '25 debian appears to symlink
# /etc/modules-load.d/modules.conf -> /etc/modules, so who knows...
#
# Note: dashes & underscores are interchangeable in module names.
# List loaded kernel modules via  `lsmod | bat`
#
# TODO:
# - block following modules:
#   - blacklist pcspkr  (see https://wiki.archlinux.org/title/PC_speaker#Globally)
install_kernel_modules() {
    local conf i
    local -a modules

    conf='/etc/modules'

    is_f -m 'skipping extra kernel module(s) installation' "$conf" || return 1

    # note as per https://wiki.archlinux.org/title/Backlight :
    #   > Using ddcci and i2c-dev simultaneously may result in resource conflicts such as a Device or resource busy error.
    #
    # list of modules to be added to $conf for auto-loading at boot:
    # TODO: device detection w/ ddcci-dkms driver is problematic in '25; see:
    #      - https://gitlab.com/ddcci-driver-linux/ddcci-driver-linux/-/issues/46
    #      - https://gitlab.com/ddcci-driver-linux/ddcci-driver-linux/-/issues/42
    #      - https://gitlab.com/ddcci-driver-linux/ddcci-driver-linux/-/issues/7
    modules=(
        ddcci  # provided by ddcci-dkms pkg
    )

    # from https://www.ddcutil.com/kernel_module/ : only load i2c on demand if it's not already loaded into kernel:
    # note: "As of release 1.4, ddcutil installation should automatically install this file, making manual configuration unnecessary."
    i="/lib/modules/$(uname -r)/modules.builtin"
    is_f -nm 'fix the logic!' "$i"  # sanity
    grep -q  i2c-dev.ko  "$i" || modules+=(i2c-dev)

    # ddcci-dkms gives us DDC support so we can control also external monitor brightness (via brillo et al; not related to i2c-dev/ddcutil)
    # note project is @ https://gitlab.com/ddcci-driver-linux/ddcci-driver-linux
    install_block  ddcci-dkms || return 1

    for i in "${modules[@]}"; do
        grep -Fxq "$i" "$conf" || exe "echo $i | sudo tee -a '$conf' > /dev/null"
    done
}


# to force ver: apt-get install linux-image-amd64:version
# check avail vers: apt-cache showpkg linux-image-amd64
upgrade_kernel() {
    local arch
    local -a kernels_list

    # install kernel meta-packages:
    # NOTE: these meta-packages only required, if using non-stable debian;
    # they keep the kernel and headers in sync; also note 'linux-image-amd64'
    # always pulls in latest kernel by default.
    if is_64_bit; then
        report "first installing kernel meta-packages..."
        install_block '
            linux-image-amd64
            linux-headers-amd64
        '
        readonly arch='amd64'  # or instead of magic string, do  $ dpkg --print-architecture
    else
        err "we're not running amd64 system. make sure it's correct. skipping kernel meta-package installation..."
        sleep 10
    fi

    is_interactive && [[ "$MODE" -eq 0 ]] || return 0

    # search for available kernel images:
    readarray -t kernels_list < <(apt-cache search --names-only "^linux-image-[-.0-9]+.*$arch\$" | cut -d' ' -f1 | sort -r --version-sort)

    [[ -z "${kernels_list[*]}" ]] && { err "apt-cache search didn't find any kernel images. skipping kernel upgrade"; sleep 5; return 1; }

    while true; do
        echo
        #report "note kernel was just updated, but you can select different ver:"
        report "select kernel to install: (select none to skip kernel change)\n"
        select_items -s "${kernels_list[@]}"

        if [[ -n "$__SELECTED_ITEMS" ]]; then
            report "installing ${__SELECTED_ITEMS}..."
            exe "sudo apt-get install $__SELECTED_ITEMS"
            break
        else
            confirm "no items were selected; skip kernel change?" && break
        fi
    done

    unset __SELECTED_ITEMS
}


# note this should still be common for both work & non-work
install_devstuff() {
    #install_rebar
    install_gh_extensions
    install_worktrunk
    install_lazygit
    install_lazydocker
    install_dive
    #install_gitkraken

    #install_saml2aws
    #install_aia
    install_kustomize
    install_freelens
    install_k9s
    install_krew
    install_popeye
    #install_kops
    install_kubectx
    install_kube_ps1
    install_sops
    is_native && install_grpcui
    #install_postman
    #install_bruno
    #install_terragrunt
    install_minikube
    #install_coursier

    #install_jdtls
    install_agentic_lsp
    install_codegraph
    install_graymatter
    install_ast_grep
    install_dcg
    install_setup_claude

    install_kubectl

    #py_install pre-commit pre-commit-hooks
    install_block 'pre-commit pre-commit-hooks'
}


# 'own build' as in everything from not the debian repository; either build from
# source, or fetch from the interwebs and install/configure manually.
#
# note single-task counterpart would be __choose_prog_to_build()
install_own_builds() {

    #prepare_build_container

    #install_fzf
    install_neovide
    #install_keepassxc
    #install_keybase
    #build_goforit
    #build_copyq
    install_lesspipe
    install_lessfilter
    is_native && install_uhk_agent
    #is_native && build_ddcutil  # currently installing from repo
    install_seafile_cli
    # TODO: why are ferdium&discord behind is_native?
    is_native && install_ferdium
    #install_xournalpp
    #install_zoxide
    install_sesh
    install_ripgrep
    install_rga
    install_gitlogue
    #install_browsh
    #install_treesitter
    #install_vnote
    #install_obsidian
    install_delta
    install_dust
    install_ctags
    #install_bandwhich
    is_btrfs && install_btdu
    #install_difftastic
    install_rmpc
    install_peco
    install_fd
    install_jd
    install_bat
    install_television
    install_sad
    install_glow
    install_btop
    install_ytdl
    install_fence
    install_procs
    install_procinfo
    #install_alacritty
    install_wezterm
    install_atuin
    install_lnav
    install_croc
    install_memy
    install_kanata
    install_eza
    install_i3
    #build_polybar  # currently installing from repo
    install_gruvbox_gtk_theme
    install_darkman
    #install_weeslack
    #install_gomuks
    #is_native && install_slack_term
    #install_slack
    install_veracrypt
    install_ueberzugpp
    install_xdg_ninja
    #install_hblock
    install_open_eid
    #install_binance
    install_electrum_wallet
    install_apkeditor
    install_display_manager

    is_native && build_i3lock
    #is_native && build_i3lock_fancy
    #is_native && install_betterlockscreen
    #is_native && install_acpilight
    #is_native && install_brillo
    is_native && install_display_switch

    [[ "$PROFILE" == work ]] && install_work_builds
    install_devstuff
}


install_work_builds() {
    true
}


# build container exec
bc_exe() {
    local cmds="$*"
    exe "docker exec -it $(docker ps -qf "name=$BUILD_DOCK") bash -c '$cmds'"
}


# build container install
bc_install() {
    local -ra progs=("$@")
    bc_exe "DEBIAN_FRONTEND=noninteractive  NEEDRESTART_MODE=l  apt-get --yes install ${progs[*]}" || return $?
    #bc_exe "${APT_ENVS:+$APT_ENVS }apt-get ${APT_OPTS:+$APT_OPTS } --yes install ${progs[*]}" || return $?
}


prepare_build_container() {  # TODO container build env not used atm
    if [[ -z "$(docker ps -qa -f name="$BUILD_DOCK")" ]]; then  # container hasn't been created
        #exe "docker create -t --name '$BUILD_DOCK' debian:testing-slim" || return 1  # alternative to docker run
        exe "docker run -dit --name '$BUILD_DOCK' -v '$BASE_BUILDS_DIR:/out' debian:testing-slim" || return 1
        bc_exe "apt-get --yes update" || return 1
        bc_install git checkinstall build-essential devscripts equivs cmake || return 1
    fi

    if [[ -z "$(docker ps -qa -f status=running -f name="$BUILD_DOCK")" ]]; then
        exe "docker start '$BUILD_DOCK'" || return 1
    fi

    bc_exe "apt-get --yes update"
}


# note this function optimistically handles the version tracking, although
# installation happens by the caller and might fail.
#
# -T      - instead of grepping via asset rgx, go with the latest tarball
# -Z      - instead of grepping via asset rgx, go with the latest zipball
# -v ver  - specify tag to install; this is to pin a version
# -B      - go with the newest release, pre-releases included; for projects
#           that only publish pre-releases (e.g. betas), for which forge's
#           /releases/latest is 404
# -L      - if multiple assets match the regex, go with the most recently uploaded
#           one; e.g. for re-uploaded/respun builds of the same release
# -C      - pull from codeberg forge (default is gh)
#
# $1 - git user/repo
# $2 - asset regex to be used (for jq's test()) to parse correct item from GH /releases page. note jq requires most likely double-backslashes!
# $3 - what to rename resulting file as; optional, but recommended
#
# unless a version is pinned via -v, releases younger than $GIT_RLS_MIN_AGE_DAYS
# are skipped in favour of the newest one old enough; downloaded asset is verified
# against forge-provided digest or upstream checksum file when available.
#
# see also:
#  - https://github.com/OhMyMndy/bin-get
#  - https://github.com/wimpysworld/deb-get
fetch_release_from_git() {
    local opt id OPTIND dl_url selector ver forge json skipadd chksum e pre newest
    local -a opts

    ver=latest    # default
    forge=github  # default
    while getopts 'UDsSf:n:TZv:BLC' opt; do
        case "$opt" in
            U|D|S) opts+=("-$opt") ;;
            s) skipadd=1
               opts+=("-$opt") ;;
            f|n) opts+=("-$opt" "$OPTARG") ;;
            T) selector='.tarball_url' ;;
            Z) selector='.zipball_url' ;;
            v) ver="tags/$OPTARG" ;;
            B) pre=1 ;;
            L) newest=1 ;;
            C) forge='codeberg' ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    [[ -n "$selector" && -n "$2" ]] && { err "if -T or -Z options provided, then asset regex must not be given as it won't be used"; return 1; }
    [[ -n "$pre" && "$ver" != latest ]] && { err "-B and -v options are mutually exclusive"; return 1; }
    [[ -n "$selector" && -n "$newest" ]] && { err "-L option can't be used w/ -T nor -Z"; return 1; }
    if [[ -n "$newest" ]]; then
        selector="[.assets[] | select(.name|test(\"$2\$\"))] | max_by(.created_at) | .browser_download_url"
    elif [[ -z "$selector" ]]; then
        selector=".assets[] | select(.name|test(\"$2\$\")) | .browser_download_url"
    fi

    id="${forge}-${1//\//-}${3:+-$3}"  # note we append name to the id when defined (same repo might contain multiple binaries we're installing)
    if [[ -n "$pre" ]]; then
        json="$(_git_forge_releases "$forge" "$1" 10)" \
            && json="$(jq -e 'map(select(.draft | not)) | .[0]' <<< "$json")" \
            || { err "fetching newest release of [$1] from $forge failed"; return 1; }
    else
        json="$(_git_forge_api "$forge" "$1/releases/$ver")" || { err "fetching [$ver] release of [$1] from $forge failed"; return 1; }
    fi
    dl_url="$(jq -er "$selector" <<< "$json")" || { err "asset url resolution for [$1] via selector [$selector] failed w/ $?"; return 1; }
    is_valid_url "$dl_url" || { err "resolved url for ${id} is improper: [$dl_url]; aborting"; return 1; }
    [[ -z "$skipadd" ]] && is_installed "$dl_url" "$id" && return 2  # bail fast if already installed

    if [[ "$ver" == latest && "$GIT_RLS_MIN_AGE_DAYS" -gt 0 ]]; then
        json="$(_git_aged_release "$forge" "$1" "$selector" "$json" "$id" "$pre" "$skipadd")"
        e=$?
        [[ "$e" -ne 0 ]] && return "$e"
        dl_url="$(jq -er "$selector" <<< "$json")" || { err "asset url resolution for [$1] via selector [$selector] failed w/ $?"; return 1; }
        is_valid_url "$dl_url" || { err "resolved url for ${id} is improper: [$dl_url]; aborting"; return 1; }
    fi

    chksum="$(_git_rls_asset_checksum "$json" "$dl_url")"
    _fetch_release_common "${opts[@]}" ${chksum:+-c "$chksum"} "$id" "$dl_url" "$dl_url" "$3"
}


# query git forge's repos api.
#
# $1 - forge, github || codeberg
# $2 - api path after the /repos/ segment, e.g. 'user/repo/releases/latest'
#
# gh api is authenticated via netrc entry, falling back to $GITHUB_TOKEN env var (e.g. in CI)
_git_forge_api() {
    local forge="$1" path="$2" token auth

    case "$forge" in
        github)
            # note escaping for curl config syntax:
            if token="$(getnetrc curl@ghapi.com 2>/dev/null)" && [[ -n "$token" ]]; then
                token="${token//\\/\\\\}"; auth="user = \"${token//\"/\\\"}\""
            elif [[ -n "$GITHUB_TOKEN" ]]; then
                token="${GITHUB_TOKEN//\\/\\\\}"; auth="header = \"Authorization: Bearer ${token//\"/\\\"}\""
            else
                report "couldn't resolve gh api token"
            fi
            # auth is passed as curl config via stdin (-K -) to keep it out of argv, ie /proc/*/cmdline;
            # note including api version is recommended: https://docs.github.com/en/rest/using-the-rest-api/troubleshooting-the-rest-api#not-a-supported-version
            curl "${CURL_COMMON[@]}" -K - -H 'X-GitHub-Api-Version:2022-11-28' -- "https://api.github.com/repos/$path" <<< "$auth"
            ;;
        codeberg)
            curl "${CURL_COMMON[@]}" -- "https://codeberg.org/api/v1/repos/$path"
            ;;
        *) err "unexpected forge source [$forge]"; return 1 ;;
    esac
}


# echo json list of given repo's releases, newest first
#
# $1 - forge
# $2 - git user/repo
# $3 - max nr of releases to list
_git_forge_releases() {
    local forge="$1" repo="$2" n="$3" p

    [[ "$forge" == github ]] && p='per_page' || p='limit'
    _git_forge_api "$forge" "$repo/releases?${p}=$n"
}


# echo the age of given timestamp in full days
_age_days() {
    local ts
    ts="$(date -d "$1" +%s 2>/dev/null)" || return 1  # date(1) as opposed to jq, as codeberg's timestamps include utc offset
    echo "$(( ($(date +%s) - ts) / 86400 ))"
}


# if given release is younger than $GIT_RLS_MIN_AGE_DAYS, find the newest
# non-draft, non-prerelease (unless $6) release that's old enough and has an
# asset matching our selector. echoes json of the release to be used.
#
# returns 2 if a release newer than the one we'd fall back to is already
# installed, as otherwise we'd be downgrading.
#
# $1 - forge
# $2 - git user/repo
# $3 - jq asset selector
# $4 - json of the latest release
# $5 - installation id
# $6 - non-empty to consider pre-releases as well; optional
# $7 - non-empty to skip the is-installed check (ie -s opt); optional
_git_aged_release() {
    local forge repo selector json id pre skip_installed_check list age tag i ts url

    forge="$1"; repo="$2"; selector="$3"; json="$4"; id="$5"; pre="$6"; skip_installed_check="$7"

    age="$(_age_days "$(jq -r '.published_at // .created_at' <<< "$json")")" || { err "couldn't resolve age of [$repo] release"; return 1; }
    [[ "$age" -ge "$GIT_RLS_MIN_AGE_DAYS" ]] && { printf '%s' "$json"; return 0; }

    tag="$(jq -r '.tag_name' <<< "$json")"
    list="$(_git_forge_releases "$forge" "$repo" 30)" || { err "fetching [$repo] releases from $forge failed"; return 1; }

    # note releases are ordered newest first
    while IFS=$'\t' read -r i ts url; do
        [[ -z "$skip_installed_check" ]] && is_installed "$url" "$id" && return 2
        age="$(_age_days "$ts")" || continue
        if [[ "$age" -ge "$GIT_RLS_MIN_AGE_DAYS" ]]; then
            report "[$repo] release [$tag] is younger than ${GIT_RLS_MIN_AGE_DAYS} days, going with [$(jq -r ".[$i].tag_name" <<< "$list")]"
            jq ".[$i]" <<< "$list"
            return 0
        fi
    done < <(jq -r --arg pre "$pre" "to_entries[]
        | select((.value.draft | not) and ((\$pre | length > 0) or (.value.prerelease | not)))
        | [.key, (.value.published_at // .value.created_at), ([.value | try ($selector)][0])]
        | select(.[2] != null)  # releases w/o matching asset
        | @tsv" <<< "$list")

    err "no [$repo] release older than ${GIT_RLS_MIN_AGE_DAYS} days found"
    return 1
}


# echo [algo:hash] checksum of given release asset, or nothing if unavailable.
# primary source is the digest computed by the forge itself (github does that
# for assets uploaded since mid-'25); fallback is upstream-provided checksum file.
#
# note both are only as trustworthy as the upstream account uploading the
# assets; it's mostly protection against tampering/corruption after upload.
#
# $1 - release json
# $2 - asset download url
_git_rls_asset_checksum() {
    local json="$1" url="$2" asset digest sums_url sums hash i

    asset="${url##*/}"
    digest="$(jq -r --arg u "$url" '.assets[]? | select(.browser_download_url == $u) | .digest // empty' <<< "$json")"
    if [[ "$digest" =~ ^(sha256|sha512):[[:xdigit:]]+$ ]]; then
        echo "$digest"
        return 0
    fi

    # per-asset checksum files first, then common ones like SHA256SUMS, checksums.txt, proj_1.0_checksums.txt:
    sums_url="$(jq -r --arg a "$asset" '[.assets[]?
        | select(.name == ($a + ".sha256") or .name == ($a + ".sha256sum") or .name == ($a + ".sha512"))]
        + [.assets[]? | select(.name | test("(^|[-_.])(sha256sums?|sha512sums?|checksums?)(\\.txt)?$"; "i"))]
        | .[0].browser_download_url // empty' <<< "$json")"

    if [[ -n "$sums_url" ]] && is_valid_url "$sums_url"; then
        sums="$(curl "${CURL_COMMON[@]}" --max-filesize 1048576 -- "$sums_url")" || { report "fetching checksums from [$sums_url] failed"; return 0; }
        [[ "${sums_url##*/}" == "$asset".sha* ]] && i=1 || i=0  # per-asset file, might contain just the hash
        hash="$(awk -v a="$asset" -v single="$i" '
            { f = $NF; sub(/^\*/, "", f); sub(/^\.\//, "", f) }
            f == a || (single && NR == 1 && NF == 1) { print $1; exit }' <<< "$sums")"

        case "${#hash}" in
            64)  [[ "$hash" =~ ^[[:xdigit:]]+$ ]] && { echo "sha256:$hash"; return 0; } ;;
            128) [[ "$hash" =~ ^[[:xdigit:]]+$ ]] && { echo "sha512:$hash"; return 0; } ;;
        esac
    fi

    report "no checksum available for [$asset], skipping verification"
}


# common logic for both fetch_release_from_{git,any}()
#
# returns 2 if given version is already installed (unless -s)
# TODO: as of '25 only user is fetch_release_from_git()
#
# TODO: try to add install logic/flow path in here??
#       the pass-through of flags to install_file() is messy tho, so unsure
#
_fetch_release_common() {
    local opt noextract skipadd chksum id ver dl_url name tmpdir file OPTIND
    local -a extract_opts

    while getopts 'UsDSf:n:c:' opt; do
        case "$opt" in
            U) noextract=1 ;;
            s) skipadd=1 ;;
            c) chksum="$OPTARG" ;;  # algo:hash, e.g. sha256:abc...
            D|S) extract_opts+=("-$opt") ;;
            f|n) extract_opts+=("-$opt" "$OPTARG") ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    id="$1"
    ver="$2"
    dl_url="$3"
    name="$4"  # optional, but recommended

    [[ "$name" == */* ]] && { err "name arg can't be a path, but was [$name]"; return 1; }
    [[ -z "$skipadd" ]] && is_installed "$ver" "$id" && return 2  # bail fast if already installed
    tmpdir="$(mkt "release-from-${id}")" || return 1

    report "fetching [$dl_url]..."
    exe "wget --user-agent='$USER_AGENT' --content-disposition -q --directory-prefix=$tmpdir '$dl_url'" || { err "wgetting [$dl_url] failed with $?"; return 1; }
    file="$(find "$tmpdir" -type f)"
    [[ -s "$file" ]] || { err "couldn't find single downloaded file in [$tmpdir]"; return 1; }
    [[ -z "$chksum" ]] || verify_checksum "$file" "$chksum" || return 1

    if [[ -z "$noextract" ]] && is_archive "$file"; then
        file="$(extract_tarball "${extract_opts[@]}" "$file")" || return 1
    fi

    # TODO: should we invoke install_file() from this function instead of this reused logic? unsure..better read TODO at the top of this fun
    if [[ -n "$name" && "$(basename -- "$file")" != "$name" ]]; then
        exe "mv -- '$file' '$tmpdir/$name'" || { err "renaming [$file] to [$tmpdir/$name] failed"; return 1; }
        file="$tmpdir/$name"
    fi

    # logged only once caller confirms installation via dl_log_commit():
    [[ -z "$skipadd" ]] && _dl_log_pending "$file" "$id" "$ver"

    #sanitize_apt "$tmpdir"  # think this is not really needed...
    echo "$file"  # note returned should be indeed path, even if only relative (ie './xyz'), not cleaned basename
    return 0
}


# $1 - file to verify
# $2 - expected checksum in [algo:hash] format, where algo is sha256 || sha512
verify_checksum() {
    local file="$1" algo hash actual

    algo="${2%%:*}"
    hash="${2#*:}"
    [[ "$algo" == sha256 || "$algo" == sha512 ]] || { err "unsupported checksum algo [$algo]"; return 1; }

    actual="$("${algo}sum" -- "$file" | cut -d' ' -f1)" || { err "${algo}sum on [$file] failed"; return 1; }
    if [[ "${actual,,}" != "${hash,,}" ]]; then
        err "$algo checksum mismatch for [$file]: expected [$hash], got [$actual]"
        return 1
    fi

    report "$algo checksum of [${file##*/}] verified"
}


# scrape download url(s) from given page & print them
#
# -H attr   - html attribute holding the url; defaults to 'href'
# -M        - allow multiple (newline-separated) results
# -S        - if multiple results, print only the largest one as per version sort
# -E regex  - exclude matching urls
# $1        - page url
# $2        - regex the url needs to end with (grep -P)
#
# returns 1 if no urls were found, or multiple were found w/o -M nor -S
resolve_dl_urls() {
    local opt OPTIND multi zort excluded attr loc grep_tail page dl_url urls domain u

    attr=href  # default
    while getopts 'MSE:H:' opt; do
        case "$opt" in
            H) attr="$OPTARG" ;;  # html attribute holding the url, e.g. data-download-url
            M) multi=1 ;;  # ie multiple newline-separated urls/results are allowed (but not required!)
            S) zort=1 ;;  # if multiple urls, sort it down to single largest one. mnemonic: sort/single
            #E) excluded="(?=^((?!$OPTARG).)*$)" ;;  # pattern to blacklist from url matching; see https://superuser.com/a/537631/179401
                                                    # !! note this will exclude fail
                                                    # to match if pattern is anywhere
                                                    # on the page!!
                                                    #readonly dl_url="$(grep -Po "$excluded"'.* href="\K'"$grep_tail"'(?=")' <<< "$page" | sort --unique)"
            E) excluded="$OPTARG" ;;  # pattern to blacklist from matched url
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    readonly loc="$1"
    readonly grep_tail="$2"
    [[ "$attr" =~ ^[a-zA-Z][-a-zA-Z0-9_]*$ ]] || { err "invalid html attribute name [$attr]"; return 1; }  # as it's interpolated into a regex

    domain="$(grep -Po '^https?://([^/]+)(?=)' <<< "$loc")"
    page="$(wget "$loc" --user-agent="$USER_AGENT" -q -O -)" || { err "wgetting [$loc] failed with $?"; return 1; }
    dl_url="$(grep -Po " ${attr}=[\"']\K[^'\" ]*${grep_tail}(?=[\"'])" <<< "$page" | sort --unique)"  # note attr value is sometimes double, sometimes (but rarely) single quote

    if [[ -z "$dl_url" ]]; then
        err "no urls found from [$loc] for pattern [$grep_tail]"
        return 1
    fi

    while IFS= read -r u; do
        [[ -n "$excluded" ]] && grep -Eq "$excluded" <<< "$u" && continue
        [[ "$u" == /* ]] && u="${domain}$u"  # convert to fully qualified url

        u="$(html2text -width 1000000 <<< "$u")" || err "html2text processing for [$u] failed w/ [$?]"
        is_valid_url "$u" || { err "[$u] is not a valid download link"; return 1; }
        urls+="$u"$'\n'
    done <<< "$dl_url"

    # note we strip trailing newline in sort input:
    urls="$(sort --version-sort <<< "${urls:0:$(( ${#urls} - 1 ))}")"

    # debug:
    #report "   urls #:  $(wc -l <<< "$urls")"
    #report "   urls:  $(echo -e "$urls")"
    #report "   urls2:  [$(echo "$urls")]"

    if [[ -z "$urls" ]]; then
        err "all urls got filtered out after processing [$dl_url]?"  # TODO: this would never happen right?
        return 1
    elif [[ -n "$zort" ]] && ! is_single "$urls"; then
        urls="$(tail -n1 <<< "$urls")"
    elif [[ -z "$multi" ]] && ! is_single "$urls"; then
        err "multiple urls found from [$loc] for pattern [$grep_tail], but expecting a single result:"
        err "$urls"
        return 1
    fi

    echo "$urls"
}


# Fetch a file from a given page and install it.
#
# Note we will automaticaly extract the asset (and expect to locate a single file
# in the extracted result) if it's archived/compressed; pass -U to skip that step.
#
# -U     - skip extracting if archive and pass compressed/tarred ball as-is.
# -s     - skip adding fetched asset in $GIT_RLS_LOG
# -n     - filename pattern to be used by find; works together w/ -f;
# -f     - $file output pattern to grep for in order to filter for specific
#          single file from unpacked tarball (meaning it's pointless when -U is given);
#          as it stands, the _first_ file matching given filetype is returned, even
#          if there were more. works together w/ -n
# -d /target/dir    - dir to install pulled binary in, optional. (see install_file())
#                     note if installing whole dirs (-D), it should be the root dir;
#                     /$name will be created/appended by install_file()
# -D                - see install_file()
# -A                - install file as-is, do not derive method from mime;
#                     implies -U
# -H attr           - html attribute to extract the asset url from; defaults to href
# -I     - entity identifier (for logging/version tracking et al);
#          optional, if missing then use $name
#
# $1 - name of the binary/resource; also used in installed ver tracking.
# $2 - url to extract the asset url from;
# $3 - build/file regex to be used (for grep -Po) to parse correct item from GH /releases page src;
#      note it matches 'til the very end of url (ie you should only provide the latter bit);
#
# see also: install_from_url() - note effectively ...from_url() differs that it's not doing url parsing from the page, but it's fed the actual asset url as a param
install_from_any() {
    local skipadd opt
    local name loc url_ptrn dl_url ver f OPTIND tmpdir id
    local -a install_file_args resolve_args

    while getopts 'sf:n:d:O:P:UDAH:I:' opt; do
        case "$opt" in
            s) skipadd=1 ;;
            H) resolve_args+=(-H "$OPTARG") ;;
            f|n|d|O|P) install_file_args+=("-$opt" "$OPTARG") ;;
            U|D|A) install_file_args+=("-$opt") ;;
            I) id="$OPTARG" ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    readonly name="$1"
    readonly loc="$2"
    readonly url_ptrn="$3"

    id="${id:-$name}"

    dl_url="$(resolve_dl_urls "${resolve_args[@]}" "$loc" "$url_ptrn")" || return 1
    ver="$(resolve_ver "$dl_url")" || return 1
    [[ -z "$skipadd" ]] && is_installed "$ver" "$id" && return 2

    # instead of _fetch_release_common(), fetch ourselves (just like we do in install_from_url()):
    tmpdir="$(mkt "install-from-any-${id}")" || return 1
    exe "wget --content-disposition --user-agent='$USER_AGENT' -q --directory-prefix=$tmpdir '$dl_url'" || { err "wgetting [$dl_url] failed with $?"; return 1; }
    f="$(find "$tmpdir" -type f)"
    [[ -s "$f" ]] || { err "couldn't find single downloaded file in [$tmpdir]"; return 1; }

    install_file "${install_file_args[@]}" "$f" "$name" || return 1

    [[ -z "$skipadd" ]] && add_to_dl_log "$id" "$ver"
    return 0
}


# Fetch and extract a tarball from given github /releases page.
# Whether extraction is done into $PWD or a new tmpdir, is controlled via -S option.
#
# Also note the operation is successful only if a single directory gets extracted out.
#
#   -T|Z|C   see doc on fetch_release_from_git()
#   -S       see extract_tarball()
#
# $1 - git user/repo
# $2 - build/file regex to be used (for grep -P) to parse correct item from GH /releases page src.
#
# @returns {string} path to root dir of extraction result, IF we found a
#                   _single_ dir in the result.
# @returns {bool} true, if we found a _single_ dir in result
fetch_extract_tarball_from_git() {
    local opt OPTIND
    local -a opts

    opts=(-D)
    while getopts 'TZCS' opt; do
        case "$opt" in
            T|Z|C|S) opts+=("-$opt") ;;
            *) fail "unexpected arg [$opt] passed to ${FUNCNAME[0]}()" -1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    fetch_release_from_git "${opts[@]}" "$1" "$2"
}


# Extract given tarball file. Optionally also first downloads the tarball.
# Note it'll be extracted into newly-created tempdir; if -S opt is provided, it
# gets extracted into current $pwd instead.
# Also note the operation is successful only if a single file gets extracted out,
# unless -D option is provided, in which case extracted root dir is returned.
#
# Note input $file is removed upon successful extraction
#
# -S     - flag to extract into current $PWD, ie won't create a new tempdir.
# -D     - we want extracted root dir, not a single file;
# -n     - filename pattern to be used by find; works together w/ -f;
# -f     - `file` output pattern to grep for in order to filter for specific
#          single file from unpacked tarball;
#
# $1 - tarball file to be extracted, or a URL where to fetch file from first
#      TODO: remove url support? as we're not tracking the version this way.
#            I guess it could be left for the caller to track.
#
# @returns {string} path to root dir of extraction result, IF we found a
#                   _single_ dir in the result.
# @returns {bool} true, if we found a _single_ file (or dir, if -D option is provided)
#                 in result; also the full path to dir/file is returned.
extract_tarball() {
    local opt standalone dir_only file_filter name_filter file dir OPTIND tmpdir

    while getopts 'SDf:n:' opt; do
        case "$opt" in
            S) readonly standalone=1 ;;
            D) dir_only=1 ;;
            f) readonly file_filter="$OPTARG"
               unset dir_only ;;
            n) readonly name_filter="$OPTARG"
               unset dir_only ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    file="$1"

    if is_valid_url "$file"; then
        tmpdir="$(mkt "tarball-download-extract")" || return 1
        exe "wget --content-disposition --user-agent='$USER_AGENT' -q --directory-prefix=$tmpdir '$file'" || { err "wgetting [$file] failed with $?"; return 1; }
        file="$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type f)"
    fi

    is_f "$file" || return 1
    file="$(realpath -- "$file")"  # as we pushd before extracting
    [[ ( -n "$file_filter" || -n "$name_filter" ) && -n "$dir_only" ]] && { err "[fnD] options are mutually exclusive"; return 1; }
    is_archive "$file" || { err "[$file] is not an archive, cannot decompress"; return 1; }

    if [[ -z "$standalone" ]]; then
        tmpdir="$(mkt "tarball-extract")" || return 1
        exe "pushd -- $tmpdir" || return 1
    fi

    if [[ "$file" == *.tbz ]]; then  # TODO: aunpack can't unpack tbz
        exe "tar -xjf '$file'" > /dev/null || { err "extracting [$file] failed w/ $?"; [[ -z "$standalone" ]] && popd; return 1; }
    else
        exe "aunpack --extract --quiet '$file'" > /dev/null || { err "extracting [$file] failed w/ $?"; [[ -z "$standalone" ]] && popd; return 1; }
    fi

    exe "rm -f -- '$file'" || { [[ -z "$standalone" ]] && popd; return 1; }

    dir="$(find "$(pwd -P)" -mindepth 1 -maxdepth 1 -type d)"  # do not verify -d $dir _yet_ - ok to fail if $dir_only is unset
    [[ -z "$standalone" ]] && exe popd

    if [[ -n "$dir_only" ]]; then
        [[ -d "$dir" ]] || { err "couldn't find single extracted dir in extracted tarball in [$(pwd -P)]"; return 1; }
        echo "$dir"
        return 0
    fi

    # following is dir_only = 0, i.e. we're looking for a specific file (not a dir!) under extracted tarball...
    [[ -n "$standalone" ]] && dir='.' || dir="$tmpdir"

    # TODO: support recursive extraction?
    if [[ -n "$file_filter" ]]; then
        local -a files
        while IFS= read -r -d $'\0' file; do
            file -iLb "$file" | grep -Eq "$file_filter" && files+=("$file")
        done < <(find "$dir" -name "${name_filter:-*}" -type f -print0)
        if [[ "${#files[@]}" -ne 1 ]]; then
            err "matched [${#files[@]}] extracted/uncompressed files in [$(realpath "$dir")], expected 1"
            return 1
        fi
        file="${files[0]}"
    else
        file="$(find "$dir" -name "${name_filter:-*}" -type f)"
        [[ -f "$file" ]] || { err "couldn't locate single extracted/uncompressed file in [$(realpath "$dir")]; resulting/found asset is [$file]"; return 1; }
    fi

    echo "$file"; return 0
    # do NOT remove $tmpdir! caller can clean up if they want
}


# Fetch a file from given github /releases page, and install the executable binary.
# Convenience function.
install_bin_from_git() {
    # as to why we include 'sharedlib', see https://gitlab.freedesktop.org/xdg/shared-mime-info/-/issues/11 (e.g. some rust binaries are like that)
    install_from_git -f 'application/x-(pie-)?(sharedlib|executable)' "$@"
}


# common gh installer
#
# TODO: see https://github.com/houseabsolute/ubi
#       and https://github.com/aquaproj/aqua
#
# -U                 - do not upack the compressed/archived asset
# -A                 - install file as-is, do not derive method from mime;
#                      implies -U
# -O, -P             - see install_file()
# -d /target/dir     - dir to install pulled binary in, optional
# -N name            - what to name pulled file/dir to, optional, but recommended
# -n, -f, -v, -T, -Z, -C, -D, -B, -L - see fetch_release_from_git()
# $1 - git user/repo
# $2 - build/file regex to be used (for grep -P) to parse correct item from GH /releases page src.
install_from_git() {
    local opt f name OPTIND
    local -a install_file_args fetch_git_args

    while getopts 'UDAN:O:P:d:n:f:v:TZCBL' opt; do
        case "$opt" in
            U|D) install_file_args+=("-$opt")
                 fetch_git_args+=("-$opt") ;;
            A) install_file_args+=("-$opt")
               fetch_git_args+=(-U) ;;
            N) name="$OPTARG" ;;
            O|P|d) install_file_args+=("-$opt" "$OPTARG") ;;
            n|f|v) fetch_git_args+=("-$opt" "$OPTARG") ;;
            T|Z|C|B|L) fetch_git_args+=("-$opt") ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    f="$(fetch_release_from_git "${fetch_git_args[@]}" "$1" "$2" "$name")" || return
    install_file "${install_file_args[@]}" "$f" "$name" || return 1
    dl_log_commit "$f"
}


# terminal-based presentation/slideshow tool
#
# alternatives:
# - https://github.com/visit1985/mdp
# - https://github.com/slidevjs/slidev
#   - note this is a more rich alternative
install_slides() {  # https://github.com/maaslalani/slides
    install_bin_from_git -N slides maaslalani/slides '_linux_amd64.tar.gz'
}


# note as of '26 openvpn3-client is avail in debian own repos, so no need to add their repos
install_openvpn() {
    is_pkg_installed  network-manager-gnome || { err 'network-manager-gnome pkg not installed, not installing openvpn stack'; return 1; }

    install_block '
        openvpn3-client
        network-manager-openvpn-gnome
    '
}


# Franz nag-less fork.
# might also consider free rambox: https://rambox.app/download-linux/
# another alternative: https://github.com/getstation/desktop-app
#                      https://github.com/beeper <- selfhostable built on matrix?
#                        - universal messaging app built on top of Matrix that lets you chat seamlessly across more than 10 chat networks, including WhatsApp, Telegram, and more
#                        - per https://news.ycombinator.com/item?id=39368800 :
#                          > Beeper is essentially a Matrix homeserver, plus a bunch of hosted Matrix bridges
#                        - so essentially an Element competitor/alternative
#                      qTox: https://github.com/TokTok/qTox - qTox is a chat, voice, video, and file transfer instant messaging client using the encrypted peer-to-peer Tox protocol
install_ferdium() {  # https://github.com/ferdium/ferdium-app
    #install_from_git ferdium/ferdium-app '-amd64.deb'
    #install_bin_from_git -N ferdium ferdium/ferdium-app 'x86_64.AppImage'
    fp_install 'org.ferdium.Ferdium'
}


# alternative YT client/youtube client
# also avail as flatpak
install_freetube() {  # https://github.com/FreeTubeApp/FreeTube
    install_bin_from_git -BN freetube FreeTubeApp/FreeTube 'amd64.AppImage'  # -B, as all their releases are pre-releases (as of Dec '26)
}


# https://help.seafile.com/syncing_client/install_linux_client/
# !!! "Since 9.0.7 version, we only provide official packages in AppImage format" !!!
install_seafile_cli() {
    install_from_any -H data-download-url  seaf-cli 'https://www.seafile.com/en/download/' 'Seafile-cli-x86_64-[0-9.]+AppImage'
}


# https://help.seafile.com/syncing_client/install_linux_client/
# !!! "Since 9.0.7 version, we only provide official packages in AppImage format" !!!
#
# note url is like  https://s3.eu-central-1.amazonaws.com/download.seadrive.org/Seafile-x86_64-9.0.8.AppImage
install_seafile_gui() {
    install_from_any  seafile-gui 'https://www.seafile.com/en/download/' 'Seafile-x86_64-[0-9.]+AppImage'
}


# Xournalpp is a handwriting notetaking app; I'm using it for PDF document annotation
# (ie providing that fake handwritten signature).
#
# how to sign pdf: https://viktorsmari.github.io/linux/pdf/2018/08/23/annotate-pdf-linux.html
#
# also avail in apt
install_xournalpp() {  # https://github.com/xournalpp/xournalpp
    #install_from_git xournalpp/xournalpp 'Debian-.*x86_64.deb'
    install_bin_from_git -N xournalpp xournalpp/xournalpp '-x86_64.AppImage'
}


# ueberzug drop-in replacement written in c++
# also avail via brew
install_ueberzugpp() {  # https://github.com/jstkdng/ueberzugpp
    install_from_any  ueberzugpp  'https://software.opensuse.org/download.html?project=home%3Ajustkidding&package=ueberzugpp#directDebian' \
        'Debian_Testing.*[-0-9.]+_amd64\.deb'
}


# When xdg-ninja encounters a file or directory it knows about, it will tell you
# whether it's possible to move it to the XDG location, and how to do it.
install_xdg_ninja() {  # https://github.com/b3nj5m1n/xdg-ninja
    clone_or_pull_repo "b3nj5m1n/xdg-ninja" "$BASE_PROGS_DIR"
    create_link "${BASE_PROGS_DIR}/xdg-ninja/xdg-ninja.sh" "$HOME/bin/xdg-ninja"
}


# TODO: seems to build fine, but no idea how to pass flags to cmake such as -DCMAKE_BUILD_TYPE=Release
#       or this for wayland: -DCMAKE_BUILD_TYPE=Release -DENABLE_X11=OFF ENABLE_WAYLAND=ON
build_ueberzugpp() {  # https://github.com/jstkdng/ueberzugpp#build-from-source
    local repo ver tmpdir
    local -a deps

    repo='https://github.com/jstkdng/ueberzugpp'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" ueberzugpp && return 2

    deps=(libssl-dev libvips-dev libsixel-dev libchafa-dev libtbb-dev)

    tmpdir="$(_clone_tmp ueberzugpp "$repo")" || return 1

    report 'building ueberzugpp...'
    mkpushd "$tmpdir/build" || return 1
    build_deb  ueberzugpp "${deps[@]}" || { err "build_deb() for ueberzugpp failed"; popd; return 1; }
    install_debs ./ueberzugpp_*.deb || { err "installing ueberzugpp failed"; popd; return 1; }

    exe popd
    exe "sudo rm -rf -- '$tmpdir'"

    add_to_dl_log  ueberzugpp "$ver"

    return 0
}


# resolve & print a version string for given download url, derived from its response
# headers (etag, or last redirect location, or content-disposition filename); intended to
# be passed to is_installed() & add_to_dl_log(), so it needs not be a semantic version.
#
# $1 - download url
resolve_ver() {
    local url hdrs ver

    readonly url="$1"

    # verify the passed string includes (likely) a version
    _verif_ver() {
        local v n i
        v="$1"
        [[ "$v" == http* ]] && v="$(grep -Po '^https?://([^/]+)\K.*' <<< "$v")"  # remove the domain, we only care for the path part
        n=3  # we want to see at least 3 digits in url to make it more likely we have version in it

        # increase $n by the number of digits in $v that are not part of ver:
        # NOTE: hardcoded architecture expectation
        for i in 'x86\S64' 'linux\S{,2}64' 'amd\S{,2}64'; do  # do not add '64bit' pattern here, should be covered by 'linux\S{,2}64'
            while read -r i; do
                i="${i//[!0-9]/}"  # leave only digits
                (( n += ${#i} ))  # bump up required # of digits
            done< <(grep -Eio "$i" <<< "$v")  # find occurrences of $i in $v
        done
        v="${v//[!0-9]/}"  # leave only digits
        [[ "${#v}" -ge "$n" ]]
    }

    hdrs="$(curl "${CURL_COMMON[@]}" --retry 1 --head -o /dev/stdout "$url")" || { err "curling for version from [$url] failed w/ $?"; return 1; }
    ver="$(grep -iPo '^etag:\s*"*\K\S+(?=")' <<< "$hdrs" | tail -1)"  # extract the very last redirect; resolving it is needed for is_installed() check
    if [[ "${#ver}" -le 5 ]]; then
        ver="$(grep -iPo '^location:\s*\K\S+' <<< "$hdrs" | tail -1)"  # extract the very last redirect; resolving it is needed for is_installed() check; https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Location
        if [[ "${#ver}" -le 5 ]]; then
            # TODO: is grepping for content-disposition hdr a good idea?
            #       example case of this being used is Postman
            ver="$(grep -iPo '^content-disposition:.*filename="*\K.+' <<< "$hdrs" | tail -1)"  # https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Content-Disposition
            _verif_ver "$ver" || ver="$url"  # TODO: is this okay assumption for version tracking? maybe just not store ver and always install?
        fi

        _verif_ver "$ver" || { err "ver resolve from url [$url] resource dubious, as resolved ver [$ver] doesn't have enough digits"; return 1; }
    fi

    unset _verif_ver
    echo "$ver"
}


# Fetch a file from given url, and install the binary. If url redirects to final
# file asset, we follow the redirects.
#
# -s                - skip adding fetched asset in $GIT_RLS_LOG
# -D, -A            - see install_file()
# -O owner[:group]  - see install_file()
# -P perms          - see install_file()
# -d /target/dir    - see install_file()
#                     dir to install pulled binary in, optional.
#                     note if installing whole dirs (-D), it should be the root dir;
#                     /$name will be created/appended by install_file()
# $1 - name of the binary/resource
# $2 - resource url
install_from_url() {
    local opt skipadd OPTIND name loc file ver tmpdir
    local -a opts

    while getopts 'sDAO:P:d:' opt; do
        case "$opt" in
            s) skipadd=1 ;;
            D|A) opts+=("-$opt") ;;
            O|P|d) opts+=("-$opt" "$OPTARG") ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    readonly name="$1"
    readonly loc="$2"

    [[ -z "$name" ]] && { err '[name] param required'; return 1; }

    ver="$(resolve_ver "$loc")" || return 1

    if ! is_valid_url "$loc"; then
        err "passed url for $name is improper: [$loc]; aborting"
        return 1
    elif [[ -z "$skipadd" ]] && is_installed "$ver" "$name"; then
        return 2
    fi

    tmpdir="$(mkt "install-from-url-${name}")" || return 1
    exe "wget --content-disposition --user-agent='$USER_AGENT' -q --directory-prefix=$tmpdir '$loc'" || { err "wgetting [$loc] failed with $?"; return 1; }
    file="$(find "$tmpdir" -type f)"
    is_f -nm "couldn't find single downloaded file in [$tmpdir]" "$file" || return 1

    install_file "${opts[@]}" "$file" "$name" || return 1

    [[ -z "$skipadd" ]] && add_to_dl_log "$name" "$ver"
    return 0
}


# curl given $loc and pipe it to a $shell for installation
install_from_url_shell() {
    local opt OPTIND shell name loc ver

    shell=bash  # default
    while getopts 's' opt; do
        case "$opt" in
            s) shell='sh' ;;  # TODO: rename opt to d) for dash (i.e. default shell on debian)?
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    readonly name="$1"
    readonly loc="$2"

    [[ -z "$name" ]] && { err '[name] param required'; return 1; }

    ver="$(resolve_ver "$loc")" || return 1

    if ! is_valid_url "$loc"; then
        err "passed url for $name is improper: [$loc]; aborting"
        return 1
    elif is_installed "$ver" "$name"; then
        return 2
    fi

    exe "curl -fsSL -A '$USER_AGENT' --max-time 10 --connect-timeout 3 '$loc' | $shell" || return 1
    add_to_dl_log "$name" "$ver"
}


# install given file/dir; the method depends on its mime type (unless -A):
# text & executable files are `install`ed into the target dir, .debs are apt-installed,
# archives are extracted first (unless -U), dirs are moved under target dir.
# installs under $HOME are chowned to $USER, unless -O is given.
#
# -d dir    - target dir; defaults to /usr/local/bin
# -D        - install the whole dir extracted from archive $1 (requires $2)
# -U        - don't extract archive
# -A        - install as-is, as a text file; implies -U
# -f, -n    - see extract_tarball(); exclusive w/ -D, -U & -A
# -O owner  - chown -R installed node
# -P perms  - chmod -R installed node
# $1        - file or dir to install
# $2        - optional name to install it as; required for dirs
install_file() {
    local opt OPTIND ftype target noextract owner perms file name asis
    local -a extract_opts

    target='/usr/local/bin'  # default

    while getopts 'd:DUf:n:O:P:A' opt; do
        case "$opt" in
            d) target="$OPTARG" ;;
            D) extract_opts+=("-$opt") ;;  # mnemonic: directory; ie we want the "whole directory" in case $file is tarball
            U) noextract=1 ;;  # if, for whatever the reason, an archive/tarball should not be unpacked
            f|n) extract_opts+=("-$opt" "$OPTARG") ;;  # no use if -D or -U is used
            O) owner="$OPTARG" ;;  # chown
            P) perms="$OPTARG" ;;  # chmod
            A) asis=1       # install file as-is, do not derive method from mimetype;
               noextract=1 ;;  # note -U is implied
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    file="$1"
    name="$2"  # OPTIONAL, unless installing whole uncompressed dir (-D opt)

    # installs under $HOME should be ours, not root-owned:
    [[ -z "$owner" && "${target%/}/" == "$HOME"/* ]] && owner="$USER:$USER"

    [[ -f "$file" || -d "$file" ]] || { err "node [$file] not a regular file nor a dir"; return 1; }
    is_d -m "can't install [${name:+$name///}$file]" "$target" || return 1
    if list_contains '-f' "${extract_opts[@]}" || list_contains '-n' "${extract_opts[@]}"; then
        if list_contains '-D' "${extract_opts[@]}" || [[ -n "$noextract" ]]; then
            err '[fn|DUA] options are mutually exclusive'
            return 1
        fi
    fi

    if [[ -z "$noextract" ]] && is_archive "$file"; then
        file="$(extract_tarball "${extract_opts[@]}" "$file")" || return 1
    fi

    _rename_f() {
        if [[ -n "$name" && "$(basename -- "$file")" != "$name" ]]; then  # check if rename is needed
            local tmpdir
            tmpdir="$(mkt "install-file-${name}")" || return 1
            exe "mv -- '$file' '$tmpdir/$name'" || { err "renaming [$file] to [$tmpdir/$name] failed"; return 1; }
            file="$tmpdir/$name"  # note outer $file gets reassigned
        fi
    }

    _owner_perms() {
        local f="$target/$(basename -- "$file")"
        [[ -z "$owner" ]] || exe "sudo chown -R -- '$owner' '$f'" || return 1
        [[ -z "$perms" ]] || exe "sudo chmod -R -- '$perms' '$f'" || return 1
    }

    [[ -n "$asis" ]] && ftype='text/plain; charset=' || ftype="$(file -iLb -- "$file")"  # mock as-is filetype to enable simple file move logic

    case "$ftype" in
        'text/plain; charset='*)  # same as executable/binary logic, but do not set executable flag
            _rename_f || return 1
            exe "sudo install -m644 -C --group=$USER '$file' '$target'" || return 1
            _owner_perms || return 1 ;;
        *'inode/directory; charset=binary')
            [[ -z "$name" ]] && { err "[name] arg needs to be provided when installing a directory"; return 1; }
            _rename_f || return 1
            [[ ! -e "$target/$name" ]] || exe "sudo rm -rf -- '$target/$name'" || return 1  # rm previous installation
            exe "chmod -- 'go+X' '$file'" || return 1  # make sure _everyone_ have _root_ dir listing access; non-recursive!
            exe "sudo mv -- '$file' '$target/'" || return 1
            _owner_perms || return 1 ;;
        *'executable; charset=binary' | 'text/x-shellscript; charset='* | 'text/x-perl; charset='* | 'text/x-script.python; charset='*)
            _rename_f || return 1
            exe "sudo install -m754 -C --group=$USER '$file' '$target'" || return 1
            _owner_perms || return 1 ;;
        *'debian.binary-package; charset=binary')
            exe "sudo ${APT_ENVS:+$APT_ENVS }apt-get ${APT_OPTS:+$APT_OPTS }install '$file'" || { err "apt-get installing [$file] failed"; return 1; }
            exe "rm -f -- '$file'" ;;
        *)  err "dunno how to install file [$file] - unknown type [$ftype]"
            exe "rm -f -- '$file'"
            return 1 ;;
    esac
    unset _rename_f _owner_perms
}


# for config, see https://github.com/streamlink/streamlink-twitch-gui/wiki/Recommendations
install_streamlink_twitch_gui() {  # https://github.com/streamlink/streamlink-twitch-gui
    install_bin_from_git -N twitch-gui  streamlink/streamlink-twitch-gui 'x86_64.AppImage'
}


# also avail as unverified flatpak: https://flathub.org/en/apps/us.zoom.Zoom
install_zoom() {  # https://zoom.us/download
    install_from_url -D -d "$BASE_PROGS_DIR" zoom 'https://zoom.us/client/latest/zoom_x86_64.tar.xz' || return 1
    create_link "$BASE_PROGS_DIR/zoom/zoom" "$HOME/bin/zoom"
    # or alternative to a tarball, install deb:
    #install_from_url  zoom 'https://zoom.us/client/latest/zoom_amd64.deb'
}


# htop alternative
# - also does network stats/monit
install_bottom() {  # https://github.com/ClementTsang/bottom
    install_from_git ClementTsang/bottom 'bottom_[-0-9.]+_amd64.deb'
}


# Smart tmux session manager for the terminal; good description from the creator:
#  > Sesh will sort the folders you use the most on the top in the fzf filter,
#    it does not have any sort of resurrect or continue features.
# tl;dr you configure set of tmux sessions and folders, and optionally
# execute a command when entering said dir; integrates w/ zoxide & friends;
#
# see also:
# - https://github.com/raine/workmux
# - https://github.com/raine/aven - one overview across projects, task capture from wherever work appears, first-class agent workflows, workspace isolation, and a polished terminal UI
install_sesh() {  # https://github.com/joshmedeski/sesh
    install_bin_from_git -N sesh joshmedeski/sesh 'Linux_x86_64.tar.gz'
}


# fuzzy file finder/command completer etc
# https://github.com/junegunn/fzf
# some advanced fzf usage examples:
# - https://gist.github.com/neverkas/40639a8f362d23b3dc88fa42543d12fe#fzf-tmux
install_fzf() {
    install_bin_from_git -N fzf junegunn/fzf 'linux_amd64.tar.gz'
}


# currently installing via apt
#install_nushell() {
    #install_bin_from_git -N nu nushell/nushell  'x86_64-unknown-linux-gnu.tar.gz'
#}


# TODO: looks like after initial installation apt keeps updating it automatically?!
#       yup, slack .deb is cancer: it adds sources.list and a daily cron that
#       re-creates it; prefer flatpak
install_slack() {  # https://slack.com/help/articles/212924728-Download-Slack-for-Linux--beta-
    #install_from_any  slack 'https://slack.com/downloads/instructions/linux?build=deb' '-amd64\.deb'
    fp_install 'com.slack.Slack' flathub-main
}


# also avail in apt repo
install_rebar() {  # https://github.com/erlang/rebar3
    install_bin_from_git -N rebar3 erlang/rebar3 rebar3
}


install_treesitter() {  # https://github.com/tree-sitter/tree-sitter
    install_bin_from_git -N tree-sitter tree-sitter/tree-sitter linux-x64.gz
}


# note: clojure also available through asdf
install_clojure() {  # https://clojure.org/guides/install_clojure#_linux_instructions
    local name install_target ver f

    readonly name=clojure
    readonly install_target="$BASE_PROGS_DIR/clojure"
    readonly f="$TMP_DIR/clojure-linux-install-${RANDOM}.sh"

    ver="$(get_git_tag "https://github.com/$name/brew-install.git")" || return 1
    is_installed "$ver" "$name" && return 2

    report "installing $name dependencies..."
    install_block 'rlwrap' || { err 'failed to install deps. abort.'; return 1; }

    exe "curl -fsSL -A '$USER_AGENT' --max-time 10 --connect-timeout 3 'https://github.com/clojure/brew-install/releases/latest/download/linux-install.sh' -o '$f'" || return 1
    exe "chmod +x '$f'" || return 1

    exe "$f --prefix $install_target" || return 1
    add_manpath "$install_target/bin" "$install_target/share/man"

    add_to_dl_log  "$name" "$ver"
    return 0
}


# beautifully format Clojure and Clojurescript source code and s-expressions;
# basically pretty printing capabilities for both Clojure code and Clojure/EDN structures.
install_zprint() {  # https://github.com/kkinnear/zprint/blob/main/doc/getting/linux.md
    install_bin_from_git -N zprint  kkinnear/zprint 'zprintl-[-.0-9]+'
}


# Lisp Flavoured Erlang (LFE)
install_lfe() {  # https://github.com/lfe/lfe
    true
}


# clojure static analyzer/linter
# https://github.com/clj-kondo/clj-kondo
install_clj_kondo() {
    install_bin_from_git -N clj-kondo  clj-kondo/clj-kondo 'clj-kondo-.*-linux-amd64.zip'
}

# scala application & artifact manager
# provides us with cs command
install_coursier() {  # https://github.com/coursier/coursier
    install_bin_from_git -N cs  coursier/coursier  cs-x86_64-pc-linux.gz
}

# also avail in apt
# see also:
# - recoll: GUI full-text search program w/ xapian backend - https://www.recoll.org
#   - see also https://www.recoll.org//faqsandhowtos/MuttAndRecoll.html
install_ripgrep() {  # https://github.com/BurntSushi/ripgrep
    install_from_git BurntSushi/ripgrep _amd64.deb
}


# rga: ripgrep, but also search in PDFs, E-Books, Office documents, zip, tar.gz, etc.
install_rga() {  # https://github.com/phiresky/ripgrep-all#debian-based
    install_block 'pandoc poppler-utils ffmpeg' || return 1
    install_bin_from_git -N rga -n rga phiresky/ripgrep-all 'x86_64-unknown-linux-musl.tar.gz'
}


# replay git history; tags: git-replay, git replay, git-history, git history
# installation script @ https://raw.githubusercontent.com/unhappychoice/gitlogue/main/install.sh
install_gitlogue() {  # https://github.com/unhappychoice/gitlogue/blob/main/docs/installation.md
    install_bin_from_git -N gitlogue unhappychoice/gitlogue 'x86_64-unknown-linux-gnu.tar.gz'
}


# per-process network monitor, akin to nethogs
install_rustnet() {  # https://github.com/domcyrus/rustnet
    install_bin_from_git -N rustnet domcyrus/rustnet 'x86_64-unknown-linux-gnu.tar.gz' || return  # https://github.com/domcyrus/rustnet/blob/main/INSTALL.md#static-binary-portable---any-linux-distribution
    # Grant capabilities (modern kernel 5.8+):
    exe "sudo setcap 'cap_net_raw,cap_bpf,cap_perfmon+eip' /usr/local/bin/rustnet"

    # OR install as deb:
    #install_bin_from_git domcyrus/rustnet  Rustnet_LinuxDEB_amd64.deb  # https://github.com/domcyrus/rustnet/blob/main/INSTALL.md#debianubuntu-deb-packages
}


# headless firefox in a terminal
install_browsh() {  # https://github.com/browsh-org/browsh
    install_from_git browsh-org/browsh _linux_amd64.deb
}


install_saml2aws() {  # https://github.com/Versent/saml2aws
    install_bin_from_git -N saml2aws Versent/saml2aws 'saml2aws_[0-9.]+_linux_amd64.tar.gz'
}

# kubernetes aws-iam-authenticator (k8s)
# tag: aws, k8s, kubernetes, auth
                          # https://docs.aws.amazon.com/eks/latest/userguide/install-aws-iam-authenticator.html
install_aia() {  # https://github.com/kubernetes-sigs/aws-iam-authenticator
    install_bin_from_git -N aws-iam-authenticator kubernetes-sigs/aws-iam-authenticator _linux_amd64
}

# kubernetes configuration customizer
# tag: aws, k8s, kubernetes, kubernetes-config, k8s-config
#
# alternatively use the curl-install hack from https://kubectl.docs.kubernetes.io/installation/kustomize/binaries/
install_kustomize() {  # https://github.com/kubernetes-sigs/kustomize
    install_bin_from_git -N kustomize kubernetes-sigs/kustomize _linux_amd64.tar.gz
}


# IDE for Kubernetes/k8s
install_freelens() {  # https://github.com/freelensapp/freelens
    #install_bin_from_git -N freelens freelensapp/freelens '-linux-amd64.AppImage'
    #install_from_git  freelensapp/freelens '-linux-amd64.deb'
    fp_install 'app.freelens.Freelens'
}

# kubernetes (k8s) cli management
# tag: aws, k8s, kubernetes
install_k9s() {  # https://github.com/derailed/k9s
    install_bin_from_git -N k9s derailed/k9s  _Linux_amd64.tar.gz
}

# krew (kubectl plugins package manager)
# tag: aws, k8s, kubernetes, kubectl
# installation instructions: https://krew.sigs.k8s.io/docs/user-guide/setup/install/
install_krew() {  # https://github.com/kubernetes-sigs/krew
    local dir
    dir="$(fetch_extract_tarball_from_git  kubernetes-sigs/krew 'linux_amd64.tar.gz')" || return 1
    exe "$dir/krew-linux_amd64  install krew" || return 1
    dl_log_commit "$dir"
    #"$KREW" update || err "[krew update] failed w/ [$?]"
}

# kubernetes (k8s) config/resource sanitizer
#   "Popeye scans your Kubernetes clusters and reports potential resource issues."
#
# tag: aws, k8s, kubernetes
install_popeye() {  # https://github.com/derailed/popeye
    install_bin_from_git -N popeye derailed/popeye  _linux_amd64.tar.gz
}

# kubernetes cluster analyzer for better comprehension (introspective tooling, cluster
# navigation, object management)
# tag: aws, k8s, kubernetes
#
# see also https://github.com/spekt8/spekt8 - visualize your Kubernetes cluster in real time
#
# TODO: octant development halted, it's deprecated; use k9s, freelens & friends instead
install_octant() {  # https://github.com/vmware-tanzu/octant
    install_from_git  vmware-tanzu/octant  _Linux-64bit.deb
}

# kubernetes (k8s) operations - Production Grade K8s Installation, Upgrades, and Management
# tag: aws, k8s, kubernetes
# see also: kubebox,k9s,https://github.com/hjacobs/kube-ops-view
#
# for usecase, see https://medium.com/bench-engineering/deploying-kubernetes-clusters-with-kops-and-terraform-832b89250e8e
install_kops() {  # https://github.com/kubernetes/kops/
    install_bin_from_git -N kops kubernetes/kops  kops-linux-amd64
}

# kubectl:  https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/#install-kubectl-binary-with-curl-on-linux
install_kubectl() {
    install_from_url  kubectl  "https://dl.k8s.io/release/$(curl "${CURL_COMMON[@]}" https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"

    # shell completion: https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/#bash
    cmd_avail kubectl && exe "kubectl completion bash | tee $BASH_COMPLETIONS/kubectl.bash > /dev/null"
}

# kubectx - kubernetes contex swithcher
# tag: aws, k8s, kubernetes
#
# TODO: consider replacing installation by using krew? note that likely won't install shell completion though;
# TODO: consider replacing kubectx w/ television
#
# NOTE: avail as apt pkg: `sudo apt install kubectx`
install_kubectx() {  # https://github.com/ahmetb/kubectx
    install_bin_from_git -N kubectx ahmetb/kubectx  'kubectx_.*_linux_x86_64.tar.gz'
    install_bin_from_git -N kubens  ahmetb/kubectx  'kubens_.*_linux_x86_64.tar.gz'

    # kubectx/kubens completion scripts:
    clone_or_pull_repo "ahmetb/kubectx" "$BASE_PROGS_DIR" || return 1

    #local COMPDIR=$(pkg-config --variable=completionsdir bash-completion)
    #[[ -d "$COMPDIR" ]] || { err "[$COMPDIR] not a dir, cannot install kube{ctx,ns} shell completion"; return 1; }
    #create_link -s "${BASE_PROGS_DIR}/kubectx/completion/kubens.bash" "$COMPDIR/kubens"
    #create_link -s "${BASE_PROGS_DIR}/kubectx/completion/kubectx.bash" "$COMPDIR/kubectx"

    create_link "$BASE_PROGS_DIR/kubectx/completion/kubens.bash" "$BASH_COMPLETIONS/kubens.bash"
    create_link "$BASE_PROGS_DIR/kubectx/completion/kubectx.bash" "$BASH_COMPLETIONS/kubectx.bash"
    create_link -s "$BASE_PROGS_DIR/kubectx/completion/_kubens.zsh" "$ZSH_COMPLETIONS/_kubens"
    create_link -s "$BASE_PROGS_DIR/kubectx/completion/_kubectx.zsh" "$ZSH_COMPLETIONS/_kubectx"
}

# kube-ps1 - kubernets shell prompt
# tag: aws, k8s, kubernetes
install_kube_ps1() {  # https://github.com/jonmosco/kube-ps1
    clone_or_pull_repo "jonmosco/kube-ps1" "$BASE_PROGS_DIR"
    # note there's corresponding entry in ~/.bashrc
}

# tool for managing secrets (SOPS: Secrets OPerationS)
# tag: aws
# note also installable via mise
install_sops() {  # https://github.com/getsops/sops
    install_from_git  getsops/sops _amd64.deb
}


# another GUI client for grpc: https://github.com/getezy/ezy
install_grpcui() {  # https://github.com/fullstorydev/grpcui
    install_bin_from_git -N grpcui fullstorydev/grpcui '_linux_x86_64.tar.gz'
}

# if build fails, you might be able to salvage something by doing:
#   sed -i 's/-Werror//g' Makefile
install_grpc_cli() {  # https://github.com/grpc/grpc/blob/master/doc/command_line_tool.md
    local repo ver tmpdir f

    readonly repo='https://github.com/grpc/grpc'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" grpc-cli && return 2

    tmpdir="$(mkt 'grpc-cli-tempdir')" || return 1
    # note no pushd, so a failed step doesn't leave us in a different dir:
    exe "git clone '$repo' '$tmpdir/grpc'" || return 1
    exe "git -C '$tmpdir/grpc' submodule update --init" || return 1
    exe "cmake -S '$tmpdir/grpc' -B '$tmpdir/grpc/cmake/build' -DgRPC_BUILD_TESTS=ON -DCMAKE_CXX_STANDARD=17" || return 1
    exe "make -C '$tmpdir/grpc/cmake/build' -j8 grpc_cli" || return 1

    #install_block 'libgflags-dev' || return 1
    f="$(find "$tmpdir/grpc/cmake/build" -mindepth 1 -type f -name 'grpc_cli')"
    is_f "$f" || return 1
    exe "mv -- '$f' '$HOME/bin/'" || return 1

    add_to_dl_log "grpc-cli" "$ver"
    exe "rm -rf -- '$tmpdir'"
}


install_buku_related() {
    true  # TODO
    # https://gitlab.com/lbcnz/buku-rofi
    # https://github.com/AndreiUlmeyda/oil
}


# db/database visualisation tool (for mysql/mariadb)
# remember intellij idea also has a built-in db tool!
#
# https://github.com/dbeaver/dbeaver/wiki/Installation#debian-package
install_dbeaver() {  # https://dbeaver.io/download/
    #install_from_url  dbeaver 'https://dbeaver.io/files/dbeaver-ce_latest_amd64.deb'
    #install_from_git  dbeaver/dbeaver '_amd64.deb'

    # alternatively, unrar the tarball:
    install_from_git -D -d "$BASE_PROGS_DIR" -N dbeaver  dbeaver/dbeaver 'linux.gtk.x86_64-nojdk.tar.gz' || return
    create_link "$BASE_PROGS_DIR/dbeaver/dbeaver" "$HOME/bin/dbeaver"
}


# minimal CLI tool for managing and executing SQL queries across multiple databases
# features: https://github.com/eduardofuncao/squix#highlights
install_squix() {  # https://github.com/eduardofuncao/squix
    install_bin_from_git -N squix eduardofuncao/squix 'squix-linux-amd64'
}


# https://www.gitkraken.com/download
# see also:
# - https://flathub.org/en/apps/io.github.pol_rivero.github-desktop-plus
# - https://github.com/Murmele/Gittyup
#   - looks like OSS kraken alternative
install_gitkraken() {
    # deb url    :  https://api.gitkraken.dev/releases/production/linux/x64/active/gitkraken-amd64.deb
    # tarball url:  https://api.gitkraken.dev/releases/production/linux/x64/active/gitkraken-amd64.tar.gz
    install_from_url  gitkraken 'https://release.gitkraken.com/linux/gitkraken-amd64.deb'
}


# perforce git mergetool, alternative to meld;
#
# TODO: does not work in '25 - requires registration and whatnot.
# alternatives:
# - beyond compare (lincence fee but recommended): https://www.scootersoftware.com/shop
# - diffmerge: https://www.sourcegear.com/diffmerge/
# - kdiff3
install_p4merge() {  # https://www.perforce.com/downloads/visual-merge-tool
    local ver loc

    ver="$(curl "${CURL_COMMON[@]}" --retry 1 -X POST -d 'family=722&form_id=pfs_inline_download_10_1_1&_triggering_element_name=family' \
        'https://www.perforce.com/downloads/visual-merge-tool?ajax_form=1&_wrapper_format=drupal_ajax' \
        | jq 'last.data' | grep -Po 'selected=\\"selected\\">\d{2}\K\d{2}\.\d(?=/)')"

    [[ -z "$ver" ]] && { err "couldn't resolve p4merge version"; return 1; }
    loc="https://www.perforce.com/downloads/perforce/r${ver}/bin.linux26x86_64/p4v.tgz"
    install_from_url -D -d "$BASE_PROGS_DIR" p4merge "$loc" || return 1
    create_link "${BASE_PROGS_DIR}/p4merge/bin/p4merge" "$HOME/bin/"
}


# steam-installer
install_steam() {  # https://store.steampowered.com/about/
    # either from deb fetched directly from steam...
    #install_from_url  steam 'https://cdn.akamai.steamstatic.com/client/installer/steam.deb'

    # ...or from apt repos:  # as per https://wiki.debian.org/Steam#Installing_Steam
    exe 'sudo dpkg --add-architecture i386'
    exe 'sudo apt-get update'
    install_block -f  steam-installer
}


install_chrome() {  # https://www.google.com/chrome/?platform=linux
    install_from_url  chrome 'https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb'
}


# alternatives:
# - https://github.com/joeferner/redis-commander#with-docker-compose
# - https://github.com/patrikx3/redis-ui
#   - can run as docker or flatpak (fp needs to be pulled from gh)
install_redis_desktop_manager() {  # https://github.com/qishibo/AnotherRedisDesktopManager
    install_bin_from_git -N redis-desktop-manager  qishibo/AnotherRedisDesktopManager 'x86_64.AppImage'
}


# other noting alternatives:
#   https://github.com/pbek/QOwnNotes  (also c++, qt-based like vnotes)
#   https://github.com/laurent22/joplin/ (still actively developed as of '25)
#   https://github.com/notable/notable/ (dead? last commit early '23)
#   https://github.com/BoostIO/BoostNote-App (last commit '22)
#   https://github.com/zadam/trilium  (also hostable as a server)
#   https://github.com/zk-org/zk  plain-text CLI too to maintain a plain text Zettelkasten or personal wiki.
#   https://github.com/TiddlyWiki/TiddlyWiki5
#   https://github.com/jakewvincent/mkdnflow.nvim - navigate markdown wikis
#   https://github.com/lervag/wiki.vim
#   # obsidian
install_vnote() {  # https://github.com/vnotex/vnote/releases
    install_bin_from_git -N vnote -n '*.AppImage' vnotex/vnote 'linux-x64.AppImage.zip'
}


# note there's this for vim: https://github.com/epwalsh/obsidian.nvim
install_obsidian() {  # https://github.com/obsidianmd/obsidian-releases/releases
    #install_from_git  obsidianmd/obsidian-releases '_amd64.deb'
    install_bin_from_git -N Obsidian obsidianmd/obsidian-releases '-[0-9.]{6,}AppImage'  # make sure to dodge the arm64 appimage
}


# https://www.postman.com/downloads/canary/
#
# note also avail as non-verified flatpak: https://flathub.org/en/apps/com.getpostman.Postman
install_postman() {  # https://learning.postman.com/docs/getting-started/installation/installation-and-updates/#install-postman-on-linux
    local target dsk

    install_from_url -D -d "$BASE_PROGS_DIR" Postman "https://dl.pstmn.io/download/channel/canary/linux_64" || return 1
    target="$BASE_PROGS_DIR/Postman"

    # install .desktop:
    dsk="$HOME/.local/share/applications"  # i.e. $XDG_DATA_HOME/applications
    is_d -m 'cannot install postman .desktop entry' "$dsk" || return 1
    echo "[Desktop Entry]
Encoding=UTF-8
Name=PostmanCanary
Exec=$target/PostmanCanary %U
Icon=$target/app/resources/app/assets/icon.png
Terminal=false
Type=Application
Categories=Development;
" >| "$dsk/PostmanCanary.desktop" || { err "unable to create Postman .desktop in [$dsk]"; return 1; }
}


# https://github.com/usebruno/bruno
#
# alternatives: list of alts @ https://github.com/stepci/awesome-api-clients
# - httpie that apparently now has a GUI as well!
# - yaak: https://github.com/mountain-loop/yaak
# - hoppscotch: https://hoppscotch.io/ (note it's possible to self-host as well)
# - firecamp: https://github.com/firecamp-dev/firecamp
# - https://kreya.app/ - note it's _not_ FOSS; note it's also not using electron, but 'native webview of the OS': read @ https://kreya.app/blog/how-we-built-kreya/ - note it also does grpc
# - https://github.com/manatlan/reqman - without GUI
# - ain https://github.com/jonaslu/ain - similar to reqman i think
# Other noteworthy mentions/related:
# - for automated testing see https://github.com/stepci/stepci
install_bruno() {
    err 'do not call, using flatpak atm'; return
    install_bin_from_git -N bruno usebruno/bruno  _x86_64_linux.AppImage
    # or deb:
    #install_from_git  usebruno/bruno '_amd64_linux.deb'
}


install_alacritty() {
    local dir

    # first install deps: (https://github.com/alacritty/alacritty/blob/master/INSTALL.md#debianubuntu)
    report "installing alacritty build dependencies..."
    install_block 'cmake g++ pkg-config libfontconfig1-dev libxcb-xfixes0-dev libxkbcommon-dev python3' || return 1

    # quick, binary-only installation...:
    #exe 'cargo install alacritty'
    #return

    # ...or follow the full build logic if you want to install extras like manpages:
    dir="$(fetch_extract_tarball_from_git alacritty/alacritty 'v\\d+\\.\\d+.*\\.tar\\.gz')" || return 1

    exe "pushd '$dir'" || return 1

    # build: https://github.com/alacritty/alacritty/blob/master/INSTALL.md#building
    # Force support for only X11:  (TODO: x11)
    exe 'cargo build --release --no-default-features --features=x11' || { popd; return 1; }  # should produce binary at target/release/alacritty

    # post-build setup: https://github.com/alacritty/alacritty/blob/master/INSTALL.md#post-build
    if ! infocmp alacritty; then
        exe 'sudo tic -xe alacritty,alacritty-direct extra/alacritty.info' || err
    fi

    # install man-pages:
    ensure_d -s /usr/local/share/man/man1 /usr/local/share/man/man5 /usr/local/share/man/man7 || { popd; return 1; }
    exe 'scdoc < extra/man/alacritty.1.scd | gzip -c | sudo tee /usr/local/share/man/man1/alacritty.1.gz > /dev/null' || err
    exe 'scdoc < extra/man/alacritty-msg.1.scd | gzip -c | sudo tee /usr/local/share/man/man1/alacritty-msg.1.gz > /dev/null' || err
    exe 'scdoc < extra/man/alacritty.5.scd | gzip -c | sudo tee /usr/local/share/man/man5/alacritty.5.gz > /dev/null' || err
    exe 'scdoc < extra/man/alacritty-bindings.5.scd | gzip -c | sudo tee /usr/local/share/man/man5/alacritty-bindings.5.gz > /dev/null' || err
    exe 'scdoc < extra/man/alacritty-escapes.7.scd | gzip -c | sudo tee /usr/local/share/man/man7/alacritty-escapes.7.gz > /dev/null' || err

    # install shell completion:
    exe "cp extra/completions/alacritty.bash $BASH_COMPLETIONS/alacritty.bash" || err
    exe "sudo cp extra/completions/_alacritty $ZSH_COMPLETIONS/" || err

    exe 'sudo mv -- target/release/alacritty  /usr/local/bin/' || err
    exe 'sudo install -m644 -CT extra/logo/alacritty-term.svg /usr/share/pixmaps/Alacritty.svg' || { popd; return 1; }
    exe 'sudo desktop-file-install extra/linux/Alacritty.desktop' || err
    #exe 'sudo update-desktop-database'  # TODO: unsure we need this or not

    # cleanup:
    exe 'popd'
    dl_log_commit "$dir"
    exe "sudo rm -rf -- '$dir'"
    return 0
}


# https://wezterm.org/install/linux.html
#
# other terms to consider:
#  - kitty
#  - foot (wayland only)
#  - wave (warp foss alternative): https://github.com/wavetermdev/waveterm
# avail as flatpak but not recommended: https://flathub.org/apps/org.wezfurlong.wezterm
# for configuration, see:
# - https://github.com/sravioli/wezterm
install_wezterm() {
    install_block  'wezterm'
}


# available also in apt
#
# alternatives:
# - https://github.com/ddworken/hishtory
# - https://github.com/cantino/mcfly
install_atuin() {  # https://github.com/atuinsh/atuin
    install_bin_from_git -N atuin atuinsh/atuin 'atuin-x86_64-unknown-linux-gnu.tar.gz'
    # TODO: also consider runbook/documentation combo atuin-desktop:
    #install_from_git atuinsh/desktop '_amd64.deb'
}



# log file navigator
install_lnav() {  # https://github.com/tstack/lnav
    install_bin_from_git -N lnav tstack/lnav 'linux-musl-x86_64.zip'
}


# TODO last commit '20 - deprecated?
install_slack_term() {  # https://github.com/jpbruinsslot/slack-term
    install_bin_from_git -N slack-term jpbruinsslot/slack-term  slack-term-linux-amd64
}


# potentially useful tutorial: http://www.futurile.net/2020/11/30/weechat-for-slack/
#
# follow instruction at https://github.com/wee-slack/wee-slack#get-a-session-token
install_weeslack() {  # https://github.com/wee-slack/wee-slack
    local d
    d="$HOME/.local/share/weechat/python"  # i.e. $XDG_DATA_HOME/weechat/python
    install_block 'weechat-python python3-websocket' || return 1

    ensure_d "$d/autoload" || return 1
    #exe "pushd $d" || return 1

    #exe 'curl -O https://raw.githubusercontent.com/wee-slack/wee-slack/master/wee_slack.py' || { popd; return 1; }
    install_from_url -A -d "$d" wee_slack.py  'https://raw.githubusercontent.com/wee-slack/wee-slack/master/wee_slack.py'
    #exe 'ln -s ../wee_slack.py autoload'
    create_link "$d/wee_slack.py" "$d/autoload/"  # in order to start wee-slack automatically when weechat starts

    #exe 'popd' || return 1
}


# https://github.com/poljar/weechat-matrix#other-platforms ignore step 3, instead follow the next link...:
# https://github.com/poljar/weechat-matrix#run-from-git-directly
#
# superseded by https://github.com/poljar/weechat-matrix-rs
install_weechat_matrix() {  # https://github.com/poljar/weechat-matrix
    local d deps
    d="$HOME/.local/share/weechat/python"  # i.e. $XDG_DATA_HOME/weechat/python
    deps="${BASE_PROGS_DIR}/weechat-matrix"

    install_block 'libolm-dev' || return 1
    ensure_d "$d/autoload" || return 1

    clone_or_pull_repo "poljar/weechat-matrix" "$deps/"

    exe "pip3 install --user -r $deps/requirements.txt"
    create_link "$deps/main.py" "$d/matrix.py"
    create_link "$deps/matrix" "$d/"
    create_link "$d/matrix.py" "$d/autoload/"
}


install_weechat_matrix_rs() {  # https://github.com/poljar/weechat-matrix-rs
    true  # as of '25 project is still in active dev, gotta wait...
}


# go-based matrix client
# alternatives:
# - nheko
# - https://github.com/ulyssa/iamb
# TODO: as of '26 needs reviewing, as they're moving to new framework altogether,
#       splitting backend & frontends
install_gomuks() {  # https://github.com/gomuks/gomuks
    #install_from_git gomuks/gomuks _amd64.deb
    install_bin_from_git -N gomuks gomuks/gomuks  gomuks-linux-amd64
}


# IRC to other chat networks gateway - https://www.bitlbee.org
# wiki: https://wiki.bitlbee.org/
# - https://wiki.archlinux.org/title/Bitlbee
install_bitlbee() {  # https://github.com/bitlbee/bitlbee

    # slack support: https://github.com/dylex/slack-libpurple
    # from https://github.com/dylex/slack-libpurple#linuxmacos
    _install_slack_support() {
        local name tmpdir repo ver

        readonly name=slack-libpurple
        readonly repo="https://github.com/dylex/slack-libpurple.git"

        ver="$(get_git_sha "$repo")" || return 1
        is_installed "$ver" "$name" && return 2

        tmpdir="$(_clone_tmp -b "$name" "$repo")" || return 1

        report "building $name..."

        # old checkinstall way: {
        #report "installing $name build dependencies..."
        #install_block 'libpurple-dev' || { err 'failed to install build deps. abort.'; return 1; }

        #exe "pushd $tmpdir" || return 1
        #exe "make" || { err; popd; return 1; }
        # note this project also supports  $ make install-user
        #create_deb_install_and_store  "$name" || { popd; return 1; }
        #exe 'popd'
        # } new sbuild: {
        # note as of '25 this fails w/ [dpkg-source: error: can't build with source format '3.0 (quilt)']
        # as included debian/source/format defines that format; removing the file fixed the issue.
        #exe 'dpkg-buildpackage -b'  # fyi this instead of build_deb() also works
        build_deb -C "$tmpdir"  "$name" libpurple-dev || { err "build_deb() for $name failed"; return 1; }
        install_debs "$tmpdir"/purple-slack_*.deb || { err "installing $name failed"; return 1; }
        # }

        # put package on hold so they don't get overridden by apt-upgrade:
        exe "sudo apt-mark hold  purple-slack"  # note it's the deb's package name, not $name
        exe "sudo rm -rf -- $tmpdir"
        add_to_dl_log  "$name" "$ver"

        return 0
    }

    # discord support (installed via 'purple-discord' pkg (https://github.com/EionRobb/purple-discord))
    # purple-discord package is in the main list

    # signal support
    # https://github.com/hoehermann/purple-presage  # very much WIP as of '25
    install_block 'qrencode'

    # slack:
    _install_slack_support
}


# orchestration tool that allows Infrastructure as Code written in OpenTofu/Terraform to scale
install_terragrunt() {  # https://github.com/gruntwork-io/terragrunt
    install_bin_from_git -N terragrunt gruntwork-io/terragrunt  terragrunt_linux_amd64
}


install_eclipse_mem_analyzer() {
    local target loc page dl_url dir mirror ver

    target="$BASE_PROGS_DIR/mat"
    loc='https://eclipse.dev/mat/download'
    mirror=1208  # 1208 = france, 1301,1190,1045 = germany, 1099 = czech, 1285|1186 = NL

    page="$(wget "$loc" -q --user-agent="$USER_AGENT" -O -)" || { err "wgetting [$loc] failed with $?"; return 1; }
    loc="$(grep -Po '.*a href="\K.*/\d+\.\d+\.\d+.*linux.gtk.x86_64.zip(?=")' <<< "$page")" || { err "parsing download link from [$loc] content failed"; return 1; }
    is_valid_url "$loc" || { err "[$loc] is not a valid link"; return 1; }

    readonly ver="$loc"
    is_installed "$ver" eclipse-mem-analyzer && return 2

    loc+="&mirror_id=$mirror"
    # now need to parse link again from the download page...
    page="$(wget "$loc" -q --user-agent="$USER_AGENT" -O -)" || { err "wgetting [$loc] failed with $?"; return 1; }
    dl_url="$(grep -Poi 'If the download doesn.t start.*a href="\K.*(?=")' <<< "$page")" || { err "parsing final download link from [$loc] content failed"; return 1; }
    is_valid_url "$dl_url" || { err "[$dl_url] is not a valid download link"; return 1; }

    dir="$(extract_tarball -D "$dl_url")" || return 1
    exe "rm -rf -- '$target'" || return 1  # rm previous installation
    exe "mv -- '$dir' '$target'" || return 1
    create_link "$target/MemoryAnalyzer" "$HOME/bin/MemoryAnalyzer"

    add_to_dl_log  eclipse-mem-analyzer "$ver"
}


# lightweight profiling, both for dev & production. see https://visualvm.github.io/
install_visualvm() {  # https://github.com/oracle/visualvm
    install_from_git -D -d "$BASE_PROGS_DIR" -N visualvm  oracle/visualvm 'visualvm_[-0-9.]+\\.zip' || return
    create_link "$BASE_PROGS_DIR/visualvm/bin/visualvm" "$HOME/bin/visualvm"
}


# https://minikube.sigs.k8s.io/docs/reference/drivers/none/
_setup_minikube() {  # TODO: unfinished
    true
    #exe 'sudo minikube config set vm-driver none'  # make 'none' the default driver:
    #exe 'minikube config set memory 4096'  # set default allocated memory (default is 2g i believe, see https://minikube.sigs.k8s.io/docs/start/linux/)
}


# https://github.com/kubernetes/minikube
# - alternatives:
#  - [podman kube play] takes k8s yml mainfest and runs it on podman w/o needing k8s; merely k8s emulation, but good for local testing
install_minikube() {  # https://minikube.sigs.k8s.io/docs/start/
    # from github releases...:
    #install_from_git  kubernetes/minikube  'minikube_[-0-9.]+.*_amd64.deb'
    install_bin_from_git -N minikube kubernetes/minikube  'minikube-linux-amd64'

    # ...or from k8s page:  (https://minikube.sigs.k8s.io/docs/start/):
    #install_from_url  minikube  "https://storage.googleapis.com/minikube/releases/latest/minikube_latest_amd64.deb"

    cmd_avail minikube && _setup_minikube
}


# found as apt fd-find package, but executable is named fdfind not fd!
install_fd() {  # https://github.com/sharkdp/fd
    #install_from_git sharkdp/fd 'fd_[-0-9.]+_amd64.deb'
    install_bin_from_git -N fd sharkdp/fd  'x86_64-unknown-linux-gnu.tar.gz'
}


# json diff
install_jd() {  # https://github.com/josephburnett/jd
    install_bin_from_git -N jd josephburnett/jd  amd64-linux
}


# see also https://github.com/eth-p/bat-extras#installation
# TODO: look into bat extras (like manpages)
install_bat() {  # https://github.com/sharkdp/bat
    #install_from_git sharkdp/bat 'bat_[-0-9.]+_amd64.deb'
    install_bin_from_git -N bat sharkdp/bat 'x86_64-unknown-linux-gnu.tar.gz'
}


# TUI to organize your time: Pomodoro, Countdown, Timer, Event
install_timr() {  # https://github.com/sectore/timr-tui
    install_bin_from_git -N timr sectore/timr-tui 'timr-tui-[0-9.]+-linux_x86_64.tar.gz'
}


# CLI search and replace
install_sad() {  # https://github.com/ms-jpq/sad
    #install_from_git ms-jpq/sad 'x86_64-unknown-linux-gnu.deb'
    install_bin_from_git -N sad ms-jpq/sad 'x86_64-unknown-linux-gnu.zip'
}


# terminal image viewer
install_viu() {  # https://github.com/atanunq/viu
    install_bin_from_git -N viu atanunq/viu 'x86_64-unknown-linux-musl'
}


# render markdown in CLI
install_glow() { # https://github.com/charmbracelet/glow
    #install_from_git  charmbracelet/glow '_amd64.deb'
    install_bin_from_git -N glow charmbracelet/glow '_Linux_x86_64.tar.gz'
}


install_btop() {  # https://github.com/aristocratos/btop
    install_bin_from_git -N btop aristocratos/btop  'btop-x86_64-unknown-linux-musl.tar.gz'
}


# currently not in use, installing via pipx instead
# plugin installation documentation: https://github.com/yt-dlp/yt-dlp#installing-plugins
#
# ytdl plugins to consider:
# - https://github.com/pukkandan/yt-dlp-YTAgeGateBypass
# - https://github.com/bindestriche/srt_fix
install_ytdl() {  # https://github.com/yt-dlp/yt-dlp
    local plugs_d="$XDG_CONFIG_HOME/yt-dlp/plugins"

    # note for runtime make sure to also start the docker container, per https://github.com/Brainicism/bgutil-ytdlp-pot-provider#a-http-server-option :
    # > docker run --name bgutil-provider -d --init brainicism/bgutil-ytdlp-pot-provider
    #
    # note as long as you're exposing the port 4416 on host side (default),
    # then the plugin should work without further config
    #
    # usage: https://github.com/Brainicism/bgutil-ytdlp-pot-provider#usage
    _install_pot_provider_plugin() {  # https://github.com/Brainicism/bgutil-ytdlp-pot-provider#installation
        local dir target
        dir="$(fetch_extract_tarball_from_git  Brainicism/bgutil-ytdlp-pot-provider 'bgutil-ytdlp-pot-provider.zip')" || return 1
        is_d -nm 'cannot install ytdl POT provider plugin' "$dir" || return 1

        target="$plugs_d/bgutil-ytdlp-pot-provider"
        exe "rm -rf -- '$target'" || return 1  # rm previous installation
        ensure_d "$target" || return 1
        exe "mv -- '$dir' '$target/'" || return 1
        dl_log_commit "$dir"
    }

    #install_bin_from_git -N ytdl yt-dlp/yt-dlp 'yt-dlp_linux'

    # yt-dlp-ejs from https://github.com/yt-dlp/ejs
    # installation/config @ https://github.com/yt-dlp/yt-dlp/wiki/EJS#option-1-install-the-yt-dlp-ejs-python-package
    py_install -e yt-dlp-ejs '"yt-dlp[default,curl-cffi]"'  # note curl-cffi is for impersonation, see https://github.com/yt-dlp/yt-dlp#impersonation

    # install plugins:
    _install_pot_provider_plugin
}


# note it requires some deps: https://fencesandbox.com/docs/quickstart#linux-dependencies
#
# useful examples:
# - fence -m --fence-log-file /tmp/fence.log -- claude
install_fence() {  # https://github.com/fencesandbox/fence
    install_bin_from_git -N fence fencesandbox/fence '_Linux_x86_64.tar.gz'
    (( $? == 1 )) && return 1  # 2 = already installed

    # verify no features we care about are unavail:
    if fence --linux-features | grep -v 'eBPF monitor' | grep unavailable > /dev/null; then  # no -q, as w/ pipefail early exit could SIGPIPE the writer
        err 'some fence features unavail, run [fence --linux-features]'
        return 1
    fi
}


# alterantives:
#  - https://github.com/block/goose
#  - https://github.com/cline/cline
#  - https://github.com/All-Hands-AI/OpenHands
#  - https://github.com/zed-industries/zed ?
#       - comes w/ its own editor
#  - claude code
#  - opencode
#  - pi
#  - not really alternative, but related: https://github.com/lidge-jun/opencodex - use any model with
#    claude/codex/opencode[wip] front-ends
#
# chat-based pair-programming. as opposed to plandex which has git-like CLI with various stateful commands.
# plandex itself is more stateful - it accumulates changes to its own git repo you
# have to explicitly 'apply' to your code.
#
# https://aider.chat/docs/install.html#install-with-pipx
#   - !! take note of supported py version !!
# post-install steps: https://aider.chat/docs/install/optional.html
#   - e.g. nvim plugin: https://github.com/joshuavial/aider.nvim [archived may '26]
# # alteratives/see also:
# - nvim's avante plugin
install_aider() {
    py_install aider-chat --python python3.12

    # install zsh completion:
    install_from_url -A -d "$ZSH_COMPLETIONS" -O root:root -P 644 \
        _aider 'https://raw.githubusercontent.com/hmgle/aider-zsh-complete/refs/heads/main/_aider'
}


# desktop GUI for aider
install_aider_desk() {  # https://github.com/magiksoft/aider-desk
    #install_from_git  magiksoft/aider-desk '_amd64.deb'
    install_bin_from_git -N aider-desk magiksoft/aider-desk '-x86_64.AppImage'
}


# note there's also a desktop app:  opencode-desktop-linux-amd64.deb
# - other GUI frontends to consider:
#   - OpenChamber
#   - zed
# - see other opencode-related projects:
#   - https://github.com/alberti42/Zsh-Opencode-Tab
#     - Turn a comment into a command by pressing TAB
# - alternatives:
#  - https://github.com/code-yeongyu/oh-my-openagent
#  - https://github.com/1jehuang/jcode - more ram-efficient
#  - https://github.com/earendil-works/pi - sounds like lighter weight than OC, prolly leading to token cost savings
#    - they have their own plugin/extension system: https://pi.dev/packages
#    - crazy extendible, e.g. see it's (arguably bloated) oh-my-pi extension
install_opencode() {  # https://github.com/anomalyco/opencode
    # alternatively install via mise: `mise use -g opencode`
    #install_bin_from_git -d "$XDG_DATA_HOME/bubblebox/common/sandbox-bin" -N opencode anomalyco/opencode 'opencode-linux-x64.tar.gz'
    install_bin_from_git -d "$BB_OLAY_ROOT/home/.local/bin/_ol_upper" -N opencode anomalyco/opencode 'opencode-linux-x64.tar.gz'
}


# java LSP implementation; required by claude's java plugin
#
# Note: if we're using Serena, we likely don't have to install most of the
#       per-lang LSP-s ourselves -- Serena takes care of it
install_jdtls() {  # https://github.com/eclipse-jdtls/eclipse.jdt.ls#installation
    local url

    # we want GUI version, not console:
    url="$(resolve_dl_urls -S 'https://download.eclipse.org/jdtls/milestones/' '/jdtls/milestones/\d+\.\d+\.\d+')" || return 1
    url="$(resolve_dl_urls "$url" 'jdt-language-server-.*.tar.gz')" || return 1

    install_from_url -O root:root -Dd /opt jdt-language-server "$url" || return 1
    create_link '/opt/jdt-language-server/bin/jdtls' "$HOME/bin/jdtls"
}


# list of alternatives:
# - https://github.com/1broseidon/cymbal
# - https://github.com/oraios/serena
#   - follow https://github.com/oraios/serena#quick-start
# - https://github.com/ktnyt/cclsp
#   - !discontinued! -- recommends claude plugins! https://github.com/ktnyt/cclsp/issues/40
# - https://github.com/nesaminua/claude-code-lsp-enforcement-kit
#   - doesn't provide LSP, but sets up hooks to use external LSP: https://github.com/nesaminua/claude-code-lsp-enforcement-kit#-works-with-any-lsp-mcp-server
#      - looks hardcoded and _heavily_ FE-dev-heavy
#   - note alternatively Serena has their own hooks: https://oraios.github.io/serena/02-usage/030_clients.html#claude-code
# - if serena (or other LSPs for that matter) are too heavy, consider https://github.com/ast-grep/ast-grep (w/ its https://github.com/ast-grep/ast-grep-mcp)
#   - not LSP, but... close and lighter
# - NOTE:
#   - per https://oraios.github.io/serena/02-usage/020_running.html#streamable-http-mode :
#     > Serena is a stateful MCP server, and only one coding project can be active
#     at a time. Therefore, starting a single Serena instance and connecting it to
#     multiple clients is only appropriate if all clients will be working on the same project.
#   - they have paid jetbrains plugin that supposedly offers way better perf: https://oraios.github.io/serena/02-usage/025_jetbrains_plugin.html
#   - see claude-specific setup @ https://oraios.github.io/serena/02-usage/030_clients.html#claude-code
#
# Test installation:
#   - $ bb -DM -j '{"include":["base-simple"],"mounts":{"{xdg_data}/claude":"ro-bind:{xdg_data}/bubblebox/common/claude/data","{xdg_state}/claude":"ro-bind:{xdg_data}/bubblebox/common/claude/state","~/.local/bin":"overlay-auto-tmp"}}' zsh
#   - $ uv python install 3.13
#   - $ uv tool install -p 3.13 --upgrade --no-config --exclude-newer P7D "serena-agent>=2"
#   - $ serena setup claude-code
install_agentic_lsp() {
    # NOTE: serena requires specific runtime to be avail; install it:
    exe 'bb -DM -i py-tools-sandbox -- uv python install 3.13'

    # NOTE: some of serena's dependencies require wheel building, hence --no-config (i.e. to opt out of our configured no-build config):
    exe 'bb -DM -i py-tools-sandbox -- uv tool install -p 3.13 --upgrade \
            --no-config --exclude-newer P7D "serena-agent>=2"' || return $?

    # `serena init` writes into $SERENA_HOME, so have to run it from the actual end-sandbox(es):
    exe 'bb -DM -i dev-work -- serena init' || return $?
    exe 'bb -DM -i dev-personal -- serena init' || return $?

    # TODO: verify hooks are set in $CLAUDE_CONFIG_DIR/settings.json
}


# https://github.com/colbymchenry/codegraph#user-content-3-initialize-projects
#
# manual setup: https://colbymchenry.github.io/codegraph/reference/integrations/#manual-setup
#
# few major setup bits:
# - claude.md (or in our case system prompt) instructions, we manage via cz
# - hook to remind usage -- potentially manual, unless settings.json was checked into dots
# - mcp addition in claude.json -- done in this function
#
# - to quickly compare required config changes against latest upstream, do
#   - $ bb -i base-simple,mise-tools zsh
#   - $ NPM_CONFIG_PREFIX=/tmp/cg npm i -g @colbymchenry/codegraph
#   - $ /tmp/cg/bin/codegraph install --yes
#   OR, even cleaner:
#   - $ bb -i base-simple zsh
#   - $ curl -fsSL https://raw.githubusercontent.com/colbymchenry/codegraph/main/install.sh | sh
#   - $ codegraph install --yes
#   - $ cat ~/.claude.json
#   - $ cat ~/.claude/settings.json
#   - $ cat ~/.claude/CLAUDE.md
install_codegraph() {
    exe 'bb -DM -i node-tools-sandbox -- npm i -g @colbymchenry/codegraph' || return 1
}


# few manual setup bits:
# - global CLAUDE.md instructions
#
# - to quickly compare required config changes against latest upstream, do
#   - $ bb -i base-simple zsh
#   - $ graymatter init --global
#   - $ graymatter hooks install --scope global  # maybe? dunno
#   - $ claude mcp add --scope user --transport stdio graymatter -- graymatter mcp serve  # maybe? dunno
#   - $ nvim ~/.claude/CLAUDE.md
#   - $ nvim ~/.config/opencode/AGENTS.md
#   - $ cat .mcp.json
install_graymatter() {
    install_bin_from_git -N graymatter angelnicolasc/graymatter '_linux_amd64.tar.gz' || return
}


# alternatives:
# - codex desktop (from openai)
# - claude desktop
# - jetbrains air
install_cursor() {
    install_from_any  cursor-ide 'https://cursor.com/download' '/linux-x64/cursor/[0-9.]+'
}


# alternatives:
# - codex desktop (from openai)
# - cursor
# - jetbrains air
#
# NOTE: to debug what the installer really installs under our homedir, do:
#   - $ bb -i base-simple  zsh
#   - <enter the installation cmd, e.g. `curl -fsSL https://claude.ai/install.sh | bash`>
#   - $ tree -a ~
# NOTE: also available as native pkg: https://code.claude.com/docs/en/setup#install-with-linux-package-managers
#
# TODO: for looping, see:
# - https://github.com/open-gsd/gsd-core
# - claude /loop
# - ralph (or even better -- https://ghuntley.com/loop/)
#   - another ralph implementation/flavor: https://github.com/frankbria/ralph-claude-code
#   - see also https://github.com/klaudworks/ralph-meets-rex
# - https://github.com/Chachamaru127/claude-code-harness
install_setup_claude() {  # https://code.claude.com/docs/en/terminal-guide#macos-and-linux
    local ver tmpdir json_conf

    # configure/add MCPs: {{{
    # note done before the install, so config changes get applied even if claude is up-to-date
    # `claude mcp add` command is annoying as it exits non-zero if mcp already
    # defined; also if some file is missing, it'll start interactive wizard;
    # that's why we edit raw json instead.
    _add_mcp_server() {
        local name="$1" conf="$2" json="$3" tmpfile="$TMP_DIR/.claude_setup-$RANDOM"
        #jq -e ".mcpServers.$name" "$conf" &>/dev/null && return  # alredy defined, bail
        jq -reM '""' <<< "$json" 2>/dev/null || { err "[$name] mcp definition not a valid json: [$json]"; return 1; }
        [[ -s "$conf" ]] || echo '{"mcpServers":{}}' > "$conf" || err "[$conf] init err"
        jq --arg name "$name" --argjson server "$json" \
           '.mcpServers[$name] = $server' "$conf" >| "$tmpfile" || { err ".claude jq err $?"; rm -f -- "$tmpfile"; return 1; }
        is_same_json "$tmpfile" "$conf" && rm -f -- "$tmpfile" || exe "mv -- '$tmpfile' '$conf'"
    }

    _config_for_profile() {
        local conf
        for conf; do
            #_add_mcp_server fff        "$conf" '{"type":"stdio","command":"fff-mcp","args":[]}'
            _add_mcp_server serena     "$conf" '{"type":"stdio","command":"mise","args":["exec","--","serena","start-mcp-server","--context=claude-code","--project-from-cwd"]}'  # see https://oraios.github.io/serena/02-usage/030_clients.html#claude-code
            _add_mcp_server codegraph  "$conf" '{"type":"stdio","command":"codegraph","args":["serve","--mcp","--no-telemetry"],"alwaysLoad":true}'  # https://colbymchenry.github.io/codegraph/reference/integrations/#manual-setup
            _add_mcp_server graymatter "$conf" '{"type":"stdio","command":"graymatter","args":["mcp","serve","--no-create"]}'  # from https://github.com/angelnicolasc/graymatter#global-install-all-projects
        done
    }

    # note if CLAUDE_CONFIG_DIR env var is _not_ set, then the mcp config is in
    # ~/.claude.json and not in ~/.claude/.claude.json
    _config_for_profile "$XDG_CONFIG_HOME/claude/work/.claude.json" "$XDG_CONFIG_HOME/claude/personal/.claude.json"

    # other MCPs to consider:
    # - Puppeteer MCP -- FE work
    unset _add_mcp_server _config_for_profile
    # }}} /mcp

    #install_from_url_shell  claude 'https://claude.ai/install.sh'

    # or, same but sandboxed:
    # note the url is from https://claude.ai/install.sh head: (+/latest somewhere else in script appended):
    ver="$(resolve_ver 'https://downloads.claude.ai/claude-code-releases/latest')" || return 1
    is_installed "$ver" claude && return 2

    tmpdir="$TMP_DIR/.install-claude-$RANDOM"
    #"~/.local/bin": "overlay-auto-create",  <- alternative to bind-create; but ~/.local/bin _ol_upper dir is already gitkept
    json_conf=$(cat <<EOF
{
  "include": ["base-simple"],
  "mounts": {
    "~/.local/bin":       "bind-create:$tmpdir",
    "{xdg_data}/claude":  "bind-create:{xdg_data}/bubblebox/common/claude/data",
    "{xdg_state}/claude": "bind-create:{xdg_data}/bubblebox/common/claude/state"
  }
}
EOF
)
    exe "bb -DM -j '$json_conf' sh -c 'curl -fsSL https://claude.ai/install.sh | bash'" || return 1
    # NOTE: we don't move to ~/.local/bin/ as we don't want it to be used outside of sandbox
    exe "mv -f -- '$tmpdir/claude' '$BB_OLAY_ROOT/home/.local/bin/_ol_upper/'" || return 1
    is_dir_empty "$tmpdir" || err "[$tmpdir] did not remain empty, but contains something unexpected!"  # sanity
    add_to_dl_log  claude "$ver"
}


# ~~A coding agent for open models like Kimi K3~~  execute commands on PC - i.e. natural language interface for computers
#
# TODO: looks like this project has gone through some heavy rework. sounds like it's
#       claude/opencode alternative, but supposed to work _with_ them?
#
# https://github.com/openinterpreter/openinterpreter
# https://docs.openinterpreter.com/getting-started/setup
#
# TODO: install fails
# TODO2: last pypi release was back in '24, think we shouldn't install via pipx!
#
# alternative:
# - https://github.com/gptme/gptme
install_open_interpreter() {
    py_install open-interpreter
}


# see also:
# - https://github.com/simonw/llm
# - https://github.com/charmbracelet/mods
# - https://github.com/TheR1D/shell_gpt
# - https://github.com/reugn/gemini-cli
install_aichat() {  # https://github.com/sigoden/aichat
    local shell="$BASE_PROGS_DIR/aichat-shell-scripts"  # note this path is also referenced in bash/zsh rc!

    install_bin_from_git -N aichat sigoden/aichat 'x86_64-unknown-linux-musl.tar.gz'

    # install shell completions:
    clone_repo_subdir  sigoden/aichat "scripts" "$shell/"  # trailing slash is important
    #exe "sudo cp -- '$shell/completions/aichat.zsh' $ZSH_COMPLETIONS/_aichat"
    create_link -s "$shell/completions/aichat.zsh" "$ZSH_COMPLETIONS/_aichat"
    create_link "$shell/completions/aichat.bash" "$BASH_COMPLETIONS/aichat.bash"

    # alternatively, if we didn't need also the integration components, we
    # could directly install the completion files:
    #install_from_url -A -d "$ZSH_COMPLETIONS" -O root:root -P 644 \
        #_aichat 'https://raw.githubusercontent.com/sigoden/aichat/refs/heads/main/scripts/completions/aichat.zsh'
    #install_from_url -A -d "$BASH_COMPLETIONS" aichat.bash \
        #'https://raw.githubusercontent.com/sigoden/aichat/refs/heads/main/scripts/completions/aichat.bash'
}


install_gemini_cli() {  # https://github.com/reugn/gemini-cli
    install_bin_from_git -N gemini reugn/gemini-cli '_linux_x86_64.tar.gz'
}


install_display_manager() {
    #install_lemurs_display_manager
    #install_ly_display_manager
    install_lightdm

    DISPLAY_MANAGER_INSTALLED=1

    # install our WM session definitions: {
    local x_sess_src x_sess_target i
    x_sess_src="$CZ_DOTFILES/config_files/display_manager/sessions/x11"
    x_sess_target='/usr/share/xsessions'
    if [[ -d "$x_sess_target" ]]; then
        is_d -nm "won't install any x11 sessions" "$x_sess_src"
        while IFS= read -r -d $'\0' i; do
            is_f -nq "$i" || continue
            _var_expand_install -sT "$i" "$x_sess_target/$(basename -- "$i")" || continue
        done < <(find "$x_sess_src" -name '*.desktop' -type f -print0)
    else
        report "[$x_sess_target] does not exist, not installing x11 sessions"
    fi
    # } /sessions
}


# install logic from https://github.com/coastalwhite/lemurs/blob/main/install.sh
#
# tags: display manager login manager
# TODO: as of '26 login fails, see https://github.com/coastalwhite/lemurs/issues/166
# alternatives:
# - https://codeberg.org/fairyglade/ly
install_lemurs_display_manager() {  # https://github.com/coastalwhite/lemurs
    local repo ver tmpdir

    repo='https://github.com/coastalwhite/lemurs'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" lemurs && return 2

    tmpdir="$(_clone_tmp lemurs "$repo")" || return 1
    report "building lemurs..."
    exe "cargo -Z unstable-options -C '$tmpdir' build --release" || return 1

    exe "sudo install -m755 -CT '$tmpdir/target/release/lemurs' '/usr/bin/lemurs'" || return 1
    ensure_d -s '/etc/lemurs/wms' '/etc/lemurs/wayland' || return 1

    exe "sudo install -m644 -CT '$tmpdir/extra/config.toml' '/etc/lemurs/config.toml'" || return 1
    exe "sudo install -m644 -CT '$tmpdir/extra/xsetup.sh' '/etc/lemurs/xsetup.sh'" || return 1
    exe "sudo install -m644 -CT '$tmpdir/extra/lemurs.pam' '/etc/pam.d/lemurs'" || return 1

    # Cache the current user:
    exe "printf 'xinitrc\n%s\n' '$USER' | sudo tee /var/cache/lemurs > /dev/null" || return 1
    exe -c 0,1 "sudo systemctl disable lightdm.service display-manager.service ly@tty2.service" || return 1  # allowed to fail w/ 1 if service doesn't exist

    exe "sudo install -m644 -CT '$tmpdir/extra/lemurs.service' '/usr/lib/systemd/system/lemurs.service'" || return 1
    exe "sudo systemctl enable lemurs.service"

    exe "sudo rm -rf -- '$tmpdir'"
    add_to_dl_log  lemurs "$ver"
}


# config file in /etc/ly/config.ini
# - interesting config keys: vi_default_mode, vi_mode, login_cmd, default_input, custom_sessions, clock, brightness_up_cmd, brightness_down_cmd, box_title
# see also:
# - https://wiki.debian.org/Xsession#User_configuration
install_ly_display_manager() {  # https://codeberg.org/fairyglade/ly
    local dir
    local -a deps

    dir="$(fetch_extract_tarball_from_git -CT fairyglade/ly)" || return 1
    deps=(
        libpam0g-dev
        libxcb-xkb-dev
        #xauth
        #xserver-xorg
        #brightnessctl
    )
    # either build_deb way # TODO: not working  {{{
    #build_deb -C "$dir" ly "${deps[@]}" || { err "build_deb() for ly failed"; return 1; }
    #exe "sudo dpkg -i $dir/ly_0.0.1-*.deb" || { err "installing ly failed"; return 1; }
    #exe 'sudo apt-mark hold  ly'
    #exe "sudo rm -rf -- '$dir'"
    # }}} ...or manual: {{{
    install_block "${deps[*]}"
    exe "pushd '$dir'" || return 1
    # as for why we pass via mise exec, see https://github.com/jdx/mise/discussions/8088
    exe 'mise x -- zig build' || { popd; return 1; }
    exe "mise x -- sudo env 'PATH=$PATH' zig build installnoconf -Dinit_system=systemd" || { popd; return 1; }  # PATH=$PATH as zig is avail as a shim; also see https://codeberg.org/fairyglade/ly/issues/921#issuecomment-10424028
    exe popd
    dl_log_commit "$dir"
    # }}}

    exe "sudo install -m644 -CT '$CZ_DOTFILES/config_files/display_manager/ly.ini' /etc/ly/config.ini" || { err "installing ly conf failed w/ $?"; return 1; }
    exe -c 0,1 "sudo systemctl disable lightdm.service display-manager.service lemurs.service" || return 1  # allowed to fail w/ 1 if service doesn't exist
    exe "sudo systemctl disable getty@tty2.service"
    exe "sudo systemctl enable ly@tty2.service"
}


# commands:
# - view effective config: lightdm --show-config
install_lightdm() {  # https://wiki.debian.org/LightDM
    local conf_dir='/etc/lightdm/lightdm.conf.d'

    install_block  lightdm || return 1
    ensure_d -s "$conf_dir" || return 1
    exe -c 0,1 "sudo systemctl disable display-manager.service lemurs.service ly@tty2.service" || return 1  # allowed to fail w/ 1 if service doesn't exist
    exe "sudo systemctl enable getty@tty2.service"  # to un-do ly's doing
    exe 'sudo dpkg-reconfigure lightdm'  # change the current default display manager
}

# rust replacement for ps
# also avail in apt
# read https://github.com/dalance/procs#usage
#
# examples:
# $ procs --watch --sortd cpu
# $ procs --tree
install_procs() {  # https://github.com/dalance/procs
    install_bin_from_git -N procs dalance/procs  'x86_64-linux.zip'
}


# portable process inspector for Linux, written in bash
# alternatives:
# - https://github.com/pranshuparmar/witr
#   - Why is this running? Trace any process, port, container, or file back to what started it - CLI + TUI
install_procinfo() {  # https://github.com/wenekar/procinfo
    install_from_url  procinfo 'https://raw.githubusercontent.com/wenekar/procinfo/refs/heads/main/procinfo.sh'
}


# modern ls replacement written in rust
# https://github.com/eza-community/eza/blob/main/INSTALL.md#debian-and-ubuntu
#
# alternatives:
# - https://github.com/lsd-rs/lsd
install_eza() {  # https://github.com/eza-community/eza
    install_bin_from_git -N eza eza-community/eza 'eza_x86_64-unknown-linux-gnu.tar.gz'
}


# launch via `gh dash`
install_gh_extensions() {
    is_pkg_installed gh || { err 'gh pkg not installed'; return 1; }

    # terminal UI for GitHub
    exe 'gh extension install dlvhdr/gh-dash'  # https://github.com/dlvhdr/gh-dash
}


# git worktree manager
# Worktrunk is a CLI for git worktree management, designed for running AI agents in parallel
# agent config: https://worktrunk.dev/claude-code/
#
# alternatives/related:
#  - workmux
#
# tags: ai-tooling
install_worktrunk() {  # https://github.com/max-sixty/worktrunk
    install_bin_from_git -n wt -N wt  max-sixty/worktrunk '-x86_64-unknown-linux-musl.tar.xz'
}


# FFF is a file search library/MCP, NOT a cli!
#
# note codex requires extra config: codex mcp add fff -- "$HOME/.local/bin/fff-mcp"
# For e.g. agent setup, see install script's print_setup_instructions()
#
# NOTE: mcp is likely configured globally at ~/.claude.json (we don't want to move this under ~/.config to apply to all claude accounts)
#   - this also means if you change the default install dir, you gotta update .claud.json!
# NOTE2: there should also be a note/instruction in CLAUDE.md to use fff for search, per fff docs;
# NOTE3: no longer installed nor registered as MCP by default (see install_devstuff()); it was rarely
#        used (44 calls vs 6k+ Bash ones over all sessions, all greps), as rg/serena/codegraph cover it
# - see also/alternatives:
#   - https://github.com/ast-grep/ast-grep-mcp
#     - not LSP, but... close and lighter
#
# tags: ai-tooling
install_fff() {  # https://github.com/dmtrKovalenko/fff#mcp-server
    # install script @ https://github.com/dmtrKovalenko/fff/blob/main/install-mcp.sh
    # - defines source release file in detect_platform() & get_latest_release_tag()
    # - its download_binary() saves into: "${INSTALL_DIR}/${BINARY_NAME}${ext}"
    install_bin_from_git -N fff-mcp  dmtrKovalenko/fff 'fff-mcp-x86_64-unknown-linux-musl' || return
    #MANUAL_STEPS+=('fff-mcp: config agents -- refer to print_setup_instructions() in https://github.com/dmtrKovalenko/fff/blob/main/install-mcp.sh')
}


# https://github.com/Dicklesworthstone/destructive_command_guard#installation
# https://github.com/Dicklesworthstone/destructive_command_guard#prebuilt-binaries
#
# https://github.com/Dicklesworthstone/destructive_command_guard#claude-code-configuration
# https://github.com/Dicklesworthstone/destructive_command_guard#enabled-by-default-no-config-file
#
# - to quickly compare required config changes against latest upstream, do
#   - $ bb -i base-simple zsh
#   - $ curl -fsSL "https://raw.githubusercontent.com/Dicklesworthstone/destructive_command_guard/main/install.sh?$(date +%s)" | bash
#   - $ nvim ~/.claude/settings.json
install_dcg() {  # https://github.com/Dicklesworthstone/destructive_command_guard
    install_bin_from_git -N dcg  Dicklesworthstone/destructive_command_guard '-x86_64-unknown-linux-musl.tar.xz'
}


# TODO: consider https://github.com/gitui-org/gitui  instead; seems to be faster?
install_lazygit() {  # https://github.com/jesseduffield/lazygit
    install_bin_from_git -N lazygit jesseduffield/lazygit '_linux_x86_64.tar.gz'
}


install_lazydocker() {  # https://github.com/jesseduffield/lazydocker
    install_bin_from_git -N lazydocker jesseduffield/lazydocker '_Linux_x86_64.tar.gz'
}


# docker image layer analyzer tool
install_dive() {  # https://github.com/wagoodman/dive
    #install_from_git  wagoodman/dive '_linux_amd64.deb'
    install_bin_from_git -N dive wagoodman/dive '_linux_amd64.tar.gz'
}


# similar to nvim's telescope; comes w/ shell binding; e.g. ctrl+t can complete
# being context-aware, e.g. completing for dirs/files/git repos etc
#
# note it has many editor plugins: intellij, zed, nvim...
install_television() {  # https://github.com/alexpasmantier/television
    #install_from_git  alexpasmantier/television 'x86_64-unknown-linux-gnu.deb' || return
    install_bin_from_git -N tv  alexpasmantier/television 'x86_64-unknown-linux-gnu.tar.gz' || return

    # https://alexpasmantier.github.io/television/user-guide/shell-integration#customizing-shell-integration-scripts
    # see also our ticket @ https://github.com/alexpasmantier/television/discussions/1100
    _rm_unwanted_binds() {
        # zsh has:   bindkey '^R' tv-shell-history
        # bash has:  bind -x '"\C-R": tv_shell_history
        grep -Ev "^bind.*R['\"]"
    }
    # note following locations are referenced from shell .rc files:
    exe "tv init bash | _rm_unwanted_binds | tee $XDG_CONFIG_HOME/television/bash_completion.sh > /dev/null"
    exe "tv init zsh  | _rm_unwanted_binds | tee $XDG_CONFIG_HOME/television/zsh_completion.sh > /dev/null"
}


# alternatives:
# - https://github.com/GuillaumeGomez/systemd-manager
install_systemd_manager_tui() {  # https://github.com/matheus-git/systemd-manager-tui
    #install_from_git  matheus-git/systemd-manager-tui '_amd64.deb'
    install_bin_from_git -N systemd-manager-tui  matheus-git/systemd-manager-tui 'systemd-manager-tui'
}


# fzf-alternative, some tools use it as a dep
install_peco() {  # https://github.com/peco/peco#installation
    install_bin_from_git -N peco peco/peco '_linux_amd64.tar.gz'
}


# pretty git diff pager, similar to diff-so-fancy
# note: alternative would be diff-so-fancy (dsf)
#
# https://dandavison.github.io/delta/installation.html
install_delta() {  # https://github.com/dandavison/delta
    #install_from_git  dandavison/delta  'git-delta_.*_amd64.deb'
    install_bin_from_git -N delta dandavison/delta  'x86_64-unknown-linux-gnu.tar.gz'
}


# ncdu-like FS usage viewer, in rust (name is 'du + rust')
install_dust() {  # https://github.com/bootandy/dust
    #install_from_git  bootandy/dust  '_amd64.deb'
    install_bin_from_git -N dust  bootandy/dust 'x86_64-unknown-linux-gnu.tar.gz'
}


# https://github.com/universal-ctags/ctags
# https://docs.ctags.io/en/latest/
install_ctags() {
    #install_bin_from_git -N ctags -n ctags universal-ctags/ctags-nightly-build '-linux-x86_64.release.tar.xz'
    install_from_git universal-ctags/ctags-nightly-build '-linux-x86_64.deb'
}


# CLI bandwidth utilization tool
install_bandwhich() {  # https://github.com/imsnif/bandwhich
    install_bin_from_git -N bandwhich  imsnif/bandwhich 'x86_64-unknown-linux-gnu.tar.gz'
}


# sampling disk usage profiler for btrfs, ie ncdu for btrfs
# see also:
# - https://github.com/kimono-koans/httm
#   - can be used to take snapshots of given data using inotifywait: https://kimono-koans.github.io/inotifywait/
#   - for continuous snapshots however zfs/btrfs are still the wrong tool, you'd need something like NILFS
install_btdu() {  # https://github.com/CyberShadow/btdu
    install_bin_from_git -N btdu  CyberShadow/btdu 'btdu-static-x86_64'
}


install_difftastic() {  # https://github.com/Wilfred/difftastic
    install_bin_from_git -N difft  Wilfred/difftastic 'x86_64-unknown-linux-gnu.tar.gz'
}


# structural (syntax-tree based) code search, lint & rewrite
install_ast_grep() {  # https://github.com/ast-grep/ast-grep
    # -n ast-grep: the archive also ships the 'sg' alias, which would shadow shadow-utils' sg(1)
    install_bin_from_git -N ast-grep -n ast-grep  ast-grep/ast-grep 'app-x86_64-unknown-linux-gnu.zip'
}


install_uv() {  # https://docs.astral.sh/uv/getting-started/installation/#github-releases
    #install_bin_from_git -N uv  -n uv  astral-sh/uv 'uv-x86_64-unknown-linux-gnu.tar.gz' || return 1
    #install_bin_from_git -N uvx -n uvx astral-sh/uv 'uv-x86_64-unknown-linux-gnu.tar.gz' || return 1
    local dir
    dir="$(fetch_extract_tarball_from_git  astral-sh/uv 'uv-x86_64-unknown-linux-gnu.tar.gz')" || return 1
    install_file "$dir/uv" || return 1
    install_file "$dir/uvx" || return 1
    dl_log_commit "$dir"

    # shell completions:  # https://docs.astral.sh/uv/getting-started/installation/#shell-autocompletion
    exe "uv generate-shell-completion bash | tee $BASH_COMPLETIONS/uv.bash > /dev/null"
    exe "uvx --generate-shell-completion bash | tee $BASH_COMPLETIONS/uvx.bash > /dev/null"
    exe "uv generate-shell-completion zsh | sudo tee $ZSH_COMPLETIONS/_uv > /dev/null"
    exe "uvx --generate-shell-completion zsh | sudo tee $ZSH_COMPLETIONS/_uvx > /dev/null"
}


# MPD player akin to ncmpcpp
install_rmpc() {  # https://github.com/mierak/rmpc
    install_bin_from_git -N rmpc  mierak/rmpc 'x86_64-unknown-linux-gnu.tar.gz'
}


# https://asdf-vm.com/guide/getting-started.html
# node (and others) version manager
# alternatives:
#   - https://github.com/Schniz/fnm (nodejs)
#   - https://github.com/jdx/mise
install_asdf() {
    ensure_d "$ASDF_DIR" || return 1
    install_bin_from_git -N asdf asdf-vm/asdf '-linux-amd64.tar.gz'

    cmd_avail asdf || { err 'asdf not on PATH?'; return 1; }  # sanity

    # asdf plugins:
    if ! [[ -d "$ASDF_DATA_DIR/plugins/nodejs" ]]; then
        asdf plugin add nodejs https://github.com/asdf-vm/asdf-nodejs.git || err "asdf [nodejs] plugin addition failed w/ $?"
    fi

    asdf plugin update --all
}


# https://github.com/jdx/mise
# https://mise.jdx.dev/installing-mise.html#github-releases
#
# plugins org: https://github.com/mise-plugins
# available tools: https://mise.jdx.dev/registry.html
install_setup_mise() {
    _install_mise() {
        install_bin_from_git -N mise jdx/mise '-linux-x64' || return
        cmd_avail mise || { err '[mise] not on PATH?'; return 1; }  # sanity

        is_initial_setup && eval "$(mise activate bash --shims)"  # use shims to load dev tools

        # set up shell autocompletion: https://mise.jdx.dev/installing-mise.html#autocompletion
        exe 'mise use --global usage'
        exe "mise completion bash --include-bash-completion-lib | tee $BASH_COMPLETIONS/mise.bash > /dev/null"
        exe "mise completion zsh | sudo tee $ZSH_COMPLETIONS/_mise > /dev/null"

        exe "mise trust --ignore '$HOME/.local/share/chezmoi/dot_config/mise/config.toml'"  # ignore it, so we don't get warnings when we cd to dotfiles

        # trust our user config, otherwise the initial installation of e.g. ly fails; see https://github.com/jdx/mise/discussions/8088
        # (as for sudo's -C opt, see https://stackoverflow.com/a/39549585/1803648)
        # TODO: this assumes root's mise config will never contain _anything_ else.
        sudo -C64 install -DCTm644 <(printf '[settings]\ntrusted_config_paths=["%s/.config/mise/config.toml"]' "$HOME") \
            /root/.config/mise/config.toml || err "trusting $USER mise config failed w/ $?"
    }

    _install_mise
    exe 'mise install'  # install the globally-defined tools (and local, if pwd has mise.toml)
    exe 'mise upgrade'  # upgrade tracked tools
}


install_webdev() {
    is_server && { report "we're server, skipping webdev env installation."; return; }

    # make sure the constant link to latest node exec ($NODE_LOC) is set up (normally managed by .bashrc, but might not have been created, as this is install_sys).
    # eg some nvim plugin(s) might reference $NODE_LOC
    #   - (commented out as mise provides constant tool shim)
    #if [[ -n "$NODE_LOC" && ! -x "$NODE_LOC" ]]; then
        #local _latest_node_ver
        #_latest_node_ver="$(find "$ASDF_DATA_DIR/installs/nodejs/" -maxdepth 1 -mindepth 1 -type d | sort -n | tail -n 1)/bin/node"
        #[[ -x "$_latest_node_ver" ]] && exe "ln -sf -- '$_latest_node_ver' '$NODE_LOC'"
    #fi

    # update npm:
    if cmd_avail npm; then
        exe "$NPM_PRFX npm install npm@latest -g"
        # NPM shell completion; instruction from https://docs.npmjs.com/cli-commands/completion.html
        exe "npm completion | tee $BASH_COMPLETIONS/npm.bash > /dev/null"

        # install npm modules:  # TODO review what we want to install
        # note nwb (zero-config development setup) is dead - use vite instead: https://github.com/vitejs/vite
        #exe "$NPM_PRFX npm install -g \
            #typescript \
        #"
    fi

    # install ruby modules:          # sass: http://sass-lang.com/install
    # TODO sass deprecated, use https://github.com/sass/dart-sass instead; note there's also sassc (also avail in apk)
    #rb_install sass
}

# TODO: synergy fork is input-leap
build_and_install_synergy_TODO_container_edition() {

    prepare_build_container || { err "preparation of build container [$BUILD_DOCK] failed"; return 1; }
    bc_install \
        build-essential \
        qtcreator \
        qtbase5-dev \
        qttools5-dev
        cmake \
        xorg-dev \
        libssl-dev \
        libx11-dev \
        libsodium-dev \
        libgl1-mesa-glx \
        libegl1-mesa \
        libcurl4-openssl-dev \
        libavahi-compat-libdnssd-dev \
        qtdeclarative5-dev \
        libqt5svg5-dev \
        libsystemd-dev || return 1

    bc_exe 'git clone -j8 https://github.com/symless/synergy-core.git /tmp/syn || exit 1
            pushd /tmp/syn || exit 1
            git checkout v2-dev || exit 1
            export BOOST_ROOT="/home/$USER/boost"

            mkdir build || exit 1
            pushd build || exit 1
            cmake .. || exit 1
            make -j8 || exit 1
            #checkinstall -D --default --fstrans=yes --pkgname=keepassxc --pkgversion=0.0.1 --install=no --pakdir=/out || exit 1

            #popd
            #rm -rf /tmp/syn || exit 1'
}


# building instructions from https://copyq.readthedocs.io/en/latest/build-source-code.html
build_copyq() {
    local tmpdir repo ver

    repo='https://github.com/hluk/CopyQ.git'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" copyq && return 2

    report "installing copyq build dependencies..."
    install_block '
        cmake
        extra-cmake-modules
        libkf5notifications-dev
        libqt5svg5
        libqt5svg5-dev
        libqt5waylandclient5-dev
        libqt5x11extras5-dev
        libwayland-dev
        libxfixes-dev
        libxtst-dev
        qtbase5-private-dev
        qtdeclarative5-dev
        qttools5-dev
        qttools5-dev-tools
        qtwayland5
        qtwayland5-dev-tools
    ' || { err 'failed to install build deps. abort.'; return 1; }

    tmpdir="$(_clone_tmp copyq "$repo")" || return 1
    report "building copyq"
    exe "pushd $tmpdir" || return 1
    exe 'cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local .' || { err; popd; return 1; }
    exe "make" || { err; popd; return 1; }

    create_deb_install_and_store copyq || { popd; return 1; }

    # put package on hold so they don't get overridden by apt-upgrade:
    exe 'sudo apt-mark hold  copyq'

    exe "popd"
    exe "sudo rm -rf -- $tmpdir"

    add_to_dl_log  copyq "$ver"

    return 0
}


# custom logic used by lesspipe(.sh) to extend its logic
install_lessfilter() {
    install_from_url -d "$HOME" .lessfilter 'https://raw.githubusercontent.com/Freed-Wu/Freed-Wu/refs/heads/main/.lessfilter'
}


# https://github.com/wofr06/lesspipe/blob/lesspipe/INSTALL
install_lesspipe() {
    local tmpdir repo ver

    repo='https://github.com/wofr06/lesspipe.git'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" lesspipe && return 2

    tmpdir="$(_clone_tmp lesspipe "$repo")" || return 1
    exe "sudo install -C -m754 --group=$USER --target-directory=/usr/local/bin ${tmpdir}/{archive_color,lesspipe.sh}" || return 1

    exe "sudo rm -rf -- $tmpdir"
    add_to_dl_log  lesspipe "$ver"

    return 0
}


# https://github.com/wofr06/lesspipe/blob/lesspipe/INSTALL
build_lesspipe() {
    local tmpdir repo ver

    repo='https://github.com/wofr06/lesspipe.git'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" lesspipe && return 2

    tmpdir="$(_clone_tmp -b lesspipe "$repo")" || return 1
    exe "pushd $tmpdir" || return 1

    report 'building lesspipe...'
    exe './configure' || { err; popd; return 1; }
    exe make || { err; popd; return 1; }
    create_deb_install_and_store lesspipe || { popd; return 1; }

    # in '25 doesn't work, configure step doesn't recognize any of the opts, e.g. [Unknown option: build] {
    #build_deb  lesspipe  || { err "build_deb() for lesspipe failed"; popd; return 1; }
    #exe 'sudo dpkg -i ../lesspipe_*.deb' || { err "installing lesspipe failed"; popd; return 1; }
    # }

    exe popd
    exe "sudo rm -rf -- '$tmpdir'"

    add_to_dl_log  lesspipe "$ver"

    return 0
}


# https://github.com/UltimateHackingKeyboard/agent
install_uhk_agent() {
    install_bin_from_git -N agent UltimateHackingKeyboard/agent linux-x86_64.AppImage
}


# https://github.com/rvaiya/keyd
# https://github.com/rvaiya/keyd#from-source
#
# alternatives:
#  - https://github.com/jtroo/kanata
#    - its readme lists bunch of other alternatives
#  - https://github.com/kmonad/kmonad
#
#  For both keyd & kanata config examples, see https://github.com/argenkiwi/kenkyo
setup_keyd() {
    local conf_src conf_target xcomp

    conf_src="$CZ_DOTFILES/config_files/keyd.conf"
    conf_target='/etc/keyd/default.conf'
    xcomp='/usr/share/keyd/keyd.compose'

    # note xcompose is not strictly x11 thing, it shoud (partially) work under wayland
    if is_f -n "$xcomp"; then
        create_link    "$xcomp" "$HOME/.XCompose"
        create_link -s "$xcomp" '/root/.XCompose'
    fi

    if is_f -n "$conf_src"; then
        exe "sudo install -m644 -CT '$conf_src' '$conf_target'" || { err "installing [$conf_src] failed w/ $?"; return 1; }
    fi

    return 0
}


# https://github.com/jtroo/kanata
#    - its readme lists bunch of other alternatives
#
# for quick debug, run as  $ sudo -u kanata kanata --cfg /path/to/conf.kbd
install_kanata() {
    local conf_src target_d

    conf_src="$CZ_DOTFILES/config_files/kanata.kbd"
    target_d='/etc/kanata'  # note this path is referenced in relevant systemd service file

    # note group & user are also referenced in relevant systemd & udev files
    add_group -s uinput
    add_user -s -g 'input,uinput' kanata  # note an existing (non-system) kanata user is left as-is

    if [[ -s "$conf_src" ]]; then
        exe "sudo install -m644 -CTD '$conf_src' '$target_d/kanata.kbd'" || { err "installing [$conf_src] failed w/ $?"; return 1; }
    fi

    install_bin_from_git -n 'kanata_linux_cmd_allowed_x64' -N kanata -O root:kanata -P 754  jtroo/kanata 'linux-binaries-x64.zip'
}


# https://github.com/rockowitz/ddcutil
# https://www.ddcutil.com/building/
#
# pre-built binaries avail @ https://www.ddcutil.com/install/#prebuilt-packages-maintained-by-the-ddcutil-project
# also avail in apk
build_ddcutil() {
    local dir
    local -a deps

    dir="$(fetch_extract_tarball_from_git -T  rockowitz/ddcutil)" || return 1

    # build & runtime deps as per debian's own ddcutil package:
    deps=(
        libacl1-dev
        libdbus-1-dev
        libdrm-dev
        libglib2.0-dev
        libi2c-dev
        libjansson-dev
        libudev-dev
        libusb-1.0-0-dev
        libxrandr-dev
        pkgconf
    )
    build_deb -C "$dir" -R 'pci.ids usb.ids usbutils i2c-tools' ddcutil "${deps[@]}" || { err "build_deb() for ddcutil failed"; return 1; }
    install_debs "$dir"/ddcutil_*.deb || { err "installing ddcutil failed"; return 1; }
    dl_log_commit "$dir"

    # put package on hold so they don't get overridden by apt-upgrade:
    exe 'sudo apt-mark hold  ddcutil'
    exe "sudo rm -rf -- '$dir'"
}


build_neowall() {  # https://github.com/1ay1/neowall
    local dir
    local -a deps

    dir="$(fetch_extract_tarball_from_git -T  1ay1/neowall)" || return

    deps=(
        meson
        ninja-build
        pkgconf
        libegl-dev
        libgl-dev
        libgles-dev  # x11 backend includes GLES3/gl3.h, but meson.build doesn't declare it
        libpng-dev
        libjpeg-dev
        libx11-dev
        libxrandr-dev
        libxkbcommon-dev  # optional; keyboard input for the terminal wallpaper source
        libfontconfig-dev  # optional; font lookup for the terminal wallpaper source
        systemd-dev  # optional; resolves the user unit dir for neowall.service
    )
    build_deb -C "$dir" -X '-Dwayland_backend=disabled -Dx11_backend=enabled' neowall "${deps[@]}" \
        || { err "build_deb() for neowall failed"; return 1; }
    install_debs "$dir"/neowall_*.deb || { err "installing neowall failed"; return 1; }
    dl_log_commit "$dir"

    # put package on hold so they don't get overridden by apt-upgrade:
    exe 'sudo apt-mark hold  neowall'
    exe "sudo rm -rf -- '$dir'"
}


# trying out checkinstall replacement, based on fpm (https://fpm.readthedocs.io)
# TODO wip
create_deb_install_and_store2() {
    exe 'sudo gem install fpm'
#######################
    local opt cmd ver pkg_name OPTIND

    while getopts 'C:' opt; do
        case "$opt" in
            C) readonly cmd="$OPTARG" ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    pkg_name="$1"
    ver="${2:-0.0.1}"  # OPTIONAL

    check_progs_installed fpm || return 1
    report "creating [$pkg_name] .deb and installing with fpm..."

    fpm -s dir -t deb -n name -a amd64 -v 2.0.0 .
}

# runs checkinstall in current working dir, and copies the created
# .deb file to $BASE_BUILDS_DIR/
create_deb_install_and_store() {
    local opt cmd ver pkg_name e OPTIND

    while getopts 'C:' opt; do
        case "$opt" in
            C) readonly cmd="$OPTARG" ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    pkg_name="$1"
    ver="${2:-0.0.1}"  # OPTIONAL

    check_progs_installed checkinstall || return 1
    report "creating [$pkg_name] .deb and installing with checkinstall..."

    # note --fstrans=no is because of checkinstall bug; see  https://bugs.debian.org/cgi-bin/bugreport.cgi?bug=717778
    exe "sudo checkinstall \
        -D --default --fstrans=no \
        --pkgname=$pkg_name --pkgversion=$ver \
        --pakdir=$BASE_BUILDS_DIR $cmd"
    e="$?"

    if [[ "$e" -ne 0 ]]; then
        err "checkinstall run for [$pkg_name] failed w/ [$e]. abort."
        return 1
    fi

    return 0
}


# https://github.com/JMoerman/Go-For-It
build_goforit() {
    # https://flathub.org/apps/de.manuel_kehl.go-for-it
    fp_install 'de.manuel_kehl.go-for-it'
    return

    # build logic:
    local repo tmpdir ver

    repo='https://github.com/JMoerman/Go-For-It'

    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" goforit && return 2

    report "installing goforit build dependencies..."
    install_block '
        valac
        cmake
        gettext
        libgtk-3-dev
        libglib2.0-dev
        libcanberra-dev
        libpeas-dev
        libayatana-appindicator3-dev
    ' || { err 'failed to install build deps. abort.'; return 1; }

    tmpdir="$(_clone_tmp goforit "$repo")" || return 1
    report "building goforit..."
    exe "mkdir $tmpdir/build"
    exe "pushd $tmpdir/build" || return 1
    exe 'cmake -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local ..' || { err; popd; return 1; }
    exe make || { err; popd; return 1; }

    create_deb_install_and_store  goforit || { popd; return 1; }

    exe "popd"
    exe "sudo rm -rf -- '$tmpdir'"

    add_to_dl_log  goforit "$ver"

    return 0
}


# TODO: not used atm; still not sure what runtime deps are required on the host
# instructions from  https://github.com/keepassxreboot/keepassxc/wiki/Set-up-Build-Environment-on-Linux
#                    https://github.com/keepassxreboot/keepassxc/wiki/Building-KeePassXC
# runtime dependencies from https://keepassxc.org/project
build_and_install_keepassxc_TODO_container_edition() {

    bc_install libxi-dev libxtst-dev qtbase5-dev \
            libqt5x11extras5-dev qttools5-dev qttools5-dev-tools \
            libgcrypt20-dev zlib1g-dev libyubikey-dev libykpers-1-dev || return 1

    bc_exe 'git clone -j8 https://github.com/keepassxreboot/keepassxc.git /tmp/kxc || exit 1
            pushd /tmp/kxc || exit 1

            mkdir build
            cd build
            cmake -DWITH_XC_AUTOTYPE=ON -DWITH_XC_HTTP=ON -DWITH_XC_YUBIKEY=ON' \
            '    -DCMAKE_BUILD_TYPE=Release .. || exit 1
            make -j8 || exit 1
            checkinstall -D --default --fstrans=yes --pkgname=keepassxc --pkgversion=0.0.1 --install=no --pakdir=/out || exit 1

            popd
            rm -rf /tmp/kxc || exit 1'
}


# downloads official AppImage and installs it.
#                    https://github.com/keepassxreboot/keepassxc/wiki/Set-up-Build-Environment-on-Linux
#                    https://github.com/keepassxreboot/keepassxc/wiki/Building-KeePassXC
#                    https://keepassxc.org/download
# to programmatically interface w/ keepass using the browser interface/protocol, see
#   - https://github.com/hargoniX/keepassxc-proxy-client
#   - https://github.com/hrehfeld/python-keepassxc-browser
install_keepassxc() {
    # -L, as they occasionally publish respun AppImages w/in the same release, e.g. KeePassXC-2.8.0-1-x86_64.AppImage next to KeePassXC-2.8.0-x86_64.AppImage
    install_bin_from_git -LN keepassxc keepassxreboot/keepassxc 'x86_64.AppImage'
}


# replicates upstream's install.sh (its non-build path) instead of running it, so
# we get release age gating & checksum verification, and run no remote script as-is.
# note upstream script additionally offers to upgrade obsolete configs & to start
# the unlock service for the current session.
install_keepassxc_unlock() {  # https://github.com/sumwale/keepassxc-unlock
    local f tmpdir i t

    install_block  tpm2-tools || return 1  # provides TPM apis
    f="$(fetch_release_from_git -U sumwale/keepassxc-unlock 'keepassxc-unlock-x86_64.tar.xz')" || return $?
    tmpdir="$(mkt kpxc-unlock)" || return 1
    exe "tar -C '$tmpdir' -xJf '$f'" || return 1

    # strip the arch suffix from executables (symlinks to a single multi-call binary):
    for i in "$tmpdir/"*-x86_64-static; do
        if [[ -L "$i" ]]; then
            t="$(readlink -- "$i")"
            ln -s -- "${t%-x86_64-static}" "${i%-x86_64-static}" && rm -- "$i"
        else
            mv -- "$i" "${i%-x86_64-static}" && chmod 755 "${i%-x86_64-static}"
        fi || { err "renaming [$i] failed"; return 1; }
    done

    exe -c 0,5 'sudo systemctl stop keepassxc-login-monitor.service'  # 5: unit not loaded, ie first install
    exe "sudo install -C -m0644 -o root -g root -t /etc/systemd/system '$tmpdir/'*.service" || return 1
    for i in "$tmpdir/"keepassxc-*; do
        [[ "$i" == *.service ]] && continue
        exe "sudo rm -f -- '/usr/local/sbin/${i##*/}' && sudo cp -d --preserve=mode,timestamps -- '$i' /usr/local/sbin/" || return 1
    done
    exe 'sudo systemctl daemon-reload' || return 1
    exe 'sudo systemctl enable --now keepassxc-login-monitor.service' || return 1

    dl_log_commit "$f"
    report "to register KeePassXC databases for auto-unlock, run [sudo keepassxc-unlock-setup]"
}


# https://keybase.io/docs/the_app/install_linux
install_keybase() {
    exe 'sudo touch /etc/default/keybase' || return 1  # this disables keybase adding pkg repository
                                                       # TODO: as of '26 does not work, /etc/apt/sources.list.d/keybase.list is still created
    install_from_url keybase 'https://prerelease.keybase.io/keybase_amd64.deb'
}


# https://github.com/Raymo111/i3lock-color
# this is a depency for i3lock-fancy.
#
# for build hints, see https://github.com/Raymo111/i3lock-color/blob/master/build.sh
build_i3lock() {
    local tmpdir repo ver sha
    local -a deps

    repo='https://github.com/Raymo111/i3lock-color'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" i3lock-color && return 2

    deps=(autoconf gcc make pkg-config libpam0g-dev libcairo2-dev libfontconfig1-dev libxcb-composite0-dev libev-dev libx11-xcb-dev libxcb-xkb-dev libxcb-xinerama0-dev libxcb-randr0-dev libxcb-image0-dev libxcb-util0-dev libxcb-xrm-dev libxkbcommon-dev libxkbcommon-x11-dev libjpeg-dev libgif-dev)

    # clone the repository
    tmpdir="$(_clone_tmp i3lock "$repo")" || return 1
    # create tag so a non-debug version is built:
    sha="$(git -C "$tmpdir" rev-parse --short HEAD)" || return 1
    exe "git -C '$tmpdir' tag -f 'git-$sha'" || return 1

    report 'building i3lock...'
    # as per project's build.sh, configure is ran from a build/ subdir, w/ --disable-sanitizers:
    build_deb -C "$tmpdir" -D '--builddirectory=build' -X '--disable-sanitizers' i3lock-color "${deps[@]}" \
        || { err "build_deb() for i3lock-color failed"; return 1; }
    install_debs "$tmpdir"/i3lock-color_*.deb || { err "installing i3lock-color failed"; return 1; }

    # old, checkinstall-compliant logic:
    ## compile & install:
    #exe 'autoreconf --install' || return 1
    #exe './configure' || return 1
    #exe 'make' || return 1
    #create_deb_install_and_store i3lock

    exe "sudo rm -rf -- '$tmpdir'"

    add_to_dl_log  i3lock-color "$ver"

    return 0
}


# TODO: available on apt, at least for sid
build_i3lock_fancy() {
    local repo tmpdir ver

    repo='https://github.com/meskarune/i3lock-fancy'

    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" i3lock-fancy && return 2

    # clone the repository
    tmpdir="$(_clone_tmp -b i3lock-fancy "$repo")" || return 1
    exe "pushd $tmpdir" || return 1


    #build_deb -D '--parallel' i3lock-fancy || err "build_deb() for i3lock-fancy failed"
    #echo "got these: $(ls -lat ../*.deb)"
    #exit
    #exe 'sudo dpkg -i ../i3lock-fancy_*.deb'

    # old, checkinstall-compliant logic:
    ## compile & install:
    #exe 'autoreconf --install' || return 1
    #exe './configure' || return 1
    #exe 'make' || return 1

    # TODO: note this guy will already install it! the makefile of fancy is odd...
    report "building i3lock-fancy..."

    # note this fails as-is, see https://github.com/meskarune/i3lock-fancy/issues/199
    # as a workaround add line [override_dh_auto_build:] to debian/rules
    build_deb  i3lock-fancy || { err "build_deb() for i3lock-fancy failed"; popd; return 1; }
    install_debs ./i3lock-fancy_*.deb || { err "installing i3lock-fancy failed"; popd; return 1; }

    #create_deb_install_and_store i3lock-fancy || { popd; return 1; }

    # put package on hold so they don't get overridden by apt-upgrade:
    exe 'sudo apt-mark hold  i3lock-fancy'

    exe "popd"
    exe "sudo rm -rf -- '$tmpdir'"

    add_to_dl_log  i3lock-fancy "$ver"

    return 0
}


# TODO: review, needed?
install_betterlockscreen() {  # https://github.com/betterlockscreen/betterlockscreen
    # note 'main' or 'next' branch:
    install_from_url  betterlockscreen 'https://raw.githubusercontent.com/betterlockscreen/betterlockscreen/next/betterlockscreen'
}


# provides drop-in replacement for xbacklight
# https://gitlab.com/wavexx/acpilight
#
# alternatives:
# - https://gitlab.com/cameronnemo/brillo  - untested, but looks to be working on multiple devices at same time!
# - https://github.com/haikarainen/light  - project is EOL
# - https://github.com/Hummer12007/brightnessctl  - controls laptop brightness
#
# TODO need to install  ddcci-dkms  pkg and load ddcci module to get external display evices listed under /sys
# TODO: last commit Oct '20
install_acpilight() {
    true # TODO WIP
}


# https://gitlab.com/cameronnemo/brillo
#
# note ddcci-dkms is required to change external monitor brightness; never managed
# to get it to work, still using ddcutil for externals.
install_brillo() {
    local repo tmpdir ver

    repo="https://gitlab.com/cameronnemo/brillo.git"

    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" brillo && return 2

    # clone the repository
    tmpdir="$(_clone_tmp -b brillo "$repo")" || return 1

    build_deb -C "$tmpdir" brillo go-md2man || { err "build_deb for brillo failed"; return 1; }
    install_debs "$tmpdir"/brillo_*.deb || return 1

    exe "sudo rm -rf -- '$tmpdir'"
    add_to_dl_log  brillo "$ver"

    add_to_group  video
}


# https://github.com/haimgel/display-switch
# switches display output when USB device (eg kbd switch) is connected/disconnected
# similar solution without display_switch: https://www.reddit.com/r/linux/comments/102bwkc/automatically_switching_screen_input_when/
#
# Note needs to be installed into /usr/local/bin, as that's what its systemd unit references
install_display_switch() {
    local group

    _build_install() {
        local repo tmpdir ver
        repo='git@github.com:haimgel/display-switch.git'

        ver="$(get_git_sha "$repo")" || return 1
        is_installed "$ver" display-switch && return 2

        tmpdir="$(_clone_tmp display-switch "$repo")" || return 1

        exe "cargo -Z unstable-options -C '$tmpdir' build --release" || return 1  # should produce binary at target/release/display_switch
        exe "sudo install -m754 -C --group=$USER '$tmpdir/target/release/display_switch' '/usr/local/bin'" || return 1

        exe "sudo rm -rf -- '$tmpdir'"
        add_to_dl_log  display-switch "$ver"
    }

    #_build_install
    install_bin_from_git -n display_switch  haimgel/display-switch '-linux-amd64.zip'

    # following from https://github.com/haimgel/display-switch#linux-2
    # note the associated udev rule is in one of castles' udev/ dir
    group=i2c
    add_group "$group"
    add_to_group "$group"
}


# https://i3wm.org/docs/hacking-howto.html
# see also https://github.com/maestrogerardo/i3-gaps-deb for debian pkg building logic
build_i3() {
    local tmpdir repo ver

    _apply_patches() {
        local f
        f="$TMP_DIR/i3-patch-${RANDOM}.patch"

        curl "${CURL_COMMON[@]}" -o "$f" 'https://raw.githubusercontent.com/laur89/i3-extras/master/i3-v-h-split-label-swap.patch' || { err "i3-v-h-split-label-swap-patch download failed"; return 1; }
        report "patching v-h split label..."
        patch -p1 < "$f" || { err "applying i3-v-h-split-label-swap-patch failed"; return 1; }

        curl "${CURL_COMMON[@]}" -o "$f" 'https://raw.githubusercontent.com/maestrogerardo/i3-gaps-deb/master/patches/0001-debian-Disable-sanitizers.patch' || { err "disable-sanitizers-patch download failed"; return 1; }
        report "patching removal of debian sanitizers..."
        patch --forward -r - -p1 < "$f" || { err "applying disable-sanitizers.patch failed"; return 1; }
    }

    # from https://github.com/maestrogerardo/i3-gaps-deb/blob/master/i3-gaps-deb
    _fix_rules() {
        report "Fix i3 debian/rules file..."
        cat <<EOF >>debian/rules
override_dh_install:
override_dh_installdocs:
override_dh_installman:
	dh_install -O--parallel
EOF
    }

    readonly repo='https://github.com/i3/i3'

    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" i3 && return 2

    # clone the repository
    tmpdir="$(_clone_tmp -b i3 "$repo")" || return 1
    exe "pushd '$tmpdir'" || return 1

    _apply_patches  # TODO: should we bail on error?
    _fix_rules

    #report "installing i3 build dependencies..."
    #install_block '
        #gcc
        #make
        #dh-autoreconf
        #libxcb-keysyms1-dev
        #libpango1.0-dev
        #libxcb-util0-dev
        #xcb
        #libxcb1-dev
        #libxcb-icccm4-dev
        #libyajl-dev
        #libev-dev
        #libxcb-xkb-dev
        #libxcb-cursor-dev
        #libxkbcommon-dev
        #libxcb-xinerama0-dev
        #libxkbcommon-x11-dev
        #libstartup-notification0-dev
        #libxcb-randr0-dev
        #libxcb-xrm0
        #libxcb-xrm-dev
        #libxcb-shape0-dev
    #' || { err 'failed to install build deps. abort.'; return 1; }

    # alternatively, install build-deps based on what's in debian/control; this
    # command packages up build deps listed under debian/; note -i flag installs it,
    # -r removes the built .deb.
    #
    # - note mk-build-deps needs equivs pkg; mk-build-deps itself is provided by devscripts pkg;
    # - alternative to mk-build-deps, could also do $ sudo apt-get -y build-dep i3-wm
    #sudo mk-build-deps \
            #-t 'apt-get -o Debug::pkgProblemResolver=yes --no-install-recommends -qqy' \
            #-i -r debian/control || { err "automatic build-dep resolver for i3 failed w/ [$?]"; popd; return 1; }

    report 'building i3...'

    build_deb || { err 'build_deb() for i3 failed'; popd; return 1; }
    install_debs ./i3-wm_*.deb ./i3_*.deb || { err 'installing i3 debs failed'; popd; return 1; }

    # put package on hold so they don't get overridden by apt-upgrade:
    exe 'sudo apt-mark hold  i3 i3-wm'


    # TODO: deprecated, check-install based way:
    ## compile & install
    #exe 'autoreconf --force --install' || return 1
    #exe 'rm -rf build/' || return 1
    #mkpushd "build" || return 1

    ## Disabling sanitizers is important for release versions!
    ## The prefix and sysconfdir are, obviously, dependent on the distribution.
    #exe '../configure --prefix=/usr/local --sysconfdir=/etc --disable-sanitizers' || return 1
    #exe 'make'
    #create_deb_install_and_store i3
    #exe "popd"

    # --------------------------
    # install required perl modules (eg for i3-save-tree):
    #exe "pushd AnyEvent-I3" || return 1
    # TODO: libanyevent-i3-perl from repo?
    #build_deb i3-anyevent || err "build_deb() for i3-anyevent failed"
    install_block 'libanyevent-i3-perl' # alternative to building it ourselves

    # TODO: deprecated, check-install based way:
    #exe 'perl Makefile.PL'
    #exe 'make'
    #create_deb_install_and_store i3-anyevent
    #install_block "libjson-any-perl"
    #exe "popd"
    # --------------------------

    exe popd
    exe "sudo rm -rf -- '$tmpdir'"
    add_to_dl_log  i3 "$ver"

    return 0
}

install_i3() {
    #build_i3   # do not return, as it might return w/ 2 because of is_installed()
    install_block  i3  # TODO: consider w/o no-recommends
    install_i3_deps
    install_i3_conf
}


# -g  githubuser/repo   install from github; can only install one git-sourced pkg at a time.
# -e  pkg1,pkg2...pkgn  inject additional pakcages to main package enviornment;
#                       can only use if we're installing a single main pkg
#
# good write-up on py dependency management as of '24: https://nielscautaerts.xyz/python-dependency-management-is-a-dumpster-fire.html
# tl;dr: use uv if pypi, or pixi if conda
#   - note uv has pipx analogue: uvx
#   - also supports PEP 723 to add dependencies to file hdr, so can run these
#     single scripts via uvx while also using deps; also supported by pipx! - https://peps.python.org/pep-0723/
# note:
#   - to reinstall _all_ packages e.g. when system py ver upgraded, then `pipx reinstall-all`
#     - equivalent uv alternative: `uv tool upgrade --reinstall --all`
#       - note: in may be broken, see https://github.com/astral-sh/uv/issues/11534 & https://github.com/astral-sh/uv/issues/9739
#   - pipx also allows uv as backend instead of default pip (possibly even defaults to it if avail)
#   - PIPX_GLOBAL_BIN_DIR if --global is used
#   - PIPX_HOME
#   - PIPX_BIN_DIR
py_install() {
    local opt main_pkg OPTIND
    local -a pkgs extra_deps

    while getopts 'g:e:' opt; do
        case "$opt" in
            #g) pkgs+=("git+ssh://git@github.com/${OPTARG}.git")  # over ssh; might fail in our sandboxed installs
            g) pkgs+=("git+https://github.com/${OPTARG}.git")  # over https, should work in bb sandboxes
               main_pkg="${OPTARG##*/}" ;;
            # for extra dependency injection, see https://stackoverflow.com/a/78884561/1803648
            e) readarray -t -d ',' extra_deps <<< "$OPTARG" ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}(): -$opt" ;;
        esac
    done
    shift "$((OPTIND-1))"

    [[ -z "$main_pkg" ]] && pkgs+=("$@")
    [[ "${#extra_deps[@]}" -ne 0 && "${#pkgs[@]}" -ne 1 ]] && { err "cannot use -e flag when installing >1 main pkg"; return 1; }  # sanity
    exe "pipx install ${pkgs[*]}" || return $?

    # inject extra dependencies to $main_pkg env:
    [[ "${#extra_deps[@]}" -eq 0 ]] && return 0
    if [[ -z "$main_pkg" ]]; then
        main_pkg="${1//\"/}"  # first remove double-quotes, e.g. if '"yt-dlp[default,curl-cffi]"' was provided
        main_pkg="${main_pkg%%\[*}"  # remove after '[' (inclusive)
    fi
    exe "pipx inject '$main_pkg' ${extra_deps[*]}"
}


rb_install() {
    exe "gem install --user-install $*"
}


# useful config/debug info @ install_flatpak
fp_install() {  # flatpak install
    local opt link ref bin remote OPTIND

    while getopts 'l:' opt; do
        case "$opt" in
            l) link="$OPTARG" ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    ref="$1"
    remote="${2:-flathub-verified}"

    exe "flatpak install -y --noninteractive '$remote' '$ref'" || return 1

    # looks like link creation no longer required as of '26, as FP appears to be creating
    # .desktop files somewhere under ~/.local/share/flatpak/exports/share/applications or /var/lib/flatpak/exports/share/applications
    # that are picked up by rofi.
    if [[ -n "$link" ]]; then
        # there's still some confusion, as by default $ flatpak install should
        # install system-wide (e.g. /var/lib/flatpak/exports/bin, I think), but
        # appears to install into $HOME/.local/share/flatpak/exports/bin

        #bin="/var/lib/flatpak/exports/bin/$ref"
        bin="$HOME/.local/share/flatpak/exports/bin/$ref"  # i.e. $XDG_DATA_HOME/flatpak/exports/bin/$ref
        is_f -nm "cannot create shortcut link for [$link]" "$bin" || return 1  # sanity
        create_link "$bin" "$HOME/bin/$link"
    fi
}


install_i3_conf() {
    local target="$HOME/.config/i3/config"  # conf file _to be_ generated;

    py_install update-conf.py || { err "update-conf.py install failed"; return 1; }
    update-conf.py -f "$target" || { err "i3 config install failed w/ $?"; return 1; }
}


# TODO: also consider:
#  - https://gitlab.com/aquator/i3-scratchpad - docks/launches/toggles windows/apps at specific position on screen
#  - https://github.com/justahuman1/i3-grid  - code smells, at least as of '25
#  - https://github.com/yurikhan/firefox-i3-workspaces - positions multiple ff windows in correct i3 workspace
install_i3_deps() {
    local f="$TMP_DIR/i3-dep-$RANDOM"

    install_block 'python3-i3ipc' || return 1

    # i3ipc now installed as apt pkg
    #py_install i3ipc      # https://github.com/altdesktop/i3ipc-python

    # rofi-tmux (aka rft):
    py_install rofi-tmux-ng

    # install i3expo:
    py_install i3expo

    # install our i3 tools:
    py_install -g haridusministeerium/i3-tools  # https://github.com/haridusministeerium/i3-tools

    # i3ass  # https://github.com/budlabs/i3ass/
    #clone_or_pull_repo budlabs/i3ass "$BASE_PROGS_DIR"
    #create_link -c "${BASE_PROGS_DIR}/i3ass/src" "$HOME/bin/"  # <- broken, links project root dirs, not the executables said root dirs contain

    # install i3-quickterm   # https://github.com/laur89/i3-quickterm
    py_install i3-qt

    # install i3-cycle-windows   # https://github.com/DavsX/dotfiles/blob/master/bin/i3_cycle_windows
    # this script defines a 'next' window, so we could bind it to someting like super+mouse_wheel;
    #curl "${CURL_COMMON[@]}" --output "$f" 'https://raw.githubusercontent.com/DavsX/dotfiles/master/bin/i3_cycle_windows' \
            #&& exe "chmod +x -- '$f'" \
            #&& exe "mv -- '$f' $HOME/bin/i3-cycle-windows" || err "installing i3-cycle-windows failed /w $?"

    # install i3move, allowing easier floating-window movement   # https://github.com/dmbuce/i3b
    # TODO: x11!
    install_from_url  i3move 'https://raw.githubusercontent.com/DMBuce/i3b/master/bin/i3move'

    # install sway-overfocus, allowing easier window focus change/movement   # https://github.com/korreman/sway-overfocus
    install_bin_from_git -N sway-overfocus korreman/sway-overfocus '-x86_64.tar.gz'

    # https://gitlab.com/aquator/i3-scratchpad
    install_from_url  i3-scratchpad 'https://gitlab.com/aquator/i3-scratchpad/-/raw/master/i3-scratchpad'

    # see also: https://github.com/jdholtz/i3-restore - supposedly easier than i3-resurrect
    py_install  i3-resurrect  # https://github.com/JonnyHaystack/i3-resurrect/

    # TODO: consider:
    #  - https://github.com/infokiller/i3-workspace-groups
    #  - https://github.com/stapelberg/wsmgr-for-i3 - GUI workspace manager by stapelberg

    exe "sudo rm -rf -- '$f'"
}


# the ./build.sh version
# https://github.com/polybar/polybar/wiki/Compiling
# https://github.com/polybar/polybar
#
# note testing might have new enough package these days: https://packages.debian.org/testing/polybar
build_polybar() {
    local dir
    local -a deps

    #exe "git clone --recursive ${GIT_OPTS[*]} https://github.com/polybar/polybar.git '$dir'" || return 1
    dir="$(fetch_extract_tarball_from_git polybar/polybar 'polybar-\\d+\\.\\d+.*\\.tar\\.gz')" || return 1

    # note: clang is installed because of  https://github.com/polybar/polybar/issues/572
    # old build.sh & checkinstall method {
    #report "installing polybar build dependencies..."
    #install_block '
        #clang
        #cmake
        #cmake-data
        #pkg-config
        #python3-sphinx
        #python3-packaging
        #libuv1-dev
        #libcairo2-dev
        #libxcb1-dev
        #libxcb-util0-dev
        #libxcb-randr0-dev
        #libxcb-composite0-dev
        #python3-xcbgen
        #xcb-proto
        #libxcb-image0-dev
        #libxcb-ewmh-dev
        #libxcb-icccm4-dev

        #libxcb-xkb-dev
        #libxcb-xrm-dev
        #libxcb-cursor-dev
        #libasound2-dev
        #libpulse-dev
        #libjsoncpp-dev
        #libmpdclient-dev
        #libcurl4-openssl-dev
        #libnl-genl-3-dev
    #' || { err 'failed to install build deps. abort.'; return 1; }
    #exe "pushd $dir" || return 1
    #exe "./build.sh --auto --all-features --no-install" || { popd; return 1; }
    #exe "pushd build/" || { popd; return 1; }
    #create_deb_install_and_store polybar  # TODO: note still using checkinstall
    #exe popd; exe popd
    # } build_deb way: {
    deps=(clang build-essential git cmake cmake-data pkg-config python3-sphinx python3-packaging libuv1-dev libcairo2-dev libxcb1-dev libxcb-util0-dev libxcb-randr0-dev libxcb-composite0-dev python3-xcbgen xcb-proto libxcb-image0-dev libxcb-ewmh-dev libxcb-icccm4-dev)
    report 'building polybar...'
    build_deb -C "$dir" polybar "${deps[@]}" || { err "build_deb() for polybar failed"; return 1; }
    install_debs "$dir"/polybar_*.deb || { err "installing polybar failed"; return 1; }
    dl_log_commit "$dir"
    #}

    # put package on hold so they don't get overridden by apt-upgrade:
    exe 'sudo apt-mark hold  polybar'
    exe "sudo rm -rf -- '$dir'"
    return 0
}


# shallow-clones given repo into a new tempdir & prints the clone's path.
# usage: _clone_tmp [-b] name repo
#   -b: clone into a 'build/' subdir of the tempdir
_clone_tmp() {
    local OPTIND opt subdir name repo dir

    while getopts 'b' opt; do
        case "$opt" in
            b) subdir=build ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    name="$1"; repo="$2"
    dir="$(mkt "${name}-build")" || return 1
    [[ -n "$subdir" ]] && dir+="/$subdir"
    exe "git clone ${GIT_OPTS[*]} '$repo' '$dir'" >&2 || { err "cloning [$repo] for [$name] failed w/ $?"; return 1; }
    printf '%s' "$dir"
}


# see https://wiki.debian.org/Packaging/Intro?action=show&redirect=IntroDebianPackaging
# and https://vincent.bernat.ch/en/blog/2019-pragmatic-debian-packaging
#
# https://github.com/phusion/debian-packaging-for-the-modern-developer/tree/master/tutorial-1
#
# see also:
# - pbuilder, https://wiki.debian.org/SystemBuildTools
# - https://github.com/makedeb/makedeb
# - https://github.com/FooBarWidget/debian-packaging-for-the-modern-developer
#   - deb packaging tutorials; last commit in '20
# - https://github.com/aidan-gallagher/debpic
#   - build Debian packages in an isolated Docker environment
#   - short introduction @ https://www.reddit.com/r/debian/comments/1cy34sb/ive_created_a_tool_to_ease_building_debian/
# - https://github.com/Vladimir-csp/uwsm/blob/master/build-deb.sh
#   - example of similar stuff this function does
# - https://optimizedbyotto.com/post/debian-packaging-from-git/
#
# usage: build_deb [-C dir] [-D dh_args] [-X configure_args] [-V version] [-R 'runtime_deps'] pkg_name [build_dep...]
# build deps are installed only in the sbuild chroot; runtime deps on linked shared libs are
# derived by dh_shlibdeps (${shlibs:Depends}), so -R is only needed for e.g. executables or data
# files the package uses at runtime.
build_deb() {
    local opt pkg_name configure_extra build_deps runtime_deps dh_extra d ver OPTIND

    d='.'
    ver='0.0.1-0~testing0'  # default; note dpkg treats any upstream release as newer
    while getopts 'C:D:X:V:R:' opt; do
        case "$opt" in
            C) d="${OPTARG%%+(/)}" ;;  # remove trailing slash(es)
            D) readonly dh_extra="$OPTARG" ;;  # extra args for dh, e.g. '--buildsystem=cmake' or '--builddirectory=build'
            X) readonly configure_extra="$OPTARG" ;;  # extra args for the project's configure step
            V) ver="$OPTARG" ;;  # package version
            R) runtime_deps="$(build_comma_separated_list "$OPTARG")" ;;  # space-separated runtime deps that dh_shlibdeps can't detect, i.e. anything but linked libs
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    pkg_name="$1"; shift
    build_deps="$(build_comma_separated_list "$@")"

    is_d -m "cannot build-install [$pkg_name]" "$d" || return 1
    if ! [[ -d "$d/debian" ]]; then
        [[ -z "$pkg_name" ]] && { err "[$d] has no debian/ dir, package name needs to be given to generate it"; return 1; }
        report "[$d/debian/] dir doesn't exist, generating scaffolding..."
        ensure_d "$d/debian" || return 1

        # create changelog; note it defines the package version:
        # - see also `dch --create`
        echo "$pkg_name ($ver) UNRELEASED; urgency=medium

  * custom build

 -- la.packager.eu <la@packager.eu>  $(date --rfc-email)
" >| "$d/debian/changelog" || return 1
        # OR use dhc:  $ dch --create -v "$ver" --package $pkg_name

        # create control:
        echo "Source: $pkg_name
Maintainer: Laur Aliste <laur.aliste@packager.eu>
Build-Depends: ${build_deps:+$build_deps, }debhelper-compat (= 13)

Package: $pkg_name
Architecture: any
Depends: \${shlibs:Depends}, \${misc:Depends}${runtime_deps:+, $runtime_deps}
Description: custom-built $pkg_name package
" >| "$d/debian/control" || return 1

        # create rules:
        #printf '#!/usr/bin/make -f

#DISTRIBUTION = $(shell grep -Po "^PRETTY_NAME=.*Linux\s+\K.*(?=\")" /etc/os-release)
#VERSION = 0.0.1
#PACKAGEVERSION = $(VERSION)-0~$(DISTRIBUTION)0

#%%:
	#dh $@

#override_dh_auto_clean:
#override_dh_auto_test:
#override_dh_auto_build:
#override_dh_auto_install:
	#./configure --prefix=/usr
	#make
	#make install DESTDIR=debian/memcached

#override_dh_gencontrol:
	#dh_gencontrol -- -v$(PACKAGEVERSION)' >| debian/rules || return 1
        printf '#!/usr/bin/make -f

%%:
	dh $@%s

override_dh_auto_test:
' "${dh_extra:+ $dh_extra}" >| "$d/debian/rules" || return 1

        # configure override only when needed, as e.g. cmake & meson fail on unknown args:
        if [[ -n "$configure_extra" ]]; then
            printf '
override_dh_auto_configure:
	dh_auto_configure%s -- %s
' "${dh_extra:+ $dh_extra}" "$configure_extra" >> "$d/debian/rules" || return 1
        fi
        chmod +x "$d/debian/rules" || return 1
    fi

    # - note built .deb will end up in $d/
    # - the --no-clean-source opt is as without it the clean step will require build deps to be
    #   installed on host, see https://www.mail-archive.com/debian-bugs-dist@lists.debian.org/msg2002932.html
    exe "sbuild --dist=testing --no-clean-source --build-dir='$d' -- '$d'" || return $?

    # older, debuild way:
    # The options -uc -us will skip signing the resulting Debian source package and
    # other build artifacts. The -b option will skip creating a source package and
    # only build the (binary) *.deb packages:
    #exe 'debuild -us -uc -b' || return 1

    # install:  # can't install here, as we don't know which debs to select
    #deb="$(find ../ -mindepth 1 -maxdepth 1 -type f -name '*.deb')"
    #[[ -f "$deb" ]] || { err "couldn't find built [$pkg_name] .deb in parent dir"; return 1; }
    #exe "sudo dpkg -i '$deb'" || { err "installing built .deb [$deb] failed"; return 1; }
}


# installs given local .deb files via apt-get, so their dependencies get installed too.
# mirrors `dpkg -i` in always installing exactly the given files: a rebuilt package of the
# same version gets reinstalled (build_deb() doesn't bump versions), and downgrading or
# replacing a held package is allowed. note apt drops the hold of a package it installs, so
# callers wanting it held need to `apt-mark hold` it again afterwards.
#
# usage: install_debs deb_file...
install_debs() {
    local f
    local -a debs

    [[ $# -eq 0 ]] && { err "no .deb files given" -1; return 1; }
    for f in "$@"; do
        [[ -f "$f" ]] || { err "[$f] is not a file" -1; return 1; }
        debs+=("'$(realpath -- "$f")'")  # apt-get needs a path w/ a slash to treat it as a file
    done

    exe "sudo ${APT_ENVS:+$APT_ENVS }apt-get ${APT_OPTS:+$APT_OPTS }install --reinstall --allow-downgrades --allow-change-held-packages ${debs[*]}"
}


setup_nvim() {
    #nvim_post_install_configuration

    if [[ "$MODE" -eq 1 ]]; then
        exe "sudo apt-get ${APT_OPTS:+$APT_OPTS }remove vim vim-runtime gvim vim-tiny vim-common vim-gui-common"  # no vim pls
        nvim +PlugInstall +qall
    fi

    # YCM installation AFTER the first nvim launch (nvim launch pulls in ycm plugin, among others)!
    #install_YCM

    config_coc  # _instead_ of YCM

    # nvr stuff; you prolly want to install https://github.com/carlocab/tmux-nvr for tmux
    # TODO: is this still relevant? note nvim now supports --remote:  https://neovim.io/doc/user/remote.html
    py_install neovim-remote     # https://github.com/mhinz/neovim-remote
                                 # note no commits since '22; consider/track https://github.com/neovim/neovim/issues/24788 instead

    #py_install pynvim            # https://github.com/neovim/pynvim  # ! now installed via system pkg python3-pynvim
}


# https://github.com/neovide/neovide
#
# !! note our $VISUAL env var is tied to it !!
# alternatives:
# - neovim-qt - Qt5 GUI interface for neovim
install_neovide() {  # rust-based GUI front-end to neovim
    # alternative asset:   neovide.AppImage
    install_bin_from_git -N neovide -n neovide  neovide/neovide 'neovide-linux-x86_64.tar.gz'
}


# https://github.com/helix-editor/helix
# also available in apt repo
#
# see also:
# - alternatives/see also:
#   - kakoune - https://github.com/mawww/kakoune (avail on apt)
#   - zed
# tags: helix editor
install_helix() {
    #install_bin_from_git -N hx helix-editor/helix 'x86_64.AppImage'
    #install_bin_from_git -N hx -n hx  helix-editor/helix '-x86_64-linux.tar.xz'
    install_from_git helix-editor/helix _amd64.deb
}


# https://github.com/zed-industries/zed
# avail as nonverified flatpak: https://flathub.org/en/apps/dev.zed.Zed
#
# installation logic from https://zed.dev/docs/linux#downloading-manually
#   - (see also their own installation script @ https://zed.dev/install.sh)
# - rust, gpu-accel
# - agentic, i.e. integrates nicely w/ opencode et al
#
# - alternatives/see also:
#   - kakoune - https://github.com/mawww/kakoune (avail on apt)
#   - helix
# tags: zed editor
install_zed() {
    local dsk desktop_file_path

    install_from_git -D -d "$BASE_PROGS_DIR" -N zed  zed-industries/zed 'zed-linux-x86_64.tar.gz' || return
    create_link "$BASE_PROGS_DIR/zed/bin/zed" "$HOME/bin/zed"  # just so we can start it from cli

    # install .desktop:
    dsk="$HOME/.local/share/applications"  # i.e. $XDG_DATA_HOME/applications
    is_d -m 'cannot install zed .desktop entry' "$dsk" || return 1
    desktop_file_path="$BASE_PROGS_DIR/zed/share/applications/dev.zed.Zed.desktop"
    is_f -nm 'cannot install zed .desktop entry' "$desktop_file_path" || return 1

    sed -i --follow-symlinks "s|Icon=zed|Icon=$BASE_PROGS_DIR/zed/share/icons/hicolor/512x512/apps/zed.png|g" "$desktop_file_path"
    sed -i --follow-symlinks "s|Exec=zed|Exec=$BASE_PROGS_DIR/zed/bin/zed|g" "$desktop_file_path"
    exe "install -m644 -CT '$desktop_file_path' '$dsk/zed.desktop'" || { err "installing [$desktop_file_path] file failed w/ $?"; return 1; }
}


# TODO: does not work as of '26 -- cannot resolve dl url
install_intellij_toolbox() {
    local url

    url="$(resolve_dl_urls 'https://www.jetbrains.com/toolbox-app/download/download-thanks.html?platform=linux' 'jetbrains-toolbox-[.0-9]+.tar.gz')" || return 1
    install_from_url -D -d "$BASE_PROGS_DIR" jetbrains-toolbox "$url" || return 1
}


# NO plugin config should go here (as it's not guaranteed they've been installed by this time)
# TODO: is this fine? see https://vi.stackexchange.com/questions/46887
nvim_post_install_configuration() {
    local nvim_confdir="$HOME/.config/nvim"
    ensure_d -s '/root/.config' || return 1
    create_link -s "$nvim_confdir" '/root/.config/'  # root should use same conf
}


# building instructions from https://github.com/ycm-core/YouCompleteMe/wiki/Building-Vim-from-source
build_and_install_vim() {
    local tmpdir expected_runtimedir repo ver

    readonly expected_runtimedir='/usr/local/share/vim/vim91'  # path depends on the ./configure --prefix; version can be found in src/version.h file:
                                                               #   #define VIM_VERSION_MAJOR               9
                                                               #   #define VIM_VERSION_MINOR               1
    repo='https://github.com/vim/vim.git'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" vim-our-build && return 2

    # TODO: should this removal only happen in mode=1 (ie full) mode?
    report "removing already installed vim components..."
    exe "sudo apt-get ${APT_OPTS:+$APT_OPTS }remove vim vim-runtime gvim vim-tiny vim-common vim-gui-common vim-nox"

    report "installing vim build dependencies..."
    install_block '
        libncurses5-dev
        libgtk2.0-dev
        libatk1.0-dev
        libcairo2-dev
        libx11-dev
        libxpm-dev
        libxt-dev
        python3-dev
        ruby-dev
        lua5.2
        liblua5.2-dev
        libperl-dev
    ' || { err 'failed to install build deps. abort.'; return 1; }

    tmpdir="$(_clone_tmp vim "$repo")" || return 1
    exe "pushd $tmpdir" || return 1

    report "building vim..."

            # flags for py2 support (note python2 has been deprecated):
            #--enable-pythoninterp=yes \
            #--with-python-config-dir=$python_confdir \
    exe "./configure \
            --with-features=huge \
            --enable-multibyte \
            --enable-rubyinterp=yes \
            --enable-python3interp=yes \
            --with-python3-config-dir=$(python3-config --configdir) \
            --enable-perlinterp=yes \
            --enable-luainterp=yes \
            --enable-gui=gtk2 \
            --enable-cscope \
            --prefix=/usr/local \
    " || { err 'vim configure build phase failed.'; popd; return 1; }

    exe "make VIMRUNTIMEDIR=$expected_runtimedir" || { err 'vim make failed'; popd; return 1; }
    #!(make sure rutimedir is correct; at this moment 74 was)
    create_deb_install_and_store vim || { err; popd; return 1; }  # TODO: remove checkinstall

    exe "popd"
    exe "sudo rm -rf -- '$tmpdir'"
    if ! [[ -d "$expected_runtimedir" ]]; then
        err "[$expected_runtimedir] is not a dir; these match 'vim' under [$(dirname -- "$expected_runtimedir")]:"
        err "$(find "$(dirname -- "$expected_runtimedir")" -maxdepth 1 -mindepth 1 -type d -name 'vim*' -print)"
        return 1
    fi

    add_to_dl_log  vim-our-build "$ver"

    return 0
}

# note the installation bit could be replaced by nvim config:
#  let g:coc_global_extensions = ['coc-json', 'coc-git']
config_coc() {
    if [[ "$MODE" -eq 1 ]]; then
        # TODO: instead of this, maybe we should just track ~/.config/coc/extensions/package.json?; unsure if that will bring the plugins to fresh install, but possibly worth a try;
        #nvim +'CocInstall -sync  coc-snippets coc-tsserver coc-json coc-html coc-css coc-pyright coc-sh coc-clojure|qall'
        nvim +'CocInstall -sync  coc-snippets coc-tsserver coc-json coc-html coc-css coc-pyright coc-sh coc-clojure' +qall
    else
        nvim +CocUpdateSync +qall
    fi
}


# note: instructions & info here: https://github.com/ycm-core/YouCompleteMe#linux-64-bit
# note2: available in deb repo as 'ycmd'
install_YCM() {  # the quick-and-not-dirty install.py way
    local ycm_plugin_root ver

    ycm_plugin_root="$HOME/.config/nvim/bundle/YouCompleteMe"

    # sanity
    if ! [[ -d "$ycm_plugin_root" ]]; then
        err "expected vim plugin YouCompleteMe to be already pulled"
        err "you're either missing (n)vim conf or haven't started vim yet (first start pulls all the plugins)"
        return 1
    fi

    exe "pushd -- $ycm_plugin_root" || return 1
    ver="$(git rev-parse HEAD)"
    is_installed "$ver" YCM && { popd; return 2; }

    # install deps
    install_block '
        build-essential
        cmake
        vim-nox
        python3-dev
    '

    # install YCM
    exe -i 'python3 ./install.py --all' || { popd; return 1; }
    exe popd

    add_to_dl_log  YCM "$ver"
}


# see also a font preview tool that also integrates w/ vifm: https://github.com/sdushantha/fontpreview
#
# consider also https://github.com/whitelynx/artwiz-fonts-wl
# consider also https://github.com/slavfox/Cozette
#
# note pango 1.44+ drops FreeType support, thus losing support for traditional
# BDF/PCF bitmap fonts; eg Terminess Powerline from powerline fonts.
# consider patching yourself: https://www.reddit.com/r/archlinux/comments/f5ciqa/terminus_bitmap_font_with_powerline_symbols/fhyeuws/
#
# https://github.com/dse/bitmapfont2ttf/blob/master/bin/bitmapfont2ttf
# https://gitlab.freedesktop.org/xorg/app/fonttosfnt
#
# TODO: wayland likely doens't support the bitmap glyph notes: https://unix.stackexchange.com/questions/795108
# TODO: set terminus also for vconsole for early boot? e.g. '/etc/vconsole.conf:FONT=ter-u32n'
# Other fonts to look into:
# - TX-02 Berkeley Mono (paid, 75$! https://usgraphics.com/products/berkeley-mono)
# - Typestar OCR
# - Cascadia code
# - Liliex https://github.com/mishamyrt/Lilex
# - MonoLisa (paid, expensive)
#   - Maple Mono is a free alternative: https://github.com/subframe7536/maple-font
# - Hurmit Nerd Font
# - Proggy Vector (https://github.com/bluescan/proggyfonts)
install_fonts() {
    report "installing fonts..."

    # pre-accept the EULA, as otherwise ttf-mscorefonts-installer prompts, or fails in non-interactive mode:
    exe "echo 'ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true' | sudo debconf-set-selections"

    # TODO: many x11 fonts!
    install_block '
        fonts-noto
        fonts-noto-color-emoji
        ttf-mscorefonts-installer
        xfonts-75dpi
        xfonts-75dpi-transcoded
        xfonts-100dpi
        xfonts-100dpi-transcoded
        xfonts-mplus
        xfonts-base
        xbitmaps
        fonts-firacode
        fonts-font-awesome
    '

    # note alternative bitmap font tool to fontforge is bitsnpicas
    # another font editor: https://github.com/bezy-org/bezy
    is_native && install_block 'fontforge gucharmap'

    # https://github.com/ryanoasis/nerd-fonts#option-3-install-script
    install_nerd_fonts() {
        local tmpdir repo ver i json_conf
        local -a fonts

        # `./install.sh list`
        fonts=(
            Hack
            SourceCodePro
            AnonymousPro
            Terminus
            RobotoMono
            Ubuntu
            UbuntuMono
            DejaVuSansMono
            DroidSansMono
            InconsolataGo
            Inconsolata
            Iosevka
        )

        repo='https://github.com/ryanoasis/nerd-fonts'
        ver="$(get_git_sha "$repo")" || return 1  # TODO: better use get_git_tag() ?
        is_installed "$ver" nerd-fonts && return 2

        tmpdir="$(mkt nerd-fonts)"
        exe "curl -fsSL https://raw.githubusercontent.com/ryanoasis/nerd-fonts/master/install.sh -o '$tmpdir/install.sh' && chmod +x '$tmpdir/install.sh'"

        json_conf=$(cat <<EOF
{
  "include": ["base-simple"],
  "mounts": {
    "$tmpdir": "bind",
    "~/.fonts": "ro-bind",
    "{xdg_cache}/fontconfig": "bind-create",
    "{xdg_data}/fonts/NerdFonts": "bind-create"
  }
}
EOF
)
        report 'installing nerd-fonts...'
        for i in "${fonts[@]}"; do
            exe "bb -DM -j '$json_conf' $tmpdir/install.sh install $i" || return 1
        done

        exe "rm -rf -- '$tmpdir'"
        add_to_dl_log  nerd-fonts "$ver"
        return 0
    }

    # https://github.com/powerline/fonts
    # note this is same as 'fonts-powerline' pkg, although at least in 2021 the package didn't work.
    # TODO: there is _some_ discrepancy. when comparing the `fc-list` output, then
    #       the pkg adds '/usr/share/fonts/opentype/PowerlineSymbols.otf',
    #       whereas install.sh installs _bunch_ of fonts in ~/.local/share/fonts,
    #       including 'xos4 Terminess Powerline' we used in ~/.Xresources
    install_powerline_fonts() {
        local tmpdir repo ver

        repo='https://github.com/powerline/fonts'
        ver="$(get_git_sha "$repo")" || return 1
        is_installed "$ver" powerline-fonts && return 2

        tmpdir="$(_clone_tmp powerline-fonts "$repo")" || return 1
        exe "pushd $tmpdir" || return 1
        report "installing powerline-fonts..."
        exe "./install.sh" || return 1

        exe "popd"
        exe "sudo rm -rf -- '$tmpdir'"

        add_to_dl_log  powerline-fonts "$ver"
        return 0
    }

    # https://github.com/stark/siji   (bitmap font icons)
    # TODO: x11! note pcf and bdf formats are ancient and not supported by wayland (https://www.reddit.com/r/swaywm/comments/e1r1r8/no_bitmap_font_support_ever/)
    install_siji() {
        local tmpdir repo ver

        readonly repo='https://github.com/stark/siji'

        ver="$(get_git_sha "$repo")" || return 1
        is_installed "$ver" siji-font && return 2

        tmpdir="$(_clone_tmp siji-font "$repo")" || return 1
        exe "pushd $tmpdir" || return 1

        # by default installs into $HOME/.fonts
        exe "./install.sh" || { err "siji-font install.sh failed with $?"; return 1; }

        exe "popd"
        exe "sudo rm -rf -- '$tmpdir'"

        add_to_dl_log  siji-font "$ver"
        return 0
    }

    # see  https://wiki.archlinux.org/index.php/Font_configuration#Disable_bitmap_fonts
    #
    # to list font families, do `fc-list -f '%{family[0]}\n' | bat`
    #   - or `fc-list : family style | bat`  (not exactly equivalent to above cmd)
    #
    # NOTE: should no longer be needed, as we're now enabling specific bitmap fonts
    #       explicitly in ~/.config/fontconfig/fonts.conf
    enable_bitmap_rendering() {
        local etc_fonts bitmap_no bitmap_yes

        etc_fonts='/etc/fonts/conf.d'
        bitmap_no="$etc_fonts/70-no-bitmaps-except-emoji.conf"
        bitmap_yes='/usr/share/fontconfig/conf.avail/70-yes-bitmaps.conf'

        [[ ! -h "$bitmap_no" ]] || exe "sudo rm -- '$bitmap_no'" || return $?
        [[ ! -f "$bitmap_yes" ]] || create_link -s "$bitmap_yes" "$etc_fonts/"
    }

    #enable_bitmap_rendering; unset enable_bitmap_rendering
    install_nerd_fonts; unset install_nerd_fonts

    #install_block fonts-powerline  # TODO: suspect this pkg contains only the symbols? think that's the case, as
                                    #   fonts-powerline pkg, at least as of '25 (v2.8.4-1), does not install
                                    #   Terminess Powerline (or any other as far as we can tell) font
    #install_powerline_fonts; unset install_powerline_fonts  # note 'fonts-powerline' pkg in apt does not seem to work

    #install_siji; unset install_siji

    # TODO: guess we can't use xset when xserver is not yet running:
    #exe "xset +fp ~/.fonts"
    #exe "mkfontscale ~/.fonts"
    #exe "mkfontdir ~/.fonts"
    #exe "pushd ~/.fonts" || return 1

    ## also install fonts in sub-dirs:
    #for dir in ./* ; do
        #if [[ -d "$dir" ]]; then
            #exe "pushd $dir" || return 1
            #exe "xset +fp $PWD"
            #exe "mkfontscale"
            #exe "mkfontdir"
            #exe "popd"
        #fi
    #done

    #exe "xset fp rehash"
    #exe "fc-cache -fv"
    #exe "popd"
}


#magnus - magnifier app
# majority of packages get installed at this point;
# shellcheck disable=SC2034  # block* arrays are read indirectly via $block_ref
install_from_repo() {
    local block block_ref
    local -A extra_apt_params
    local -A inst_block_params=(
        [block_recommends]='-f'
    )

    local -ar block1_nonwin=(
        #firmware-linux  # bunch of firmware, free & non-free
        smartmontools
        nvme-cli  # https://github.com/linux-nvme/nvme-cli
                  # example commands: `sudo nvme smart-log /dev/nvme0n1`, `sudo nvme error-log /dev/nvme0n1`
        gsmartcontrol  # graphical user interface for smartctl; see also: qdiskinfo, https://github.com/AnalogJ/scrutiny
        #ntfs-3g  # TODO: note ntfs3 is in kernel nowadays, unsure if and when we want to remove ntfs-3g pkg - they're not the same
                  # NOTE: ntfs3 is in kernel, but IIRC unmaintained in '26, whereas the OG ntfs saw more love again in linux 7.1 & .2; see https://www.reddit.com/r/linux/comments/1vqc9wk/linux_kernel_72_has_been_released/p457htw/
        kdeconnect
        #erlang  # avail in mise
        rustup # installs The Rust Programming Language from the official release channels, enabling you to easily switch between stable, beta, and nightly compilers and keep them updated;
               # note we really should use mise for ver management, but even mise uses rustup under the hood, and e.g. Serena requires rustup as well
        #cargo  # Rust package manager; note rustup & cargo pkgs likely conflict! note rustup pkg provides us w/ 'cargo' command
        acpid  # Advanced Configuration and Power Interface event daemon
        lm-sensors  # utilities to read temperature/voltage/fan sensors; https://github.com/hramrach/lm-sensors
        #psensor  # GTK+ application for monitoring hardware sensors; unsure, but maybe x11?
        #xsensors  # xsensors reads data from the libsensors library regarding hardware health such as temperature, voltage and fan speed and displays the information in a digital read-out; https://github.com/Mystro256/xsensors
        hardinfo2  # !! good GUI !!; offers System Information and Benchmark for Linux Systems. https://github.com/hardinfo2/hardinfo2
        mesa-utils  # hardinfo2 suggested pkg: glxinfo is needed to get OpenGL info
        iperf3      # hardinfo2 suggested pkg: used to benchmark internal network speed
        inxi  # full featured system information script (cli); `inxi -e` to see full/expanded report; https://smxi.org/docs/inxi.htm
        lshw  # list hardware; https://github.com/lyonel/lshw
        macchanger  # utility for manipulating the MAC address of network interfaces; https://github.com/alobbs/macchanger
        #nftables  # debian default since Buster!
        firewalld  # nft wrapper; note firewalld writes its own nftables rules from its zone definitions:
                   #   - the public zone with target: default rejects new inbound connections except those listed;
                   #   - replies to your own outgoing connections are always allowed;
                   #   - loopback is always trusted.
                   # `sudo nft list table inet firewalld` to show the generated rules.
        fail2ban
        #udisks2  # D-Bus service to access and manipulate storage devices; https://www.freedesktop.org/wiki/Software/udisks/ ; commented out as it's already a dependency of udiskie we use
        udiskie  # a udisks2 front-end that allows to manage removable media ; https://github.com/coldfix/udiskie
        gir1.2-notify-0.7  # provides notifications for udiskie; currently it's a recommended pkg, not a dependency (https://github.com/coldfix/udiskie/issues/345)
        fwupd  # daemon to allow session software to update device firmware (pulls firmware from LVFS). https://github.com/fwupd/fwupd
        fwupd-signed  # Tools to manage UEFI firmware updates (signed); without it we'd get this err: https://github.com/fwupd/fwupd/wiki/LVFS-Triaged-Issue:-UEFI:-fwupdx64.efi-cannot-be-found
        apparmor-utils  # provides tools such as aa-genprof, aa-enforce, aa-complain and aa-disable
        #apparmor-profiles  # experimental aa profiles
        apparmor-profiles-extra
        apparmor-notify  # utility to display AppArmor denial messages via desktop notifications
        auditd  # user space utilities for storing and searching the audit records generated by the audit subsystem
        systemd-container  # gives us systemd-nspawn command, see https://wiki.debian.org/nspawn
        systemd-zram-generator  # create zram device for swap space
        #systemd-oomd  # userspace out-of-memory (OOM) killer; as alternative, consider https://github.com/rfjakob/earlyoom
                       # `oomctl` to show current config & mem usage
        earlyoom
        # haveged is a entropy daemon using jitter-entropy method to populate entropy pool;
        # some systems might start up slowly as entropy device is starved. see e.g. https://lwn.net/Articles/800509/, https://serverfault.com/a/986327
        # edit: should not be needed, as jitter entropy collecter was introduced
        # already in kernel 5.4: https://wiki.debian.org/BoottimeEntropyStarvation
        #haveged
        #brightnessctl
        ddcutil  # see also: ddccontrol
        ddcui  # GUI for ddcutil
    )
    # old/deprecated block1_nonwin:
    #    ufw - simpler alternative to firewalld
    #    gufw
    #

    # TODO: xorg needs to be pulled into non-win (but still has to be installed for virt!) block:
    # TODO: replace compton w/ picom or ibhagwan/picom? compton seems unmaintained since 2017
    local -ar block1=(
        dkms
        xorg
        #x11-apps  # already a dependecy of xorg
        #xinit  # xinit and startx are programs which facilitate starting an X server, and loading a base X session; already dependency of xorg
        psmisc  # miscellaneous utilities that use the proc FS, e.g. killall & pstree
        #ssh-askpass  # under X, asks user for a passphrase for ssh-add; TODO: x11?
        alsa-utils  # Utilities for configuring and using ALSA, e.g. alsactl, alsamixer, amixer, aplay...
                    # TODO: good candidate for deprecation; some scripts _might_
                    # still depend on amixer
        pipewire
        pipewire-audio  # recommended set of PipeWire packages for a standard audio desktop use
        #pipewire-alsa  # plugin for ALSA applications to output via PipeWire; already a dependency of pipewire-audio
        easyeffects  # Audio effects for PipeWire applications; https://github.com/wwmm/easyeffects; TODO: avail as flatpak
                     # see also: https://github.com/Audio4Linux/JDSP4Linux#readme
        wireplumber
        #pulsemixer  # https://github.com/GeorgeFilipkin/pulsemixer  # last commit in '20
        pasystray  # PulseAudio controller for the system tray; should work w/ pipewire
        pulseaudio-utils  # gives us e.g. pactl cmd
        qpwgraph  # visual representation of which audio devices are connected where; also allows point-and-click connections/configuration; inspired by Jack; https://gitlab.freedesktop.org/rncbc/qpwgraph
                  # other pw tools to keep an eye on: Sonusmix,
        ca-certificates
        aptitude  # ncurses-based cli apt manager; https://wiki.debian.org/Aptitude
        #nala  # another TUI apt frontend; https://gitlab.com/volian/nala
        #gdebi  # GUI local deb file viewer/installer for gnome
        synaptic
        #software-properties-gtk  # GUI frontend for managing distribution and independent software vendor software sources
        apt-file  # command line tool for searching files contained in packages for the APT packaging system;
                  # You can search in which package a file is included or list the contents of a package without installing or fetching it
        command-not-found  # automatically search repos when entering unrecognized command, needs apt-file; installs hook for bash, to use w/ zsh see https://github.com/Freed-Wu/zsh-command-not-found
        apt-show-versions
        unattended-upgrades  # automatic installation of security upgrades
        apt-listchanges  # compare a new version of a package with the one currently installed and show what has been changed; TODO: we haven't provided configuration for it! one example: https://wiki.debian.org/PeriodicUpdates#Get_more_information_about_changes
        apt-listbugs  # retrieves bug reports from the Debian Bug Tracking System and lists them. Especially, it is intended to be invoked before each installation/upgrade by APT
        debsecan  # Debian Security Analyzer - tool to generate a list of vulnerabilities which affect a particular Debian installation.
                  # note it's also dependency for https://github.com/khimaros/debian-hybrid (project that generates automatic higher apt-pins for security updates from unstable)
        sudo  # https://github.com/sudo-project/sudo
        libnotify-bin  # sends desktop notifications to a notification daemon; provides notify-send
        dunst  # notification-daemon; https://dunst-project.org/
        rofi  # supports both x11 & wayland
        picom  # picom is a compositor for X11; https://github.com/yshui/picom ; for wayland consider https://github.com/WayfireWM/wayfire (compiz-like compositor)
        dosfstools  # utilities for making and checking MS-DOS FAT filesystems; https://github.com/dosfstools/dosfstools
        #alien  # convert LSB, Red Hat, Stampede and Slackware Packages into Debian packages
        #checkinstall
        #build-essential  # If you do not plan to build Debian packages, you don't need this package
        #scdoc  # man page generator
        #devscripts  # scripts to make the life of a Debian Package maintainer easier
        #equivs  # tool to create trivial Debian packages. Typically these packages contain only dependency information, but they can also include normal installed files like other packages do
        #cmake
        #ruby
        python3
        python3-dev
        python3-venv  # venv module for python3
        python3-pip
        python-is-python3  # creates /usr/bin/python -> python3 symlink
        pipx  # https://github.com/pypa/pipx
        ipython3  # https://github.com/ipython/ipython (its readme lists other repl alternatives)
        curl
        httpie  # https://httpie.io/ ; CLI, cURL-like tool for humans; development seems to be stalled as of '26; as an alt, see https://github.com/Orange-OpenSource/hurl
        fuse3  # simple interface for userspace programs to export a virtual filesystem to the Linux kernel; https://github.com/libfuse/libfuse/
               # note as of trixie "fuse" package also defaults to fuse3
        libfuse2t64  # old libfuse2 libs; needed for appimage type2
        squashfuse  # FUSE filesystem to mount squashfs archives; e.g. used by our appimage sandbox helper
        #fuseiso  # FUSE module to mount ISO filesystem images
        parallel
        at  # Delayed job execution and batch processing
        progress  # Coreutils Progress Viewer; Linux-and-OSX-Only C command that looks for coreutils basic commands (cp, mv, dd, tar, gzip/gunzip, cat, etc.); https://github.com/Xfennec/progress
        hashdeep
        dconf-cli  # low-level key/value database designed for storing gnome desktop environment settings; https://wiki.gnome.org/Projects/dconf
        dconf-editor  # GUI frontend for dconf (gnome)
        d-spy  # GUI tool to explore and test end-points and interfaces on the System or Session D-Bus
    )

    # for .NET dev, consider also nuget pkg;
    local -ar block2_nonwin=(
        wireshark
        iptraf-ng  # ncurses-based IP LAN monitor that generates various network statistics, including bandwidth; https://github.com/iptraf-ng/iptraf-ng
        rsync
        wireguard
        cloudflare-warp  # clourdflare's warp VPN client; for usage see https://developers.cloudflare.com/warp-client/get-started/linux/
                         # upon the very initial registration, the daily commands will likely be `warp-cli connect`, `warp-cli disconnect`, `warp-cli status`;
                         # note after disconnect the connection might be buggered; in that case `sudo service systemd-resolved restart`
                         # creates warp-svc.service systemd unit
        #tailscale  # note depends on custom apt entry
        gparted  # GNOME partition editor; https://gparted.org/
        gnome-disk-utility  # manage and configure disk drives and media; launch via $ Disks
        gnome-usage  # simple system monitor app for GNOME (cpu, mem, disk space...); launch via $ Usage
        aircrack-ng  # wireless WEP/WPA cracking utilities
        hashcat  # fastest and most advanced password recovery utility
        reaver  # brute force attack tool against Wi-Fi Protected Setup PIN number (WPS); https://github.com/t6x/reaver-wps-fork-t6x
    )
    # removed from above block:
    # -    netdata

    local -ar block2=(
        strace  # system call tracer, i.e. a debugging tool which prints out a trace of all the system calls made by another process/program; https://strace.io/
        net-tools  # includes the important tools for controlling the network subsystem of the Linux kernel.
                   # This includes arp, ifconfig, netstat, rarp, nameif and route
        bind9-dnsutils  # provides dig, nslookup, nsupdate
        dnstracer  # determines where a given Domain Name Server (DNS) gets its information fromfor a given
                   # hostname, and follows the chain of DNS servers back to the authoritative answer
        mtr  # mtr combines the functionality of the 'traceroute' and 'ping' programs in a single network diagnostic tool; GUI; https://www.bitwizard.nl/mtr/
        whois  # whois client
        #sublist3r  # gather subdomains for the domain they are targeting over the network; e.g. `sublist3r -d google.com`; unmaintained since '20
        systemd-timesyncd
        #systemd-resolved  # !! be careful, it's buggy; e.g. see https://github.com/systemd/systemd/issues/21123 https://github.com/systemd/systemd/issues/13432 as pointed out in https://www.reddit.com/r/linux/comments/18kh1r5/im_shocked_that_almost_no_one_is_talking_about/
                           # NOTE: installation requires networking stack restart, see https://forums.debian.net/viewtopic.php?t=163267
                           #       that's why its installation has been moved to preseed
        network-manager
        network-manager-gnome  # provides network-manager-applet and nm-connection-editor;
                               # alternative to nm, consider systemd-networkd
        jq  # https://jqlang.github.io/jq
            # see also go-qo: https://github.com/kiki-ki/go-qo
            # see also jc  # https://github.com/kellyjonbrazil/jc - py program that has number of preconfigured parsers parsing common commands' output to json
        pv  # pv (Pipe Viewer) can be inserted into any normal pipeline between two processes to give a visual indication of how quickly data
            # is passing through, how long it has taken, how near to completion it is, and an estimate of how long it will be until completion
            # https://www.ivarch.com/programs/pv.shtml
        #pup  # jq for html parsing; see: https://github.com/gromgit/pup
              # alternatives: https://github.com/mgdm/htmlq
        crudini  # .ini file manipulation tool
        #lxtask  # GUI task manager for the LXDE
        htop  # https://htop.dev/
        glances  # Curses-based monitoring tool; https://github.com/nicolargo/glances
                 # optionally exposes MCP, see https://github.com/nicolargo/glances#usage-
                 # note by default starts a process in server mode as systemd
                 # daemon; run `glances -c localhost` to connect to it in client mode
        #bpytop  # btop command; https://github.com/aristocratos/bpytop
        iotop  # top-like I/O monitor; handy for answering the question "Why is the disk churning so much?"
        ncdu  # ncurses disk usage viewer
        pydf  # fully colourised df(1)-clone written in Python; https://github.com/garabik/pydf - or perhaps https://salsa.debian.org/salvage-team/pydf/ - see https://github.com/garabik/pydf/issues/9 ??
        duf  # Disk Usage/Free Utility - a better 'df' alternative -- https://github.com/muesli/duf
             # see also dua (https://github.com/Byron/dua-cli)
        dysk  # another df alternative
        nethogs  # small 'net top' tool. Instead of breaking the traffic down per protocol or per subnet,
                 # like most tools do, it groups bandwidth by process; https://github.com/raboof/nethogs
                 # alternatives: - rustnet: https://github.com/domcyrus/rustnet
        #vnstat  # console-based network traffic monitor; keeps a log of daily network traffic for the selected interface
        #nload  # monitors network traffic and bandwidth usage in real time.
        #iftop  # displays bandwidth usage information on an network interface
        #arp-scan  # uses the ARP protocol to discover and fingerprint IP hosts on the local network; https://github.com/royhills/arp-scan
        etherape  # graphical network monitor modeled after etherman. it displays network activity graphically; https://etherape.sourceforge.io/
        tcpdump  # dump the traffic on a network; dump the traffic on a network
        tcpflow  # A program like 'tcpdump' shows a summary of packets seen on the wire, but usually doesn't store the data that's actually being transmitted. In contrast, tcpflow reconstructs the actual data streams and stores each flow in a separate file for later analysis; https://github.com/simsong/tcpflow
        #ngrep  # grep for network traffic; https://github.com/jpr5/ngrep
        #ncat  # reimplementation of Netcat by the NMAP project; https://nmap.org/
        nmap  # list listening ports on given address
        #zenmap  # Nmap frontend
        gping  # ping, but with a graph; https://github.com/orf/gping
        remind
        tkremind
        wyrd  # ncurses-based frontend for remind; https://gitlab.com/wyrd-calendar/wyrd
        taskwarrior  # https://taskwarrior.org/ ; executable is 'task'
        tree
        hyperfine  # cli benchmarking tool; alternatives: - multitime (only avail from sid likely)
        #                                                 - poop (https://github.com/andrewrk/poop); newer than hyperfine, written in zig
        # cpulimit - limit process to % of cpu, not related to nice; e.g. $ cpulimit --limit 50 -i npm run run
        #debian-goodies
        #subversion  # might be used as a dependency, e.g. by zinit plugin (no more - github no longer supports svn)
        git
        tig  # https://github.com/jonas/tig
        git-cola
        gitk  # revision tree visualizer; e.g. git-cola uses it for branch tree visualisation
        git-extras  # extra git commands, e.g. git-ignore, git-setup, git-changelog, git-release, git-effort;  https://github.com/tj/git-extras
        zenity
        #yad  # alternative to zenity
        #gnome-keyring  # currently secret-service provided by kpxc
        #seahorse  # gnome-keyring front-end
        lxpolkit           # provides a D-Bus session bus service that is used to bring up authentication dialogs used for obtaining privileges
                           # NOTE: used to use policykit-1-gnome, but it got removed/dropped from debian, as it's no longer maintained.
                           #
                           # - forum thread https://forums.bunsenlabs.org/viewtopic.php?id=8595&p=2 discusses it:
                           #     - consensus as of May '25 seems to be: lxpolkit, or mate-polit (as latter is gtk3)
                           #         - also said "if xfce-polkit makes it to Trixie in time, might be worth considering."
                           #     - replace w/ lxqt-policykit or lxpolkit or polkit-kde-agent-1 or mate-polkit or ukui-polkit (last seems unmaintained as well)
                           #         - there's also xfce-polkit, but gh repo seen last update 3y ago
                           #         - think lxpolkit is the winner! other suggestion is mate-polkit (in https://forums.bunsenlabs.org/viewtopic.php?id=8595)
                           #           - doesn't mean much, but this upgrader also
                           #             decided on lxpolkit: https://www.reddit.com/r/debian/comments/1ktoa6m/debian_13_upgrade_report/
                           #         - what about polkitd - what does it provicde? text-based, not graphical?
        libsecret-tools  # can be used to store and retrieve passwords for desktop applications; provides us w/ 'secret-tool' cmd for interfacing w/ keyring
        gsimplecal  # https://github.com/dmedvinsky/gsimplecal
        khal  # https://github.com/pimutils/khal - CLI calendar program, able to sync w/ caldav servers through vdirsyncer
        ncal
        vdirsyncer  # synchronizes your calendars and addressbooks between two storages. The most popular
                    # purpose is to synchronize a CalDAV/CardDAV server with a local folder or file
        #calcurse  # calendar and todo list for the console which allows you to keep track of your appointments and everyday tasks; https://calcurse.org/
        #galculator  # https://github.com/galculator/galculator
        speedcrunch  # https://heldercorreia.bitbucket.io/speedcrunch/
        calc  # for cli
        bc
        #bcal  # Bits, bytes and address calculator; https://github.com/jarun/bcal
        atool  # provides aunpack command. instead of atool, consider:
                                                            # - https://github.com/mholt/archives - think this is just a library and requires a front-end, like the 'arc' that's mentioned in the readme?
                                                            # - unar
        file-roller  # archive manager for gnome
        rar
        unrar
        zip
        7zip
        dos2unix  # convert text file line endings between CRLF and LF
        secure-delete  # provides srm, sfill, sswap and sdmem commands; esp. the 'srm' command is useful; similar to wipe & shred
        age  # simple, modern and secure encryption tool; e.g. used by chezmoi
        lxappearance  # TODO: x11
        qt5ct
        #qt5-style-plugins
        qt6ct
        gtk2-engines-pixbuf
        gnome-themes-extra
        gnome-extra-icons
        numix-gtk-theme
        breeze-cursor-theme  # cursor theme set in our gtk & Xresources configs
        numix-icon-theme  # possibly used by bctl config
        papirus-icon-theme  # possibly used by dunst & some of our .desktop files
        #materia-gtk-theme  # TODO: not avail for testing in aug '25
        gtk-3-examples  # provides gtk3-widget-factory command to test gtk3 look-and-feel; note gtk3 is deprecated, support is dropped once gtk5 is released
        gtk-4-examples  # provides gtk4-widget-factory command to test gtk3 look-and-feel
        meld
        at-spi2-core  # at-spi2-core provides core components of GNOME Accessibility;
                      # without it some py apps (eg meld) complain; # TODO: x11 deps??
        pastebinit  # https://github.com/pastebinit/pastebinit
        # to unlock keepassxc at login via keyring, see https://github.com/keepassxreboot/keepassxc/issues/1267#issuecomment-398033268 (or https://github.com/keepassxreboot/keepassxc/issues/1404#issuecomment-551267244)
        # a user also created a gist (from comment https://github.com/keepassxreboot/keepassxc/issues/1404#issuecomment-675059733): https://gist.github.com/innerand/405025e7fbae1b270025666418655d8b
        # note this won't work if we're using KPXC _as_ the secret service provider.
        # for that PAM integration is needed, but KPXC project is not really
        # interested in taking care of one, so alternatives have emerged: https://github.com/sumwale/keepassxc-unlock
        keepassxc-full
        ssh-agent-filter  # filtering proxy for ssh-agent; likely used by our bwrap/bubblebox sandboxes
        pwgen  # provides pwgen binary, e.g. `pwgen -s 40 1`
        gnupg
        dirmngr  # server for managing and downloading OpenPGP and X.509 certificates, as well as updates and status signals related to those certificates;
                 # used for network access by gpg, gpgsm, and dirmngr-client, among other tools
        #direnv  # commented out as it might conflict w/ mise: https://mise.jdx.dev/direnv.html
        bash-completion  # extra bash completions; https://github.com/scop/bash-completion
        bats  # bash tests  # https://github.com/bats-core/bats-core
        expect  # tool for automating interactive applications according to a script
        #tk  # allows wrapping interactive applications in X11 GUIs; complements 'expect'; TODO: x11
    )


    # fyi:
        #- [gnome-keyring???-installi vaid siis, kui mingi jama]
        #- !! gksu no moar recommended; pkexec advised; to use pkexec, you need to define its
        #     action in /usr/share/polkit-1/actions.

        # socat for mopidy+ncmpcpp visualisation, communicating w/ bctld;

    local -ar block3_nonwin=(
        #spotify-client
        #mopidy
        playerctl  # cli utility and library for controlling media players that implement the MPRIS D-Bus Interface Specification.
                   # Compatible players include audacious, cmus, mopidy, mpd, mpv, quod libet, rhythmbox, spotify, and vlc; https://github.com/altdesktop/playerctl
                   # note last commit is from '21
        socat
        #yt-dlp  # dl vids from yt & other sites; https://github.com/yt-dlp/yt-dlp
                 # note we're installing it via git/pypi now as the project moves rather fast
        mpc  # cli tool to interface MPD; https://github.com/MusicPlayerDaemon/mpc
        ncmpc  # text-mode client for MPD; https://github.com/MusicPlayerDaemon/ncmpc
        ncmpcpp  # ncurses-based client for MPD; https://github.com/ncmpcpp/ncmpcpp ; see also rmpc
        #audacity  # TODO: there was a takeover by muse group, see https://hackaday.com/2021/07/13/muse-group-continues-tone-deaf-handling-of-audacity/
                   # was forked, see https://codeberg.org/tenacityteam/tenacity
        #smplayer  # front-end for MPlayer and mpv
        mpv  # video player based on MPlayer/mplayer2; https://mpv.io/
        streamlink  # CLI utility which pipes video streams from various services into a video player; see also streamlink-twitch-gui that builds on this
        kdenlive  # video editor; TODO: avail as flatpak
                  # alternatives: pitivi (gnome)
        frei0r-plugins  # https://github.com/dyne/frei0r ; collection of free and open source video effects plugins
        gimp  # TODO: avail as flatpak
        xss-lock  # TODO: x11! note xss-lock is preferred, as it also triggers on system suspend
        xsecurelock  # TODO: x11
        #filezilla
        #transmission
        #transmission-remote-cli
        #transmission-remote-gtk
        etckeeper  # TODO: configure
    )

    local -ar block3=(
        firefox/unstable  # TODO: avail as flatpak (does native messaging work tho?); also can pull binaries from mozilla. see https://wiki.debian.org/Firefox#From_Mozilla_binaries
        profile-sync-daemon  # pseudo-daemon designed to manage your browsers profile in tmpfs and periodically sync it back to disk.
                             # to detect config updates/changes, do  $ vimdiff /usr/share/psd/psd.conf $XDG_CONFIG_HOME/psd/psd.conf
        buku  # CLI bookmark manager; https://github.com/jarun/Buku
        chromium
        chromium-sandbox  # TODO: document what's this about
        rxvt-unicode  # https://cvs.schmorp.de/rxvt-unicode/
        colortest-python  # https://github.com/eikenb/terminal-colors ; try options --rgb , -o , -n
        zathura  # https://github.com/pwmt/zathura
        xournalpp
        #pdfarranger  # merge, split, rotate, cropt, rearrange pdf documents/pages; https://github.com/pdfarranger/pdfarranger
        #bookletimposer  # pdf document imposition; https://kjo.herbesfolles.org/bookletimposer
        # for other pdf editors, see also onlyoffice
        #foliate  # ebook reader; alternatives: https://github.com/bugzmanov/bookokrat
        pandoc  # Universal markup converter; used as dependency by some other services
        procyon-decompiler  # https://github.com/mstrobel/procyon - java decompiler; used as dependency, eg. by lessopen to view .class files
        #mupdf  # more featureful pdf viewer; https://github.com/ArtifexSoftware/mupdf
        feh  # TODO x11; TODO: wallpaper_changer.sh dependency; https://github.com/derf/feh (mirror)
        nsxiv  # TODO: x11; # TODO: consider [imv] that supports both wayland & x11
        geeqie  # GTK-based image/gallery viewer; avail as flatpak; https://www.geeqie.org/
        gthumb  # gnome image viewer; avail as flatpak; alternatives: https://flathub.org/en/apps/org.kde.koko,
        libglib2.0-bin  # gives us `gsettings` command, among others
        pkgconf  # gives us `pkg-config` command, e.g. `pkg-config --variable=completionsdir bash-completion`
        imagemagick
        inkscape  # vector-based drawing program; can also erease text from pdf;  # TODO: avail as flatpak; alternatives:
                                                                                        # graphite (for raster AND vector)
                                                                                        # krita - raster/illustration
                                                                                        # affinity - raster,vector,photo editor, not FOSS
        mat2  # metadata anonymisation toolkit; https://github.com/jvoisin/mat2
        chafa  # image-to-text converter, i.e. images in terminals
        xsel  # TODO: x11
        wmctrl  # CLI tool to interact with an EWMH/NetWM compatible X Window Manager; TODO: x11; wayland alternative might be wlrctl
        polybar  # TODO: x11
        xdotool  # TODO: x11 - way not work w/ xwayland! !!! our screenshot.sh depends on it as of '25;  # https://github.com/jordansissel/xdotool/
        #python3-xlib  # pure Python 3 implementation of the X11 protocol;  TODO: x11;  https://github.com/python-xlib/python-xlib
        nushell
        shellcheck
        #ranger  # CLI File Manager with VI Key Bindings;  https://ranger.github.io/
        vifm  # alternatives: yazi
        fastfetch  # screenshot tool
        maim  # TODO: x11!  - screenshot.sh depends on it; one wayland alternative: grim: https://gitlab.freedesktop.org/emersion/grim ; see https://github.com/naelstrof/maim/issues/67#issuecomment-974622572 for usage
        slop  # needed for our screenshooter script; TODO: x11
        #flameshot  # https://github.com/flameshot-org/flameshot ; x11? looks like there's _some_ wayland support there; also avail as flatpak
        ffmpeg
        ffmpegthumbnailer  # lightweight video thumbnailer that can be used by file managers to create thumbnails for your video files;  https://github.com/dirkvdb/ffmpegthumbnailer
        vokoscreen-ng  # https://github.com/vkohaupt/vokoscreenNG  # TODO: avail as flatpak; alternatives: Kooha (flatpak),
        #peek  # simple partial screen recorder. It is optimized for generating animated GIFs; https://github.com/phw/peek  TODO: x11! only runs in gnome shell wayland session via XWayland; works fine under x11/gtk3, but wayland is iffy. DEPRECATED/abandoned
        #cheese  # webcam/camera tester; https://wiki.gnome.org/Apps/Cheese -- archived/deprecated, might've been deprecated by gnome's snapshot:  flatpak install flathub org.gnome.Snapshot or apt pkg gnome-snapshot
                 # other alternatives: guvcview, kamoso, webcamoid
        #screenkey  # displays used keys; TODO: x11
        mediainfo  # utility used for retrieving technical information and other metadata about audio or video files; https://mediaarea.net/en/MediaInfo
        #screenruler  # gnome; display a ruler on screen which allows you to measure the other objects that you've there
        lynx  # terminal web browser;
        elinks  # terminal web browser; has tabs! https://github.com/rkd77/elinks/
        #links2  # terminal+GUI web browser; TODO: x11?!
        #w3m  # another CLI web browser; belive it's unmaintained from ~ '23
        tmux
        neovim
        python3-pynvim  # Python3 library for scripting Neovim processes through its msgpack-rpc API; https://github.com/neovim/pynvim
        libxml2-utils  # provides xmllint, a tool for validating and reformatting XML documents, and xmlcatalog, a tool to parse and manipulate XML or SGML catalog files
        pidgin
        weechat  # like irssi but better; https://weechat.org/
        #bitlbee  # IRC to other chat networks gateway; http://www.bitlbee.org/
        #bitlbee-libpurple  # This package contains a version of BitlBee that uses the libpurple instant messaging library instead of built-in code, which adds support for more IM protocols (all protocols supported by Pidgin/Finch)
        purple-discord  # libpurple/Pidgin plugin for Discord
        #nheko  # Qt-based chat client for Matrix  # TODO: avail as flatpak
        signal-desktop
        #signald  # note this doesn't come from debian repos; no longer maintained as of '25; use https://github.com/AsamK/signal-cli instead
        #lxrandr  # GUI application for the Lightweight X11 Desktop Environment (LXDE); TODO: x11!
        arandr  # visual front end for XRandR; TODO: x11
        #wlr-randr  # arandr for wayland; https://gitlab.freedesktop.org/emersion/wlr-randr
        autorandr  # TODO: x11; https://github.com/phillipberndt/autorandr
        copyq  # TODO: avail as flatpak; notable alternatives: - https://github.com/NiffirgkcaJ/all-in-one-clipboard - for gnome shell
                                                             # - https://github.com/savedra1/clipse - nice TUI manager
        copyq-plugins
        qt6-image-formats-plugins  # contains plugins for adding support for ICNS, MNG, TGA, TIFF, WBMP and WEBP image formats; see https://github.com/hluk/CopyQ/issues/3661
                                   # we need it for webp support in copyq
        msmtp-mta  # msmtp is an SMTP client that can be used to send mails from Mutt and probably other
                   # MUAs (mail user agents)  # This package is compiled with SASL and TLS/SSL support
        #thunderbird  # TODO: avail as flatpak; alternatives: betterbird
        neomutt  # alternatives: aerc, alot (TUI MUA for notmuch), astroid (GUI MUA for notmuch), meli: https://meli-email.org
        notmuch  # mail indexer/tagger
        afew  # Tagging script for notmuch mail
        abook  # ncurses address book application; to be used w/ mutt
        khard  # address book for the Linux console; It creates, reads, modifies and removes vCard address book entries at your local machine. Khard is also compatible w/ mutt
        isync  # mbsync/isync is a command line application which synchronizes mailboxes; https://isync.sourceforge.io/
               # alternatives: getmail6, lieer (for gmail only),
        lieer  # email-fetching, sending, and two-way tag synchronization between notmuch and GMail
        urlview  # utility used to extract URL from text files, especially from mail messages in order to launch some browser to view them (eg mutt); its config is in $HOME/; https://sr.ht/~nabijaczleweli/urlview-ng/
                 # alternatives: urlscan
        urlscan  # slightly better alternative to urlview. likely used by our mutt config.
                 # one advantage over urlview is it handles long urls better
        translate-shell  # cli translator powered by Google Translate (and others); https://github.com/soimort/translate-shell # TODO: also avail via docker
                         # last commit '24
        shfmt  # A shell parser, formatter, and interpreter with bash and zsh support; https://github.com/mvdan/sh
        ruff  # fast python linter & formatter; https://github.com/astral-sh/ruff
    )
    # old/deprecated block3:
    #         spacefm-gtk3
    #         kazam (doesn't play well w/ i3)
    #

    local -ar block4_nonwin=(
        adb  # https://developer.android.com/tools/releases/platform-tools
    )

    local -ar block4=(
        colorized-logs  # Some tools like gcc, dmesg, grep --color, colordiff, ccze, etc can enhance their output with color, making reading a lot more pleasant.
                        # You can usually view that only on your terminal or with "less -R"; https://github.com/kilobyte/colorized-logs
        highlight  # syntax highlighting; https://gitlab.com/saalen/highlight
        python3-pygments  # syntax highlighting in py
        ugrep  # Universal grep: ultra fast searcher of file systems, text and binary files, source code, archives, compressed files, documents, and more; https://github.com/Genivia/ugrep/
        gawk  # gnu awk
        plocate  # updatedb generates an index of files and directories. GNU locate can be used to quickly query this index
        fzy  # different fuzzy finder take than fzf (faster, possibly better results); https://github.com/jhawthorn/fzy
        figlet  # creates large ascii characters out of ordinary screen characters
        cowsay
        #cowsay-off  # offensive
        #toilet  # prints text using large characters made of smaller characters
        #lolcat  # like cat, but colours it;  https://github.com/busyloop/lolcat
        xplanet  # renders an image of a planet into an X window or a file; TODO: x11
        xplanet-images  # includes some map files that can be used with xplanet; TODO: x11
        #redshift  # TODO: x11!
        gammastep  # redshift alternative: https://gitlab.com/chinstrap/gammastep ; should support _some_ (wlroots) wayland as well
        geoclue-2.0  # D-Bus geoinformation service. The goal of the Geoclue project is to make creating location-aware applications as simple as possible; https://gitlab.freedesktop.org/geoclue/geoclue/
        podman
        podman-docker  # installs a Docker-compatible CLI interface
        docker-compose
        aardvark-dns  # required for inter-container DNS resolution; it's a recommended pkg for netavark, which itself is a dependency for podman;
                      # if podman dns is hecked, make sure `podman info --debug -f=json | jq .host.networkBackendInfo.dns.package` is set and not "Unknown"/null/etc
        uidmap  # needed to run podman containers as non-root; note it's also a recommended pkg for podman; see https://forum.openmediavault.org/index.php?thread/42841-podman-seams-to-miss-uidmap/
        passt   # needed for non-root podman container networking; note it's also a recommended pkg for podman;
        #buildah  # OCI image build tool; kind of alternative to dockerfiles, see https://github.com/containers/buildah#example
        # slirp4netns   # fills similar needs to passt/pasta, but is older; also recommended pkg for podman
        criu  # utilities to checkpoint and restore processes in userspace; It can freeze a running container (or an individual application) and checkpoint its state to disk
        mitmproxy  # SSL-capable man-in-the-middle HTTP proxy; https://github.com/mitmproxy/mitmproxy
                   # see also its web interface: mitmweb
        #charles-proxy5  # note also avail as tarball @ https://www.charlesproxy.com/download/
        tofu
        gh  # github cli; either from debian or github's own repo; https://github.com/cli/cli
        tealdeer  # rust-based tl;dr client (provides `tldr` cmd)  # https://github.com/tealdeer-rs/tealdeer/
                  # see also: https://github.com/tldr-pages/tlrc
    )
    # old/deprecated block4:


    # some odd libraries
    local -ar block5=(
        libjson-perl  # module for manipulating JSON-formatted data
    )

    local -ar block_recommends=(
        sbuild
    )


    local -a blocks
    is_native && blocks=(block1_nonwin block2_nonwin block3_nonwin block4_nonwin)
    blocks+=(block1 block2 block3 block4 block5 block_recommends)

    exe 'sudo apt-get --yes update'
    for block in "${blocks[@]}"; do
        block_ref="${block}[*]"
        if ! install_block ${inst_block_params[$block]} "${!block_ref}" "${extra_apt_params[$block]}"; then
            err "install_block() [$block] failed to install, see the logs"
            confirm -d Y "continue with setup? answering no will exit script" || exit 1
        fi
    done


    # TODO: replace virtualbox by KVM & https://virt-manager.org/ - https://wiki.debian.org/KVM
    #
    # Note alternatively could install vbox from oracle repos, see https://www.virtualbox.org/wiki/Linux_Downloads
    #
    # another alternatives:
    # - https://flathub.org/apps/org.gnome.Boxes
    # - https://github.com/firecracker-microvm/firecracker/
    #   - similar to firecracker, see also https://www.qemu.org/docs/master/system/i386/microvm.html
    if [[ "$PROFILE" == work ]]; then
        true
        #if is_native; then
            #install_block '
                #remmina
                #samba-common-bin
                #smbclient

                #virtualbox
                #virtualbox-dkms
                #virtualbox-qt
            #'
        #fi

        #install_block '
            #ruby-dev
        #'

        # remmina is remote desktop for windows; rdesktop, remote vnc; TODO: avail as flatpak
    fi

    if is_virtualbox; then
        install_vbox_guest
    fi
}


# https://wiki.debian.org/KVM
# - note libvirtd is the daemon process, separate from clients.
# - possible clients:
#   - virsh (cli)
#   - boxes (gnome app)
#   - virt-viewer (display client)
#   - virt-manager (gui manager)
#   - see all @ https://wiki.archlinux.org/title/Libvirt#Client
#
# commands:
# - list vms:
#   virsh list --all
# - list networks: `virsh --connect "qemu:///system" net-list --all`
#   - as opposed to session mode daemon 'qemu:///session'
# - start net: `virsh --connect "qemu:///system" net-start default`
#
# collection of relevant scripts: https://github.com/sej7278/virt-installs
# - to inject debian preseed file: https://github.com/sej7278/virt-installs/blob/master/preseed_deb10/debian10_preseed.sh
#
# TODO: at least the GUI virt-manager is buggy:
# - not able to read image files: https://unix.stackexchange.com/questions/796179/unable-to-create-libvirt-domain-persmission-denied-reading-os-iso
# - also deleting snapshots fail. and when we delete the whole domain/vm, then
#   they're gone in virt-manager, but files are still at /var/lib/libvirt/images/ !!!
# - if you get error [Requested operation is not valid: network 'default' is not active],
#   see https://blog.programster.org/kvm-missing-default-network
# TODO2: do we need to add us to 'kvm' group as well or not? at least debian page doesn't mention it
install_kvm() {
    # virt-install - cli utils to create & edit virt machines
    install_block -f '
        qemu-system
        libvirt-daemon-system
        virt-install
        virt-manager
        virt-viewer
    '

    add_to_group  libvirt  # in order to manage root virtual machines as a regular user (i.e. w/ the `--connect "qemu:///system"`opt)
    exe 'sudo virsh net-autostart default'  # make sure the default system NAT network is started
                                            # at boot (can also be done in virt-manager GUI: Edit →
                                            # Connection Details → Virtual Networks → default, then tick “On Boot”)
    # ...and also start it now, as autostart only applies from next boot; note net-start errors if already active:
    sudo virsh net-list --name | grep -qx default || exe 'sudo virsh net-start default'
}


# note FP populates /var/lib/flatpak/exports/bin
install_from_flatpak() {
    # https://flathub.org/apps/com.github.PintaProject.Pinta
    fp_install 'com.github.PintaProject.Pinta'

    # https://flathub.org/apps/engineer.atlas.Nyxt
    # https://github.com/atlas-engineer/nyxt
    # web browser written in LISP
    # see also:
    # - https://github.com/fanglingsu/vimb
    # - https://github.com/qutebrowser/qutebrowser
    # - ladybird browser that's WIP: https://ladybird.org/#news
    fp_install 'engineer.atlas.Nyxt'

    # https://github.com/saivert/pwvucontrol
    fp_install 'com.saivert.pwvucontrol'

    # https://flathub.org/apps/com.discordapp.Discord
    #fp_install 'com.discordapp.Discord'

    # https://flathub.org/apps/dev.vencord.Vesktop
    # alternative discord client
    # fyi there's also native .deb & appimage
    # for config/tips, see https://vesktop.dev/wiki/linux/tips/
    #fp_install 'dev.vencord.Vesktop'

    # https://flathub.org/en/apps/org.equicord.equibop
    # fork of vesktop (alternative discord client)
    # for config/tips, see https://vesktop.dev/wiki/linux/tips/
    fp_install 'org.equicord.equibop'

    # https://flathub.org/apps/org.telegram.desktop
    fp_install 'org.telegram.desktop'

    # https://flathub.org/apps/org.libreoffice.LibreOffice
    fp_install 'org.libreoffice.LibreOffice'

    # https://flathub.org/apps/org.localsend.localsend_app
    fp_install 'org.localsend.localsend_app'

    # thunderbird fork
    # https://flathub.org/en/apps/eu.betterbird.Betterbird
    #fp_install 'eu.betterbird.Betterbird'

    # https://flathub.org/en/apps/com.usebruno.Bruno
    fp_install 'com.usebruno.Bruno'

    # https://flathub.org/en/apps/com.getpostman.Postman
    #fp_install 'com.getpostman.Postman' flathub-main

    # https://flathub.org/en/apps/org.gnome.Logs
    # GUI systemd journal log viewer
    fp_install 'org.gnome.Logs'

    # https://flathub.org/en/apps/io.podman_desktop.PodmanDesktop
    fp_install 'io.podman_desktop.PodmanDesktop'

    # ######################################
    # other projects to consider:
    # ######################################

    # screen recorder:
    # https://flathub.org/en/apps/io.github.seadve.Kooha

    # podman manager:
    # https://flathub.org/en/apps/com.github.marhkb.Pods

    # look up guitar chords:
    # https://flathub.org/en/apps/dev.bragefuglseth.Fretboard

    # turn any Linux device (including mobile devices) into a second monitor:
    # https://flathub.org/en/apps/eu.nokun.MirrorHall

    # GUI git client (think gitkraken):
    # https://flathub.org/en/apps/io.github.pol_rivero.github-desktop-plus

    # another git GUI client:
    # https://flathub.org/en/apps/org.gnome.gitg

    # (web app) pentest tool:
    # https://flathub.org/en/apps/org.zaproxy.ZAP

    # listen to your microphone:
    # https://flathub.org/en/apps/it.mijorus.whisper

    # network scanner - discover devices on your network:
    # https://flathub.org/en/apps/io.github.zingytomato.netpeek

    # speed reading software:
    # https://flathub.org/en/apps/com.github.Darazaki.Spedread

    # gnome calendar:
    # https://flathub.org/en/apps/org.gnome.Calendar

    # gnome weather:
    # https://flathub.org/en/apps/org.gnome.Weather

    # cryptomator:
    # https://flathub.org/en/apps/org.cryptomator.Cryptomator

    # multi-touch gestures:
    # https://flathub.org/en/apps/com.github.joseexposito.touche

    # simple docker container manager:
    # https://flathub.org/en/apps/com.github.sdv43.whaler

    # GUI speedtest client for librespeed:
    # https://flathub.org/en/apps/xyz.ketok.Speedtest

    # KDE calculator:
    # https://flathub.org/en/apps/org.kde.kcalc

    # flatpak manager, doing things like:
    # - change versions
    # - see current app user data
    # - take snapshots of app user data
    # https://flathub.org/en/apps/io.github.flattool.Warehouse

    # system resource utilization visualizer:
    # https://flathub.org/en/apps/net.nokyan.Resources

    # get rid of the residue left on your system by uninstalled Flatpaks:
    # https://flathub.org/en/apps/io.github.giantpinkrobots.flatsweep
}

# install/update the guest-utils/guest-additions.
#
# note it's preferrable to do it this way as opposed to installing
# {virtualbox-guest-utils virtualbox-guest-x11} packages from apt, as additions
# are rather related to vbox version, so better use the one that's shipped w/ it.
#
# !! make sure guest additions CD is inserted: @ host: Devices->Insert Guest Additions CD...
#
# see https://www.virtualbox.org/manual/ch04.html#additions-linux
#
# returns 2 if additions' version is already installed
install_vbox_guest() {
    local tmp_mount bin label e

    tmp_mount="$TMP_DIR/cdrom-mount-tmp-$RANDOM"
    bin="$tmp_mount/VBoxLinuxAdditions.run"

    is_virtualbox || return 0
    install_block 'virtualbox-guest-dkms' || return 1

    ensure_d "$tmp_mount" || return 1
    exe "sudo mount /dev/cdrom $tmp_mount" || { err "mounting guest-utils from /dev/cdrom to [$tmp_mount] failed w/ $? - is image mounted in vbox and in expected (likely first) slot?"; return 1; }
    [[ -x "$bin" ]] || { err "[$bin] not an executable file"; exe "sudo umount $tmp_mount"; return 1; }
    label="$(grep --text -Po '^label=.\K.*(?="$)' "$bin")"  # or grep for 'INSTALLATION_VER'?

    if ! is_single "$label"; then
        err "found vbox additions ver was unexpected: [$label]; will continue w/ installation"
    elif is_installed "$label" vbox-guest-additions; then
        exe "sudo umount $tmp_mount"
        return 2
    fi

    # append '--nox11' if installing in non-gui system:
    exe -c 0,2 "sudo sh $bin" || { err "looks like [sh $bin] failed w/ $?"; e=1; }  # TODO: what does exit code 2 denote?
    exe "sudo umount $tmp_mount" || err "unmounting cdrom from [$tmp_mount] failed w/ $?"

    [[ -n "$e" ]] && return 1
    is_single "$label" && add_to_dl_log "vbox-guest-additions" "$label"
    return 0
}


install_gpu_drivers() {
    local disp

    # TODO: consider  lspci -vnn | grep VGA | grep -i nvidia|AMD
    disp="$(sudo lshw | grep -iA 5 'display')"

    if grep -Eq 'vendor.*NVIDIA' <<< "$disp"; then
        install_nvidia
    elif grep -Eq 'vendor.*AMD' <<< "$disp"; then
        install_amd_gpu
    else
        err "!! could not detect our GPU vendor -- if no DGPU, all good, otherwise need to fix !!"
        return 1
    fi
}


# offers to install nvidia drivers, if NVIDIA card is detected.
#
# in order to reinstall the dkms part, purge nvidia-driver and then reinstall.
#
# - Note if you see some flickering, it might be caused by compton and its settings.
#   eg based on info from https://github.com/chjj/compton/issues/152,
#    set glx-swap-method to 1;
# - also, you might want to select 'Force Full Composition Pipeline' from
#   nvidia-settings -> x server Disp Conf -> Advanced... -> tick the box
# - you might also consider enabling/disabling KMS: https://wiki.archlinux.org/index.php/kernel_mode_setting
#
# https://wiki.debian.org/NvidiaGraphicsDrivers
# TODO: add logic to detect & configure nvidia Optimus, also described in abovementioned link
install_nvidia() {
    if confirm -d N "we seem to have NVIDIA card; want to install nvidia drivers?"; then  # TODO: should we default to _not_ installing in non-interactive mode?
        # TODO: also/instead install  nvidia-detect and install the driver it suggests?
        report "installing NVIDIA drivers..."
        install_block 'nvidia-driver firmware-misc-nonfree'
        #exe "sudo nvidia-xconfig"  # not required as of Stretch
        return $?
    else
        report "we chose not to install nvidia drivers..."
    fi
}


# offers to install AMD drivers, if card is detected.
# note run radeontop to monitor AMD card usage
#
# https://wiki.debian.org/AtiHowTo
install_amd_gpu() {
    if confirm -d N "we seem to have AMD card; want to install AMD drivers?"; then  # TODO: should we default to _not_ installing in non-interactive mode?
        report "installing AMD drivers & firmware & other relevant tools..."
        # TODO: x11!:
        install_block 'firmware-amd-graphics libgl1-mesa-dri libglx-mesa0 mesa-vulkan-drivers xserver-xorg-video-amdgpu radeontop lm-sensors fancontrol'
        return $?
    else
        report "we chose not to install AMD drivers..."
    fi

    # TODO: see https://wiki.archlinux.org/title/Variable_refresh_rate#Enable_on_AMDGPU
    #       esp. VariableRefresh & AsyncFlipSecondaries options
    #       - not sure when/if to enable it though...
    if is_x; then
        true  # TODO set up the opts?
    fi
}


# install cpu microcode patches; mostly security-related implications
install_cpu_microcode_pkg() {
    if is_intel_cpu; then
        # see https://github.com/intel/Intel-Linux-Processor-Microcode-Data-Files
        install_block  intel-microcode
    elif is_amd_cpu; then
        install_block  amd64-microcode
    else
        err "!! could not detect our cpu vendor !!"
        return 1
    fi
}


# https://github.com/kdave/btrfsmaintenance
# - timers are configured per /etc/default/btrfsmaintenance by btrfsmaintenance-refresh.service:
#   it enables the timers whose period isn't 'none' (defaults: scrub monthly, balance weekly
#   w/ low usage filters, defrag & trim none); the .path unit re-runs it whenever conf changes.
# - see timers:  `systemctl list-timers 'btrfs-*'`
_setup_btrfsmaintenance() {
    local conf='/etc/default/btrfsmaintenance'

    is_f -nm 'cannot configure btrfsmaintenance' "$conf" || return 1
    # scrub all mounted btrfs filesystems, not only /:
    exe "sudo sed -i --follow-symlinks 's/^BTRFS_SCRUB_MOUNTPOINTS=.*/BTRFS_SCRUB_MOUNTPOINTS=\"auto\"/' '$conf'" || return 1
    exe 'sudo systemctl enable --now btrfsmaintenance-refresh.path' || return 1
    exe 'sudo systemctl start btrfsmaintenance-refresh.service'
}


# read https://wiki.debian.org/Btrfs, especially 'Recommendations'
# commands:
# - btrfs dev stats /btrfs_mountpoint
#   - overview of all devices in pool, statuses etc
# - btrfs su list /
# - btrfs filesystem usage /
setup_btrfs() {
    if is_btrfs; then
        install_block 'btrfsmaintenance btrfs-progs' && _setup_btrfsmaintenance
        _setup_snapper && _setup_snapper_sdboot
    else
        true # TODO: verify we don't leave in some btrfs-specifics!
    fi
}


# this applies to `docker` front-end command, doesn't matter what the actual backend is
install_docker_shell_completion() {
    install_from_url -Ad "$BASH_COMPLETIONS" docker.bash  'https://raw.githubusercontent.com/docker/cli/refs/heads/master/contrib/completion/bash/docker'
    install_from_url -Ad "$ZSH_COMPLETIONS"  _docker      'https://raw.githubusercontent.com/docker/cli/refs/heads/master/contrib/completion/zsh/_docker'
}


# rootless tutorial: https://github.com/containers/podman/blob/main/docs/tutorials/rootless_tutorial.md
# alternatives:
# - containerd + nerdctl
setup_podman() {
    local i
    is_d -m 'is podman even installed?' /etc/containers || return 1

    # touch file to avoid this msg printed to stdout whenever we use `docker` command:
    # > Emulate Docker CLI using podman. Create /etc/containers/nodocker to quiet msg.
    [[ -e /etc/containers/nodocker ]] || exe 'sudo touch /etc/containers/nodocker'

    exe 'systemctl --user enable --now podman.socket'  # create the podman.sock under $XDG_RUNTIME_DIR;
                                                       # e.g. required for testcontainers: see https://golang.testcontainers.org/system_requirements/using_podman/#podman-socket-activation
    install_docker_shell_completion

    # by default `podman login` stores auth.json in $XDG_RUNTIME_DIR, meaning it's ephemeral;
    # remember this file location is referenced from our sandbox et al.
    i="$HOME/.config/containers/auth.json"
    if ! [[ -s "$i" ]]; then
        define_secret || return 1
        podman login --authfile "$i" -u layr --password-stdin \
            < <(keepassxc-cli show -q --attributes password -- "$KPXC_DB" Docker <<< "$KPXC_PASS") docker.io || { err 'docker login failed'; return 1; }
    fi

    return 0  # atm not using btrfs storage driver, as it's not really recommended/used by the devs themselves
    #################################################

    # shellcheck disable=SC2034  # user_storage is referenced in commented-out logic below
    local conf user_conf user_storage
    conf='/etc/containers/storage.conf'
    user_conf="$HOME/.config/containers/storage.conf"
    #user_storage="/var/lib/containers/user-storage/$USER"

    #is_f -m 'is podman installed?' "$conf" || return 1  # doesn't exist by default

    # by default rootless storage is @ $XDG_DATA_HOME/containers/storage
    # change it, e.g. to benefit from a nocow dir:
    # from https://access.redhat.com/solutions/7007159
    #exe "sudo crudini --set '$conf' storage rootless_storage_path '\"/var/lib/containers/user-storage/\$USER'\"" || return 1  # <-- do not expand $USER!
    #ensure_d -s "$user_storage" || return 1
    #exe "sudo chown $USER:$USER '$user_storage'"  # TODO broken, as write permission should be given to entire /var/lib... dir path

    if is_btrfs; then
        if grep -qF btrfs "$conf"; then
            report "[btrfs] found in [$conf], assuming we're already set up..."
        else
            # podman-system-reset needs to be ran before changing certain conf items (e.g. storage.conf): https://docs.podman.io/en/latest/markdown/podman-system-reset.1.html
            exe 'podman system reset'  # for rootless
            exe 'sudo podman system reset'  # for root

            exe "sudo crudini --set '$conf' storage driver btrfs" || return 1
            ensure_d "$(dirname -- "$user_conf")" || return 1
            exe "crudini --set '$user_conf' storage driver btrfs"
        fi
    elif grep -iqF btrfs "$conf" "$user_conf"; then
        err "[btrfs] in podman storage.conf but we're not using btrfs!"
    fi
}


# for guidance see https://github.com/archlinux/archinstall/blob/master/archinstall/lib/installer.py (function setup_btrfs_snapshot())
#
# - note snapper will always take pre- and post snapshots every time apt installs something;
#   configured via /etc/default/snapper and/or /etc/apt/apt.conf.d/80snapper.
# - NUMBER_CLEANUP enables/disables cleanup of installation&admin snapshot pairs
#
# - print config via $ snapper -c root get-config
# - list snaps: $ snapper -c root list
#
# NOTE: not idempotent! actually kind of is; create-config for existing subvolume exits w/ 1
# alternatives to snapper:
# - https://github.com/digint/btrbk - remote transfer of snapshots for backup
# - Timeshift
_setup_snapper() {
    [[ -e /etc/default/snapper ]] && report "[/etc/default/snapper] exists, assuming we're all set up" && return 0

    _enable() {
        local opt OPTIND custom name mountpoint mp

        while getopts 'c' opt; do
            case "$opt" in
                c) custom=1 ;;  # custom, pre-existing subvolume to use instead of snapper-created nested subvol
                *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
            esac
        done
        shift "$((OPTIND-1))"

        name="$1"
        mountpoint="$2"

        mp="${mountpoint%%+(/)}/"  # ${mountpoint%%+(/)} removes any number of trailing slashes

        if [[ -n "$custom" ]]; then
            # The default way that snapper works is to automatically create a new subvolume
            # “.snapshots” under the path of the subvolume that we are creating a snapshot.
            # Because we want to keep our snapshots separated from the backed up subvolume
            # itself we must remove the snapper created “.snapshot” subvolume and then
            # re-mount using the one that we created before in a separate subvolume at @snapshots
            exe "sudo umount ${mp}.snapshots" || return 1
            exe "sudo rm -r -- ${mp}.snapshots" || return 1
        fi

        # create new config(s):
        # this will likely create a new .snapshots/ dir as well a new btrfs subvol
        # of same name. we will rm this new subvol and link our own @snapshots
        # subvol to this path, so our snapshots are safely stored in different location.
        exe "sudo snapper -c $name create-config $mountpoint" || return 1  # note returns 1 if $mountpoint is already covered

        if [[ -n "$custom" ]]; then
            exe "sudo btrfs subvolume delete '${mp}.snapshots'" || return 1  # delete auto-created subvol
            ensure_d -s "${mp}.snapshots" || return 1
            exe "sudo mount -av" || return 1  # remount our @snapshots (or whatever is defined in fstab) to ${mp}.snapshots
        fi

        exe "sudo snapper -c $name set-config 'ALLOW_GROUPS=sudo'"
        exe "sudo snapper -c $name set-config 'SYNC_ACL=yes'"
        #exe "sudo snapper -c $name set-config 'TIMELINE_CREATE=no'"  # disable hourly snaps; think this is also controlled by snapper-timeline.timer ?
        # reduce number of snapshots kept to avoid slowdowns:
        exe "sudo snapper -c $name set-config 'TIMELINE_LIMIT_HOURLY=5'"
        exe "sudo snapper -c $name set-config 'TIMELINE_LIMIT_DAILY=7'"
        exe "sudo snapper -c $name set-config 'TIMELINE_LIMIT_WEEKLY=0'"
        exe "sudo snapper -c $name set-config 'TIMELINE_LIMIT_MONTHLY=0'"
        exe "sudo snapper -c $name set-config 'TIMELINE_LIMIT_YEARLY=0'"

        exe "sudo snapper -c $name set-config 'NUMBER_LIMIT=10'"
        exe "sudo snapper -c $name set-config 'NUMBER_LIMIT_IMPORTANT=10'"
        #exe "sudo snapper -c $name set-config 'NUMBER_MIN_AGE=600'"
    }

    install_block 'snapper snapper-gui' || return 1

    _enable -c root /
    _enable -c home /home

    ######################################################################
    exe "sudo systemctl disable snapper-boot.timer"  # disable taking snapshot of @root at boot
    exe "sudo systemctl enable snapper-timeline.timer"
    exe "sudo systemctl enable snapper-cleanup.timer"

    unset _enable
}


# installs our snapper plugin that keeps systemd-boot entries for booting into the newest
# root snapshots (incl. how to roll back to one), see the plugin file's header.
_setup_snapper_sdboot() {
    local src target

    src="$CZ_DOTFILES/config_files/snapper/plugins/50-sdboot-entries"
    target="/usr/lib/snapper/plugins/$(basename -- "$src")"

    is_efi && cmd_avail bootctl && sudo bootctl is-installed &>/dev/null || return 0  # not booting via systemd-boot
    is_f -nm 'skipping snapper systemd-boot plugin installation' "$src" || return 1

    exe "sudo install -m755 -CTD '$src' '$target'" || return 1
    exe "sudo '$target' refresh"
}


# this installs https://github.com/bus1/dbus-broker
# instruction from https://github.com/bus1/dbus-broker/wiki#using-dbus-broker
# TODO: replace this once/if it becomes default implementation in debian!
install_dbus_broker() {
    is_pkg_installed dbus-broker && return 0  # assuming already set up
    install_block dbus-broker || return 1
    exe "sudo systemctl enable dbus-broker.service"
    exe "sudo systemctl --global enable dbus-broker.service"  # enables for all local users
}


# whether apt has an installation candidate for given package.
#
# $1 - package name, optionally with target release, e.g. foo/unstable
is_apt_pkg_avail() {
    local pkg="$1" target_rls res

    [[ "$pkg" == */* ]] && target_rls="t ${pkg#*/}"
    res="$(apt-cache -qq${target_rls} policy "${pkg%%/*}" 2>/dev/null)"
    [[ -n "$res" && "$res" != *'Candidate: (none)'* ]]
}


# install given apt packages in a single apt-get call, skipping (and reporting)
# the ones that have no installation candidate.
#
# -f  full install, i.e. also install recommended packages
# $1  space-separated list of packages; each may carry
#       - a target release:  pkg/release, e.g. foo/unstable
#       - opts suffix:       pkg//N - install only if is_native
# $2  optional extra params passed to apt-get as-is
#
# returns 1 if apt-get failed, or none of the (non-skipped) packages were available;
# 0 otherwise, i.e. also if only some of them were unavailable (those get reported via err)
install_block() {
    local opt OPTIND noinstall extra_apt_params i opts
    local -
    set -o noglob  # because list_to_install arr is passed as str

    local -a avail_pkgs unavail_pkgs
    noinstall='--no-install-recommends'  # default

    while getopts 'f' opt; do
        case "$opt" in
           f) unset noinstall ;;  # mnemonic: full
           *) return 1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    # shellcheck disable=SC2206  # splitting intended; globbing is off
    local -ar list_to_install=($1)
    readonly extra_apt_params="$2"  # optional
    for i in "${list_to_install[@]}"; do
        if [[ "$i" == *//* ]]; then
            opts="${i##*//}"
            i="${i%%//*}"
            [[ "$opts" == *N* ]] && ! is_native && continue
        fi
        if is_apt_pkg_avail "$i"; then
            avail_pkgs+=("$i")
        else
            unavail_pkgs+=("$i")
        fi
    done

    (( ${#unavail_pkgs[@]} )) && err "${#unavail_pkgs[@]} package(s) not available: ${unavail_pkgs[*]}"
    if (( ! ${#avail_pkgs[@]} )); then
        (( ${#unavail_pkgs[@]} )) && return 1
        return 0  # nothing to install, e.g. all skipped by opts
    fi

    report "installing these packages:\n${avail_pkgs[*]}\n"

    # note some posts allow also -qqq opt to apt-get: https://serverfault.com/questions/227190/how-do-i-ask-apt-get-to-skip-any-interactive-post-install-configuration-steps#comment1000493_227194
    # some also tell to pipe 'yes' into it:    yes | sudo DEBIAN_FRONTEND=noninteractive apt-get -yqq purge 'my-package'
    # be careful with -qq+ tho, as apt-get manual states: "you should never use -qq without a no-action modifier"
    exe "sudo ${APT_ENVS:+$APT_ENVS }apt-get ${APT_OPTS:+$APT_OPTS }install ${noinstall:+$noinstall }$extra_apt_params ${avail_pkgs[*]}" || return 1
}


choose_step() {
    if [[ -z "$MODE" ]]; then
       select_items -s -h 'what do you want to do' single-task update fast-update full-install
       case "$__SELECTED_ITEMS" in
          'single-task'  ) MODE=0 ;;
          'full-install' ) MODE=1 ;;
          'update'       ) MODE=2 ;;
          'fast-update'  ) MODE=3 ;;
          ''             ) exit 0 ;;
          *) fail "unsupported choice [$__SELECTED_ITEMS]" ;;
       esac
    fi

    if [[ -z "$BOOTSTRAP_LAUNCHER_TAG" && ( "$MODE" -eq 1 || "$LOGGING_LVL" -ge 20 ) ]] && cmd_avail script; then
        report "restarting logic via [script] to capture terminal output; sudo passwd will be asked again..."
        sleep 3
        #report "running [script --flush --quiet --return --log-out '$SCRIPT_LOG' --command 'BOOTSTRAP_LAUNCHER_TAG=Y MODE=$MODE $0 ${ORIG_OPTS[*]}']"
        script --flush --quiet --return --log-out "$SCRIPT_LOG" \
            --command "BOOTSTRAP_LAUNCHER_TAG=1 MODE=$MODE $0 ${ORIG_OPTS[*]}"
        local e=$?

        # ways to clean up $script output:
        # $ ansi2html <"$SCRIPT_LOG" >| out.html
        # $ ansi2txt <file.log | col -bp >| 111
        #    - note both ansi2* commands come from [colorized-logs] package
        # $ cat --show-nonprinting "$SCRIPT_LOG"
        # $ sed -r 's/\x1b\[[0-9;]*m//g'
        if is_f -n "$SCRIPT_LOG"; then
            if cmd_avail ansi2txt; then
                ansi2txt <"$SCRIPT_LOG" | col -bp >| "${SCRIPT_LOG}.cleaned"
                echo -e "    (cleaned up terminal log can be found at [${SCRIPT_LOG}.cleaned])"
            fi

            # view the log preserving the colors & resetting to column 0 when needed (spinners/loaders et at):
            #printf '    view the log via [sed -E "s/.*\\r([^\\r])/\\1/" %s | bat]\n' "$SCRIPT_LOG"

            sed -i -E 's/.*\r([^\r])/\1/' "$SCRIPT_LOG"
            echo -e "    full terminal replay avail at [$SCRIPT_LOG]"
        fi
        exit $e
    fi

    # private (0700 & unpredictably named) per-run dir, removed by cleanup(); also needed
    # as otherwise e.g. our `bb` commands might fail as it doesn't allow binding /tmp, $HOME etc:
    TMP_DIR="$(mktemp -d -p "$TMP_DIR" ".${SELF}.XXXXXX")" || fail "creating tempdir under [$TMP_DIR] failed"
    readonly TMP_DIR
    readonly LUKS_USB="$TMP_DIR/.usb-luks.mnt"
    readonly KPXC_KRING_DB="$LUKS_USB/passdb/fresh_keyring.kdbx"
    readonly NPMRC_BAK="$TMP_DIR/.npmrc.bak"
    exe "cd -- '$TMP_DIR'" || fail  # not needed, but just in case to keep accidental trash in tmp;
                                    # also keep this _after_ restarting w/ `script`
    trap cleanup EXIT  # note no exit here, so the script's exit code is retained
    trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 131' QUIT; trap 'exit 141' PIPE; trap 'exit 143' TERM

    case "$MODE" in
        0) choose_single_task ;;
        1) full_install ;;
        2) quick_refresh ;;
        3) quicker_refresh ;;
        *) exit 1 ;;
    esac
}


# basically offers steps from setup() & install_progs():
choose_single_task() {
    [[ "$LOGGING_LVL" -eq 0 ]] && LOGGING_LVL=1
    readonly MODE=0

    source_shell_conf
    setup_install_log_file
    setup_dirs  # has to come after $SHELL_ENVS sourcing so the env vars are in place


    # note choices need to be valid functions
    local -a choices=(
        __choose_prog_to_build
        setup
        setup_seafile
        setup_mail
        setup_apt_dpkg
        setup_hosts
        setup_systemd
        setup_udev
        setup_ssh
        setup_gpg

        generate_ssh_key
        install_nm_dispatchers
        install_acpi_events
        install_deps
        install_fonts
        upgrade_kernel
        install_kernel_modules
        upgrade_firmware
        install_cpu_microcode_pkg
        install_nvidia
        install_amd_gpu
        install_webdev
        install_from_repo
        install_ssh_server_or_client
        install_nfs_server_or_client
        install_games
        install_xonotic
        install_from_flatpak
        install_setup_printing_cups
    )

    if is_virtualbox; then
        choices+=(install_vbox_guest)
    fi

    select_items -s -h 'what do you want to do' "${choices[@]}"
    [[ -z "$__SELECTED_ITEMS" ]] && return

    $__SELECTED_ITEMS
}


# meta-function;
# offers steps from install_own_builds():
#
# note full-install counterpart would be install_own_builds()
__choose_prog_to_build() {
    local -ar choices=(
        install_YCM
        install_keepassxc
        install_keepassxc_unlock
        install_keybase
        build_goforit
        build_copyq
        install_lesspipe
        install_lessfilter
        install_uhk_agent
        build_ddcutil
        build_neowall
        install_slides
        install_openvpn
        install_seafile_cli
        install_seafile_gui
        install_ferdium
        install_freetube
        install_streamlink_twitch_gui
        install_zoom
        install_bottom
        install_xournalpp
        install_sesh
        #install_fzf
        install_ripgrep
        install_rga
        install_gitlogue
        install_rustnet
        install_browsh
        install_rebar
        install_treesitter
        install_coursier
        install_clojure
        install_zprint
        install_clj_kondo
        install_lazygit
        install_gh_extensions
        install_worktrunk
        install_dcg
        install_lazydocker
        install_dive
        install_systemd_manager_tui
        install_fd
        install_jd
        install_bat
        install_television
        install_timr
        install_sad
        install_viu
        install_glow
        install_btop
        install_ytdl
        install_fence
        install_procs
        install_procinfo
        install_eza
        install_delta
        install_dust
        install_ctags
        install_bandwhich
        install_btdu
        install_difftastic
        install_ast_grep
        install_uv
        install_rmpc
        install_peco
        build_i3
        install_i3
        install_i3_deps
        build_i3lock
        build_i3lock_fancy
        install_betterlockscreen
        build_polybar
        install_saml2aws
        install_aia
        install_kustomize
        install_freelens
        install_k9s
        install_krew
        install_popeye
        install_kops
        install_kubectx
        install_kubectl
        install_kube_ps1
        install_sops
        install_grpcui
        install_grpc_cli
        install_dbeaver
        install_squix
        install_gitkraken
        install_p4merge
        install_steam
        install_chrome
        install_redis_desktop_manager
        install_eclipse_mem_analyzer
        install_visualvm
        install_vnote
        install_obsidian
        install_postman
        #install_bruno
        install_alacritty
        install_wezterm
        install_atuin
        install_lnav
        install_weeslack
        install_weechat_matrix_rs
        install_gomuks
        install_slack_term
        install_slack
        install_bitlbee
        install_terragrunt
        install_minikube
        install_gruvbox_gtk_theme
        install_gruvbox_material_gtk_theme
        install_darkman
        install_veracrypt
        #install_betterbird
        install_ueberzugpp
        install_xdg_ninja
        build_ueberzugpp
        install_hblock
        install_open_eid
        install_binance
        install_cloudflare_speed_cli
        install_electrum_wallet
        install_apkeditor
        install_vbox_guest
        install_kvm
        install_brillo
        install_display_switch
        install_neovide
        install_helix
        install_zed
        install_intellij_toolbox
        install_setup_mise
        install_croc
        install_zoxide
        install_memy
        install_ventoy
        install_kanata
        install_open_interpreter
        install_aichat
        install_gemini_cli
        install_lemurs_display_manager
        install_ly_display_manager
        install_display_manager
        install_lightdm
        install_aider
        install_aider_desk
        install_opencode
        install_cursor
        install_setup_claude
        install_jdtls
        install_agentic_lsp
        install_codegraph
        install_graymatter
        install_android_command_line_tools
        install_chezmoi
        install_anything_sync
        install_ibkr_tws
    )

    report 'what do you want to build/install?'

    select_items -s "${choices[@]}"
    [[ -z "$__SELECTED_ITEMS" ]] && return
    #prepare_build_container || { err "preparation of build container [$BUILD_DOCK] failed"; return 1; }

    $__SELECTED_ITEMS
}


full_install() {

    [[ "$LOGGING_LVL" -eq 0 ]] && LOGGING_LVL=10
    readonly MODE=1

    setup

    is_windows || upgrade_kernel  # keep this check is_windows(), not is_native();
    install_fonts
    install_progs
    install_dbus_broker
    install_deps
    is_interactive && is_native && install_ssh_server_or_client
    is_interactive && is_native && install_nfs_server_or_client
    [[ "$PROFILE" == work ]] && exe_work_funs
    setup_btrfs  # late, so snapper won't create bunch of snapshots due to apt operations
    is_pkg_installed podman && setup_podman

    exe "sudo install -D -m644 /dev/null '$FULL_INSTALL_MARKER'"
}


pipx_upgrade() {
    local err e

    err=$(pipx upgrade-all 2> >(tee /dev/stderr))
    e=$?

    # 'invalid interpreter' err is likely due to our upgraded global py ver
    if [[ "$e" -ne 0 && "$err" == *'invalid python interpreter'* ]]; then
        # note re-install will still fail for some packages due to our stricter
        # security settings, namely [only-binary = :all:]; e.g. if logs show
        # something like this when installing `vit` pkg...:
        # > Additionally, some packages in these conflicts have no matching distributions available for your environment:
        # >    tasklib
        # ...then it means tasklib has no wheel and needs to be built. we can
        # work around it via env var, e.g. `PIP_NO_BINARY=tasklib pipx reinstall-all`, `PIP_NO_BINARY=tasklib pipx reinstall vit`
        exe 'pipx reinstall-all'
    fi
}


# quicker update than full_install() to be executed periodically
quick_refresh() {
    [[ "$LOGGING_LVL" -eq 0 ]] && LOGGING_LVL=1
    readonly MODE=2

    setup

    install_progs
    install_deps

    pipx_upgrade
    exe 'uv tool upgrade --all'
    exe 'flatpak -y --noninteractive update'
}


# even faster refresher without the install_from_repo() step that's included in install_progs()
quicker_refresh() {
    [[ "$LOGGING_LVL" -eq 0 ]] && LOGGING_LVL=1
    readonly MODE=3

    setup

    install_own_builds        # from install_progs()
    post_install_progs_setup  # from install_progs()
    install_deps  # TODO: do we want this with mode=3?

    pipx_upgrade
    exe 'uv tool upgrade --all'
    exe 'flatpak -y --noninteractive update'
}


# execute work-defined shell functions, likely in ~/.bash_funs_overrides/;
# note we seek functions by a pre-defined prefix;
exe_work_funs() {
    local f

    # version where we resolve & execute _all_ functions prefixed w/ 'w_':
    #while read -r f; do
        #is_function "$f" || continue
        #exe "$f"
    #done< <(declare -F | awk '{print $NF}' | grep '^w_')

    # another ver where we execute pre-defined set of funs, ie no resolving via prefix:
    for f in \
            palceholder_fun_doesnt_exist \
                ; do
        is_function "$f" || continue
        exe "$f"
    done
}


# programs that cannot be installed automatically should be reminded of
remind_manual_steps() {
    local i

    for i in "${MANUAL_STEPS[@]}"; do
        report "    don't forget [$i]"
    done
}


# as per    https://intellij-support.jetbrains.com/hc/en-us/articles/15268113529362-Inotify-Watches-Limit-Linux
increase_inotify_watches_limit() {
    _sysctl_conf '60-jetbrains.conf' 'fs.inotify.max_user_watches' 1048576
}


allow_user_run_dmesg() {
    _sysctl_conf '60-allow-dmesg.conf' 'kernel.dmesg_restrict' 0
}


## increase the max nr of open file in system. (for intance node might compline otherwise).
## see https://github.com/paulmillr/chokidar/issues/45
## and http://stackoverflow.com/a/21536041/1803648
# https://forums.debian.net/viewtopic.php?t=159383
increase_ulimit() {
    true
    # TODO: I think setting this is not needed, given $ cat /proc/sys/fs/file-max      already reports max value?:
    #_sysctl_conf '20-no-files.conf' 'fs.file-max' 65535
}


# as per    https://wiki.archlinux.org/index.php/Linux_Containers#Enable_support_to_run_unprivileged_containers_(optional)
# i _think_ this issue popped up w/ after 'Franz' or 'notable' started using electron v5+
#
# see also https://www.baeldung.com/linux/kernel-enable-user-namespaces
# TODO: this _should'nt_ be needed anymore as of Linux 5.10: https://www.debian.org/releases/bullseye/amd64/release-notes/ch-information.en.html#linux-user-namespaces
# TODO: deprecate
#
# this is needed eg for electron v5+ to enable sandboxing; eg see
#    https://github.com/electron/electron/issues/17972
#    https://github.com/notable/notable/issues/792
#    https://github.com/electron/electron/issues/16631
enable_unprivileged_containers_for_regular_users() {
    _sysctl_conf '70-enable-unprivileged-containers.conf' 'kernel.unprivileged_userns_clone' 1
}

# set kernel params
_sysctl_conf() {
    local sysctl_dir sysctl_conf property value

    readonly sysctl_dir='/etc/sysctl.d'
    readonly sysctl_conf="${sysctl_dir}/$1"
    readonly property="$2"
    readonly value="$3"

    is_d -m "can't change our sysctl value for [$1]" "$sysctl_dir" || return 1

    if [[ -f "$sysctl_conf" ]]; then
        grep -Eq "^${property}\s*=\s*${value}\$" "$sysctl_conf" && return 0  # value already set, nothing to do
        # delete all same prop definitions, regardless of its value:
        exe "sudo sed -i --follow-symlinks '/^${property}\s*=/d' '$sysctl_conf'"
    fi

    exe "echo $property = $value | sudo tee -a '$sysctl_conf' > /dev/null" || return 1
    exe "sudo sysctl -q -p '$sysctl_conf'"  # apply it right away
}

# add manpath mapping
add_manpath() {
    local path manpath man_db

    path="$1"
    manpath="$2"
    man_db='/etc/manpath.config'

    is_f -m "can't add [$path -> $manpath] mapping" "$man_db" || return 1
    is_d -m "can't add [$path -> $manpath] mapping" "$path" "$manpath" || return 1

    grep -Eq "^MANPATH_MAP\s+${path}\s+${manpath}$" "$man_db" && return 0  # value already set, nothing to do
    exe "echo 'MANPATH_MAP $path  $manpath' | sudo tee -a '$man_db' > /dev/null"
}


# setup tcpdump so our regular user can exe it
# see https://www.stev.org/post/howtoruntcpdumpasroot
# see also https://unix.stackexchange.com/questions/628662
setup_tcpdump() {
    local tcpd

    tcpd='/usr/bin/tcpdump'

    [[ -x "$tcpd" ]] || { err "[$tcpd] exec does not exist"; return 1; }

    add_to_group  tcpdump
    # statoverride registers our owner & perms w/ dpkg, so they're also applied on
    # pkg upgrades, unlike plain chown/chmod; exits w/ 2 if override already exists:
    exe -c 0,2 "sudo dpkg-statoverride --update --add root tcpdump 0750 $tcpd" || return 1

    # file capabilities aren't covered by statoverride, and an upgrade replaces the
    # binary, dropping them; hence the apt hook re-applying them:
    exe "sudo setcap cap_net_raw=ep $tcpd" || return 1
    exe "printf '%s\\n' 'DPkg::Post-Invoke { \"if [ -x $tcpd ] && ! getcap $tcpd | grep -q cap_net_raw; then setcap cap_net_raw=ep $tcpd; fi\"; };' \
        | sudo tee /etc/apt/apt.conf.d/80tcpdump-caps > /dev/null" || return 1
}


# make sure resolvconf (or openresolv?) pkg is installed for seamless resolv config updates & dnsmasq usage (as per https://unix.stackexchange.com/a/406724/47501)
#
# note we no longer are using dnsmasq - using systemd-resolved instead
setup_dnsmasq() {
    local dnsmasq_conf dnsmasq_conf_dir

    readonly dnsmasq_conf="$CZ_DOTFILES/config_files/dnsmasq.conf"
    readonly dnsmasq_conf_dir='/etc/dnsmasq.d'

    # update dnsmasq conf:
    # note: to check dnsmasq conf/performance, see
    #     dig +short chaos txt hits.bind
    #     dig +short chaos txt misses.bind
    #     dig +short chaos txt cachesize.bind
    is_d "$dnsmasq_conf_dir" || return 1
    is_f -nm 'cannot update config' "$dnsmasq_conf" || return 1
    exe "sudo install -m644 -C '$dnsmasq_conf' '$dnsmasq_conf_dir'" || { err "installing [$dnsmasq_conf] failed w/ $?"; return 1; }
}


# verify the hosts: line has the ordering we'd expect
#
# note https://manpages.debian.org/testing/libnss-myhostname/nss-myhostname.8.en.html states:
# > It is recommended to place "myhostname" after "files" and before "dns"
# note https://manpages.debian.org/unstable/libnss-mymachines/nss-mymachines.8.en.html states:
# > It is recommended to place "mymachines" before the "resolve" or "dns" entry
#  - this requires libnss-mymachines package, no?
# note https://manpages.debian.org/unstable/libnss-resolve/nss-resolve.8.en.html states:
# > add "resolve [!UNAVAIL=return]" before the "files" entry, since systemd-resolved
#   supports /etc/hosts internally, but with caching. To the contrary, it should be
#   after "mymachines", to give hostnames given to local VMs and containers precedence
#   over names received over DNS. Finally, we recommend placing "dns" somewhere after
#   "resolve", to fall back to nss-dns if systemd-resolved.service is not available.
verify_nsswitch() {
    local conf target

    conf='/etc/nsswitch.conf'
    # current line taken from 'example' section of
    # https://manpages.debian.org/unstable/libnss-myhostname/nss-myhostname.8.en.html ,
    # minus its leading 'mymachines': that resolves names of local containers registered
    # w/ systemd-machined (e.g. systemd-nspawn, machinectl), which we don't use; it'd also
    # require the libnss-mymachines pkg.
    target='hosts:          resolve [!UNAVAIL=return] files myhostname dns'

    if ! grep -qFx "$target" "$conf"; then
        err "[$conf] hosts: line needs fixing!!!"
    fi
}


# https://wiki.debian.org/NetworkManager
#
# configures networkManager to manage our network interfaces;
# alternatively, you can remove your interface name from /etc/network/interfaces
# (bottom) line; eg from 'iface wlan0 inet dhcp' to 'iface inet dhcp'
#
# see also: systemd-networkd - possilby will replace NM in the future in Debian!
# see also: https://wiki.debian.org/Netplan - write declarative network config for
#                                             various backends such as NM or systemd-networkd
# jut fyi, now there's also $ nmtui  command for manual interaction
enable_network_manager() {
    local nm_conf nm_conf_dir

    readonly nm_conf="$CZ_DOTFILES/config_files/networkmanager.conf"
    readonly nm_conf_dir='/etc/NetworkManager/conf.d'

    # configure per-connection DNS:
    _configure_con_dns() {
        local i

        [[ -n "$SERVER_IP" && "${#NM_DNS_CONNECTIONS[@]}" -gt 0 ]] \
            || { err "SERVER_IP and/or NM_DNS_CONNECTIONS not defined in [$PRIVATE_ENV], skipping per-connection DNS config"; return 1; }
        check_progs_installed  nmcli || return 1
        for i in "${NM_DNS_CONNECTIONS[@]}"; do
            if nmcli -g NAME connection show | grep -qFx -- "$i"; then  # verify connection has been set up/exists
                exe "nmcli con mod '$i' ipv4.dns '$SERVER_IP  1.1.1.1  8.8.8.8'" || err "dns addition for connection [$i] failed w/ $?"
                # also ignore ipv6-provided (RA/DHCPv6) DNS servers, otherwise those'd still get used next to ours;
                # note changes are applied on next connection (re)activation:
                exe "nmcli con mod '$i' ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes" || err "setting dns ignore-auto-dns for connection [$i] failed w/ $?"
            else
                err "NM connection [$i] does not exist; either create it or remove from install script"
            fi
            # TODO: look also into 'trust-ad' & 'rotate' options, eg
            #    nmcli connection modify ethernet-enp1s0 ipv4.dns-options trust-ad,rotate
            # also, one possilbe /etc/resolv.conf contents; especially those 'options' sound like something we want!:
            #    nameserver 127.0.0.1
            #    options timeout:1
            #    options single-request
            #
            # TODO2: look into modifying /etc/nsswitch.conf to make sure 'resolve' precedes 'dns' in the "hosts:" line;
            #        note for that setup we should sunset dnsmasq; also setting dnsstublistener=no makes no sense in that case!
            # TODO3: disable systemd-resolved stub listener via 'DNSStubListener=no', _if_ unsing dnsmasq.
            # TODO4: consider disabling ipv6 for faster queries:   $ sysctl -w net.ipv6.conf.all.disable_ipv6=1
        done

        # make resolv.conf immutable (see https://wiki.archlinux.org/title/Domain_name_resolution#Overwriting_of_/etc/resolv.conf)
        # chattr +i /etc/resolv.conf
    }

    # debian installer configures the install-time NIC in /etc/network/interfaces, leaving it
    # to ifupdown (& its own DHCP client) instead of NM, which then treats it as externally
    # managed (i.e. ignores it); hand such interfaces over to NM:
    __ifupdown_to_nm() {
        local f='/etc/network/interfaces' src="$CZ_DOTFILES/config_files/network_interfaces" i
        local -a ifaces

        [[ -f "$f" ]] || return 0
        read -ra ifaces < <(awk '$1 == "iface" && $2 != "lo" {print $2}' "$f" | sort -u | xargs)
        (( ${#ifaces[@]} )) || return 0
        is_f -nm 'cannot hand interfaces over to NetworkManager' "$src" || return 1

        report "handing interface(s) [${ifaces[*]}] over from ifupdown to NetworkManager..."
        for i in "${ifaces[@]}"; do
            exe -c 0,1 "sudo ifdown --force '$i'"  # also stops ifupdown's dhcp client for it
        done
        exe "sudo cp -a -- '$f' '${f}.bak'" || return 1
        exe "sudo install -m644 -CT '$src' '$f'" || { err "installing [$src] failed w/ $?"; return 1; }
        for i in "${ifaces[@]}"; do
            exe "sudo nmcli device set '$i' managed yes"
        done
    }

    is_d -m 'are you using NetworkManager? if not, this config logic should be removed' "$nm_conf_dir" || return 1
    is_f -nm 'cannot update config' "$nm_conf" || return 1
    exe "sudo install -m644 -C '$nm_conf' '$nm_conf_dir'" || { err "installing [$nm_conf] to [$nm_conf_dir] failed w/ $?"; return 1; }
    if systemctl -q is-active NetworkManager.service; then
        exe 'sudo nmcli general reload conf'
        __ifupdown_to_nm
    fi
    _configure_con_dns
    unset __ifupdown_to_nm

    # old ver, directly updating /etc/NetworkManager/NetworkManager.conf:
    #sudo crudini --merge "$net_manager_conf_file" <<'EOF'
#[ifupdown]
#managed=true

#[main]
#dns=default
#rc-manager=resolvconf
#EOF
    #[[ $? -ne 0 ]] && { err "updating [$net_manager_conf_file] exited w/ failure"; return 1; }
}


# https://github.com/numixproject/numix-gtk-theme
#
# consider also numix-gtk-theme & numix-icon-theme straight from the repo
#
# another themes to consider: flatabolous (https://github.com/anmoljagetia/Flatabulous)  (hosts also flat icons);
#                             ultra-flat (https://www.gnome-look.org/content/show.php/Ultra-Flat?content=167473)
install_gtk_numix() {
    local theme_repo tmpdir ver

    readonly theme_repo='https://github.com/numixproject/numix-gtk-theme.git'

    ver="$(get_git_sha "$theme_repo")" || return 1
    is_installed "$ver" numix-gtk-theme && return 2

    check_progs_installed  glib-compile-schemas  gdk-pixbuf-pixdata || { err "those need to be on path for numix build to succeed."; return 1; }

    report "installing numix build dependencies..."
    rb_install sass || return 1

    tmpdir="$(_clone_tmp numix-theme "$theme_repo")" || return 1
    exe "pushd $tmpdir" || return 1
    exe "make" || { err; popd; return 1; }

    create_deb_install_and_store numix || { popd; return 1; }

    exe "popd"
    exe "sudo rm -rf -- '$tmpdir'"

    add_to_dl_log  numix-gtk-theme "$ver"

    return 0
}


# https://github.com/Fausto-Korpsvart/Gruvbox-GTK-Theme
#
# installation logic needs write access only to ~/.themes (and $HOME/.config/gtk-4.0/ if { -l, --libadwaita} opt provided)
# per https://github.com/Fausto-Korpsvart/Gruvbox-GTK-Theme/blob/master/themes/install.sh
#
# TODO: archived in Oct '26
install_gruvbox_gtk_theme() {
    local ver json_conf

    install_block 'gnome-themes-extra  sassc'  # note gtk2-engines-murrine (used by its gtk2 theme) is no longer in Debian testing
    clone_or_pull_repo 'Fausto-Korpsvart/Gruvbox-GTK-Theme' "$BASE_PROGS_DIR"

    ver="$(get_git_sha 'https://github.com/Fausto-Korpsvart/Gruvbox-GTK-Theme')" || return 1
    is_installed "$ver" gruvbox-gtk-theme && return 2

    json_conf=$(cat <<EOF
{
  "include": ["base-simple"],
  "mounts": {
    "$BASE_PROGS_DIR/Gruvbox-GTK-Theme": "bind",
    "~/.themes": "bind",
    "{xdg_config}/gtk-4.0": "bind"
  }
}
EOF
)
    exe "bb -DM -j '$json_conf' '$BASE_PROGS_DIR/Gruvbox-GTK-Theme/themes/install.sh'" || return 1
    add_to_dl_log  gruvbox-gtk-theme "$ver"
}


# https://github.com/TheGreatMcPain/gruvbox-material-gtk
# note it's not maintained in '25, consider its upstream instead: https://github.com/sainnhe/gruvbox-material (nope, that one doesn't support GTK)
install_gruvbox_material_gtk_theme() {
    err 'not implemented'
}


# service managing light/dark mode switch automatically
# https://gitlab.com/WhyNotHugo/darkman/
# see also:
# - https://wiki.archlinux.org/title/Dark_mode_switching
install_darkman() {
    true  # TODO
}


# https://veracrypt.io/en/Downloads.html
# also consider the generic installer instead of .deb, eg https://launchpad.net/veracrypt/trunk/1.24-update7/+download/veracrypt-1.24-Update7-setup.tar.bz2
# or appimage https://launchpad.net/veracrypt/trunk/1.26.24/+download/VeraCrypt-1.26.24-x86_64.AppImage
# - GUI tutorial: https://veracrypt.io/en/Beginner%27s%20Tutorial.html
# - some commands:
#   - veracrypt --text --create
#     - text-based volume creation wizard
#   - veracrypt --mount $HOME/our-volume [/path/to/mountpoint]
#   - veracrypt --mount -m rm [volume or mountpoint]
#     - mounts as removable media - see https://veracrypt.io/en/Removable%20Medium%20Volume.html
#     - think only makes sense on Windows boxes
#   - veracrypt --unmount [volume or mountpoint]
#     - if no volume or mountpoint given, unmounts all
#
# see also/alternatives:
# - https://github.com/FiloSottile/age (avail in apt)
# - https://github.com/cryfs/cryfs
install_veracrypt() {
    local url

    # we want GUI version, not console:
    url="$(resolve_dl_urls -SE 'console' 'https://veracrypt.fr/en/Downloads.html' '.*Debian-\d+-amd64.deb')" || return 1
    install_from_url veracrypt "$url"
}


# thunderbird fork
install_betterbird() {  # https://www.betterbird.eu/downloads/
    err 'do not call, using flatpak atm'; return
    local url='https://www.betterbird.eu/downloads/get.php?os=linux&lang=en-US&version=release'

    install_from_url -D -d "$BASE_PROGS_DIR" betterbird "$url" || return 1
    create_link "$BASE_PROGS_DIR/betterbird/betterbird" "$HOME/bin/betterbird"
}


# https://github.com/hectorm/hblock
install_hblock() {
    #install_from_git -T -N hblock -n hblock -f 'text/x-shellscript' hectorm/hblock
    install_from_url  hblock 'https://raw.githubusercontent.com/hectorm/hblock/master/hblock'
}


# estonian ID card soft; tags: digidoc, id-kaart, id kaart, id card, id-card
# based on script @ https://github.com/open-eid/linux-installer/blob/master/install-open-eid.sh
#
# test browser webeid auth @ https://web-eid.eu/
#
# note our setup logic configures apt repo
# note digidoc4 client executable is likely `qdigidoc4`
install_open_eid() {
    install_block -f 'opensc  open-eid' || return 1

    # Configure Chrome/Firefox PKCS11 driver for current user, /etc/xdg/autstart/ will init other users on next logon
    exe '/usr/bin/pkcs11-register --skip-chrome=off --skip-firefox=off'
}


# https://www.binance.com/en/download
install_binance() {
    install_from_url  binance 'https://ftp.binance.com/electron-desktop/linux/production/binance-amd64-linux.deb'
}


# https://www.interactivebrokers.ie/en/trading/download-tws.php
# !! Note the installer starts a GUI wizard! in the wizard, select "/progs/tws" as install dir -- and allow to overwrite, as bb already creates the dir.
#
# installation via their sh script, but versions can be curled from:
# ❯ curl 'https://download2.interactivebrokers.com/installers/tws/latest-standalone/version.json?callback=twslatest_callback'  # latest
# ❯ curl 'https://download2.interactivebrokers.com/installers/tws/stable-standalone/version.json?callback=twsstable_callback'  # stable
install_ibkr_tws() {
    local url t
    #https://download2.interactivebrokers.com/installers/tws/latest-standalone/tws-latest-standalone-linux-x64.sh  # latest, offline (doesn't self-update)
    #https://download2.interactivebrokers.com/installers/tws/latest/tws-latest-linux-x64.sh  # latest, self-uppdating
    url='https://download2.interactivebrokers.com/installers/tws/stable/tws-stable-linux-x64.sh'  # stable, self-updating
    t='/progs/tws'

    # we'd track version only if installing the offline version, not self-updating one:
    #local ver
    #ver="$(resolve_ver "$url")" || return 1  # alternatively curl-grep version directly from above-listed /version.json assets
    #is_installed "$ver" tws && return 2
    # note check for the launcher, not $t itself, as bind-create below creates $t even if the install fails:
    [[ -x "$t/tws" ]] && { report "[$t] already installed"; return 0; }

    exe "bb -DM -s @include=base,x11 \
      -s 'mounts.$t=bind-create' \
      -s 'network.allow=[\"*.interactivebrokers.com\"]' \
      sh -c 'mkdir /tmp/install-tws && cd /tmp/install-tws && curl -fsSL -o tws-install.sh \"$url\" && chmod +x tws-install.sh && ./tws-install.sh'" || return 1
    #add_to_dl_log  tws "$ver"
}


# https://github.com/kavehtehrani/cloudflare-speed-cli
install_cloudflare_speed_cli() {
    install_bin_from_git -N cloudflare-speed-cli kavehtehrani/cloudflare-speed-cli '-x86_64-unknown-linux-musl.tar.xz'
}


# https://electrum.org/#download
# https://github.com/spesmilo/electrum
# - old reddit post w/ recommended wallets: https://www.reddit.com/r/Bitcoin/comments/f6ahfx/best_mobile_wallets_for_btc_non_kyc_preferred/fi4i9t4/
install_electrum_wallet() {
    install_from_any  electrum 'https://electrum.org/#download' \
        'https://download\.electrum\.org/[0-9.]+/electrum-[0-9.]+-x86_64.AppImage'
}


# revanced revivied; or... re-revanced?
#
# note root mode installation is hidden: In Settings go to Advanced and then Primary Installer. Select Rooted mount installer.
#
# cli:
# - https://github.com/MorpheApp/morphe-desktop#cli
# - docs: https://github.com/MorpheApp/morphe-desktop/blob/main/docs/documentation.md
install_morphe() {  # https://github.com/MorpheApp
    local d="$BASE_PROGS_DIR/morphe"
    ensure_d "$d" || return 1

    install_bin_from_git -A -N morphe.jar  -d "$d"  MorpheApp/morphe-desktop 'all.jar'
    install_bin_from_git -A -N patches.mpp -d "$d"  MorpheApp/morphe-patches 'patches-.*[.]mpp'
}


# requirement for our revanced/morphe workflow; IIRC it's for merging APKs
install_apkeditor() {  # https://github.com/REAndroid/APKEditor
    local d="$BASE_PROGS_DIR/apkeditor"
    ensure_d "$d" || return 1

    install_bin_from_git -A -N apkeditor.jar -d "$d"  REAndroid/APKEditor 'APKEditor-.*.jar'
}


# note this gives us sdkmanager that can be used to install whatever else;
# see  $ sdkmanager --list     for avail/installed packages
#
# ! note we have some env vars that are bound to our installation path !
install_android_command_line_tools() {
    local target

    target="$BASE_PROGS_DIR/android"
    ensure_d "$target" || return 1

    install_from_any -D -d "$target" -I android-command-line-tools  cmdline-tools \
        'https://developer.android.com/studio#command-line-tools-only' \
        'commandlinetools-linux-[0-9]+_latest.zip'
}


# https://github.com/schollz/croc
# share files between computers/phones
install_croc() {
    install_bin_from_git -N croc -n croc  schollz/croc  '_Linux-64bit.tar.gz'
}


# fasd-alike alternative
# also avail in apt
#
# NOTE: deprecated by memy
install_zoxide() {  # https://github.com/ajeetdsouza/zoxide
    #install_bin_from_git -N zoxide ajeetdsouza/zoxide '-x86_64-unknown-linux-musl.tar.gz'
    install_from_git ajeetdsouza/zoxide '_amd64.deb'
}


# fasd alternative
install_memy() {  # https://github.com/andrewferrier/memy#installation
    #cargo install --git https://github.com/andrewferrier/memy
    #install_from_git andrewferrier/memy 'memy_latest_amd64.deb'
    install_bin_from_git -N memy andrewferrier/memy 'memy-linux-x86_64.tar.gz' || return

    # shell completions (https://github.com/andrewferrier/memy#shell-completions)
    exe "memy completions bash | tee $BASH_COMPLETIONS/memy.bash > /dev/null"
    exe "memy completions zsh | sudo tee $ZSH_COMPLETIONS/_memy > /dev/null"
}


# see also:
# - https://github.com/magic-wormhole/magic-wormhole
install_localsend() {
    err "do not call, using flatpak atm"
    #install_from_git localsend/localsend '-linux-x86-64.deb'
    #install_bin_from_git -N localsend localsend/localsend '-linux-x86-64.AppImage'
}


# https://github.com/ventoy/Ventoy
# https://www.ventoy.net/en/doc_linux_gui.html
install_ventoy() {
    local tmpfile="$TMP_DIR/.ventoy-$RANDOM"

    install_from_git -D -d "$BASE_PROGS_DIR" -N ventoy  ventoy/Ventoy '-linux.tar.gz' || return

    # note this doesn't work - executing via link simply doesn't work; see https://github.com/ventoy/Ventoy/issues/2512
    #create_link "$BASE_PROGS_DIR/ventoy/VentoyGUI.x86_64" "$HOME/bin/ventoy"

    # instead, we create our own wrapper:
    cat <<EOF >| "$tmpfile"
#!/usr/bin/env sh
# this wrapper exists as ventoy cannot be executed via links, see https://github.com/ventoy/Ventoy/issues/2512
exec "$BASE_PROGS_DIR/ventoy/VentoyGUI.x86_64"
EOF
    exe "install -m744 -CT '$tmpfile' '$HOME/bin/ventoy'" || { err "installing [$tmpfile] failed w/ $?"; return 1; }
}


# configure internal ntp servers, if access to public ones is blocked;
configure_ntp_for_work() {
    local conf i

    [[ "$PROFILE" != work ]] && return

    readonly conf='/etc/ntp.conf'
    local -ar servers=('server gibntp01.prod.williamhill.plc'
                       'server gibntp02.prod.williamhill.plc'
                      )

    is_f -m 'is ntp installed?' "$conf" || return 1

    for i in "${servers[@]}"; do
        if ! grep -qFx "$i" "$conf"; then
            report "adding [$i] to $conf"
            exe "echo $i | sudo tee -a $conf > /dev/null"
        fi
    done
}


_init_seafile_cli() {
    local ccnet_conf parent_dir

    readonly ccnet_conf="$HOME/.ccnet"
    readonly parent_dir="$BASE_DATA_DIR"

    is_d "$parent_dir" || return 1
    [[ -s "$ccnet_conf/seafile.ini" && -d "$(<"$ccnet_conf/seafile.ini")" ]] && return 0  # everything seems set, no need to init

    check_progs_installed  seaf-cli || return 1
    seaf-cli init -c "$ccnet_conf" -d "$parent_dir" || { err "[seaf-cli init] failed w/ $?"; return 1; }
    exe 'systemctl --user start seafile-client.service' && sleep 2  # needed on fresh setups where service would not yet be running as it fails to start if ~/.ccnet does not exist
}


# https://help.seafile.com/syncing_client/linux-cli/
#
# this is only to be invoked manually.
# note the client daemon needs to be running _prior_ to downloading the libraries.
#
# This function should leave us with a situation where
#  - $BASE_DATA_DIR/seafile/       contains our library directories
#  - $BASE_DATA_DIR/seafile-data/  contains seafile's own metadata (we don't interact with ourselves)
#
# useful commands:
#  - seaf-cli list [--json]  -> info about synced libraries
#  - seaf-cli list-remote
#  - seaf-cli status  -> see download/sync status of libraries
#  - seaf-cli desync -d /path/to/local/library  -> desync with server
# shellcheck disable=SC2329
setup_seafile() {
    local ccnet_conf parent_dir lib domain user passwd token user_conf
    local -a libs libs_conf

    readonly ccnet_conf="$HOME/.ccnet"
    readonly parent_dir="$BASE_DATA_DIR/seafile"  # where libraries will be downloaded into

    is_noninteractive && { err "do not exec ${FUNCNAME[0]}() in non-interactive mode"; return 1; }
    _init_seafile_cli || return 1

    if ! is_proc_running seaf-daemon; then
        err "seafile daemon not running, abort"; return 1
    elif __is_work && ! confirm "continue w/ downloading libs on work machine?"; then
        return 1
    fi

    # filter out libs we've already synced with:
    IFS=, read -ra libs_conf <<< "$SEAFILE_LIBS"
    [[ "${#libs_conf[@]}" -eq 0 ]] && err "env var SEAFILE_LIBS is empty - misconfiguration?"  # sanity
    for lib in "${libs_conf[@]}"; do
        [[ -d "$parent_dir/$lib" ]] || libs+=("$lib")
    done

    select_items -h 'choose libraries to sync' "${libs[@]}" || return

    read -rp 'enter seafile domain (e.g. https://sea.example.com): ' domain
    read -rp 'enter seafile user (should be mail): ' user
    read -rsp 'enter seafile pass: ' passwd
    [[ -z "$domain" || -z "$user" || -z "$passwd" ]] && { err "some of {domain,user,pass} were not given"; return 1; }

    # resolve api token ourselves (same as seaf-cli would), so the password needn't be
    # passed to seaf-cli via argv; creds are passed to curl as config via stdin:
    local u="${user//\\/\\\\}" pw="${passwd//\\/\\\\}"  # escaping for curl config syntax
    token="$(curl "${CURL_COMMON[@]}" -K - -- "${domain%/}/api2/auth-token/" \
        <<< "data-urlencode = \"username=${u//\"/\\\"}\"
data-urlencode = \"password=${pw//\"/\\\"}\"" | jq -er '.token')" || { err "fetching seafile api token failed"; return 1; }
    unset passwd pw

    user_conf="$TMP_DIR/.seafile-user.conf"
    ( umask 077; printf '[account]\ntoken = %s\n' "$token" > "$user_conf" ) || return 1

    for lib in "${__SELECTED_ITEMS[@]}"; do
        seaf-cli download-by-name --libraryname "$lib" -s "$domain" \
            -d "$parent_dir" -u "$user" -C "$user_conf" || { err "[seaf-cli download-by-name] for lib [$lib] failed w/ $?"; continue; }
    done
    rm -f -- "$user_conf"
}


# firewall: we use firewalld (installed w/ our base pkgs), configured via firewall-cmd.
#
# how firewalld & nftables interact:
# - nftables is the kernel's packet filtering framework (+ the `nft` tool); firewalld is
#   a daemon that programs it directly (via libnftables), into its own [inet firewalld]
#   table, generated from its zone/service definitions. do NOT edit those rules via nft,
#   changes would be lost on firewalld reload.
# - nftables.service is a separate, optional unit that loads a static, hand-written ruleset
#   from /etc/nftables.conf (debian's stock one is an empty accept-all ruleset). debian ships
#   it disabled (no firewall is active by default); the firewalld pkg enables its own unit.
# - in the kernel, tables from different tools coexist (a packet dropped by any of them stays
#   dropped), but nftables.service runs [flush ruleset] on start, reload & stop, wiping _all_
#   tables, firewalld's included; e.g. on a manual restart, or on upgrades, as its pkg restarts
#   it then. so it's either firewalld, or nftables.service w/ a hand-written ruleset - never both.
#
# see also:
# - https://wiki.debian.org/nftables
# - https://firewalld.org/documentation/
# - https://www.naturalborncoder.com/2024/10/installing-and-configuring-nftables-on-debian/
# - https://term7.info/intro-raspberry-pi/#FIREWALL
# - https://github.com/evilsocket/opensnitch/
#   - note it also allows configuring system's fw rules (nftables): https://github.com/evilsocket/opensnitch/wiki/System-rules
#   - TODO: does it conflict with firewalld?
#
# some commands:
# - list ruleset (all tables):
#    `sudo nft list ruleset`
# - show firewalld-generated rules:
#    `sudo nft list table inet firewalld`
# - show firewalld's effective config:
#    `sudo firewall-cmd --list-all`
config_fw() {
    is_pkg_installed firewalld || { err "firewalld not installed, skipping firewall config"; return 1; }

    # see above for why nftables.service must not run alongside firewalld; masked so
    # nothing can start it either. note we don't stop it, as that'd flush the ruleset
    # right away (incl. firewalld's); a still-loaded stock table is harmless & gone on reboot:
    exe 'sudo systemctl disable nftables.service'
    exe 'sudo systemctl mask nftables.service'
    exe 'sudo systemctl enable --now firewalld.service' || return 1

    # enable kdeconnect:
    # note 'kdeconnect' here is one of pre-defined services, see all via `firewall-cmd --get-services`
    exe 'sudo firewall-cmd --permanent --zone=public --add-service=kdeconnect'
    # --permanent only changes the stored config, reload to apply it to the running fw:
    exe 'sudo firewall-cmd --reload'
}


# https://docs.mopidy.com/en/latest/running/service/#running-as-a-service
#
# - print effective config:
#     sudo mopidyctl config
#
# !note when running as a service, then 'mopidy cmd' should be ran as 'sudo mopidyctl cmd'
setup_mopidy() {
    local mopidy_confdir file

    readonly mopidy_confdir='/etc/mopidy'
    readonly file="$CZ_DOTFILES/config_files/mopidy.conf"  # note filename needs to match that of original/destination

    is_d -m 'is mopidy installed?' "$mopidy_confdir" || return 1
    is_f -m "won't install it" "$file" || return 1

    # when mopidy is ran as a service, the config file needs to be readable by mopidy user;
    # not world-readable, as it contains credentials:
    exe "sudo install -m640 -o root -g mopidy -C '$file' '$mopidy_confdir'" || { err "installing [$file] failed w/ $?"; return 1; }

    exe "sudo systemctl enable --now mopidy"  # note --now flag effectively also starts the service immediately
    exe 'sudo mopidyctl local scan'     # update mopidy library;
}


# - change DefaultAuthType to None, so printer configuration wouldn't require basic auth;
# - add our user to necessary group (most likely 'lpadmin') so we can add/delete printers;
#
# cups web interface @ http://localhost:631/
# note our configured printers are stored in /etc/cups/printers.conf  !
#
# see also https://github.com/openprinting/cups
# - it also demos the lpadmin command usage
# fyi list of no-driver printers: https://openprinting.github.io/printers/
install_setup_printing_cups() {
    local conf_file conf2 group
    local -a pkgs

    readonly conf_file='/etc/cups/cupsd.conf'  # TODO: there's also cupsctl command to configure this file
    readonly conf2='/etc/cups/cups-files.conf'

    is_native || confirm "we're not native, sure you want to install printing stack?" || return

    pkgs=(
        cups
        cups-browsed  # a daemon which browses the Bonjour broadcasts of shared remote CUPS printers and makes the printers available locally; has had security flaws in the past...
        cups-filters  # provides additional CUPS filters which are not provided by the CUPS project itself. This includes filters for a PDF based printing workflow
        ipp-usb  # userland driver for USB devices (printers, scanners, MFC), supporting the IPP over USB protocol; https://github.com/OpenPrinting/ipp-usb
        system-config-printer  # graphical interface to configure the printing system; https://github.com/OpenPrinting/system-config-printer
        #avahi-utils  # allows programs to publish and discover services and hosts running on a local network with no specific configuration. For example you can plug into a network and instantly find printers to print to
    )

    install_block "${pkgs[*]}" || return 1

    is_f -m 'cannot configure cupsd; abort' "$conf_file" || return 1

    # this bit (auth change/disabling) comes likely from https://serverfault.com/a/800901 or https://askubuntu.com/a/1142110
    if ! grep -q 'DefaultAuthType' "$conf_file"; then
        err "[$conf_file] does not contain [DefaultAuthType], see what's what"
        return 1
    elif ! grep -Eq '^DefaultAuthType\s+None' "$conf_file"; then  # hasn't been changed yet
        exe "sudo sed -i --follow-symlinks 's/^DefaultAuthType/#DefaultAuthType/g' $conf_file"  # comment out existing value
        exe "echo 'DefaultAuthType None' | sudo tee -a '$conf_file' > /dev/null"
        exe 'sudo service cups restart'
    fi

    # TODO: maybe deprecate this block, think the group is always 'lpadmin'
    # add our user to a group so we're allowed to modify printers & whatnot: {{{
    #   see https://unix.stackexchange.com/a/513983/47501
    #   and https://ro-che.info/articles/2016-07-08-debugging-cups-forbidden-error
    is_f -m 'cannot configure our user for cups; abort' "$conf2" || return 1
    group="$(grep ^SystemGroup "$conf2" | awk '{print $NF}')" || { err "grepping group from [$conf2] failed w/ $?"; return 1; }
    is_single "$group" || { err "found SystemGroup in [$conf2] was unexpected: [$group]"; return 1; }
    list_contains "$group" root sys && { err "found cups SystemGroup is [$group] - verify we want to be added to that group"; return 1; }  # failsafe for not adding oursevles to root or sys groups
    add_to_group "$group"
    # }}}
}


# similar to profile-sync-daemon, but for any directories
# https://github.com/graysky2/anything-sync-daemon
# https://github.com/graysky2/anything-sync-daemon/blob/master/INSTALL
#
# to see config & service status, run `asd parse`
install_anything_sync() {
    local conf repo ver tmpdir

    repo='https://github.com/graysky2/anything-sync-daemon'
    ver="$(get_git_sha "$repo")" || return 1
    is_installed "$ver" anything-sync-daemon && return 2

    tmpdir="$(_clone_tmp anything-sync-daemon "$repo")" || return 1
    report "installing anything-sync-daemon..."
    exe "make -C '$tmpdir'" || return 1
    exe "sudo make -C '$tmpdir' install-systemd-all" || return 1

    exe "sudo rm -rf -- '$tmpdir'"
    add_to_dl_log  anything-sync-daemon "$ver"

    # configure to sync firefox cache:
    conf='/etc/asd.conf'
    is_f -n "$conf" || return 1
    if ! sudo grep -q "^WHATTOSYNC.*firefox" "$conf"; then
        exe "sudo sed -i --follow-symlinks '/^WHATTOSYNC=/d' '$conf'" || return 1
        exe "echo 'WHATTOSYNC=(/home/$USER/.cache/mozilla/firefox)' | sudo tee -a '$conf' > /dev/null"
        #exe "sudo sed -i --follow-symlinks 's|^WHATTOSYNC=.*|WHATTOSYNC=(/home/$USER/.cache/mozilla/firefox)|g' $conf"
    fi
    if ! sudo grep -q "^USE_BACKUPS=no" "$conf"; then
        exe "sudo sed -i --follow-symlinks '/^USE_BACKUPS=/d' '$conf'" || return 1
        exe "echo 'USE_BACKUPS=no' | sudo tee -a '$conf' > /dev/null"
    fi
    if ! sudo grep -q "^USE_OVERLAYFS=yes" "$conf"; then
        exe "sudo sed -i --follow-symlinks '/^USE_OVERLAYFS=/d' '$conf'" || return 1
        exe "echo 'USE_OVERLAYFS=yes' | sudo tee -a '$conf' > /dev/null"
    fi

    exe "sudo systemctl enable asd.service"
}


# replicates upstream's installers/install.sh instead of running it, so we get
# release age gating, and run no remote script as-is.
install_tridactyl_native_messenger() {  # https://github.com/tridactyl/native_messenger
    local data_d manifest_d tag manifest

    data_d="${XDG_DATA_HOME:-$HOME/.local/share}/tridactyl"
    # TODO: move to $XDG_CONFIG_HOME/mozilla/native-messaging-hosts once firefox supports it, see
    #       https://bugzilla.mozilla.org/show_bug.cgi?id=2005167 (part of xdg-basedir bug 259356)
    manifest_d="$HOME/.mozilla/native-messaging-hosts"
    ensure_d "$data_d" "$manifest_d" || return 1

    install_bin_from_git -A -N native_main -d "$data_d" -O "$USER:$USER" -P 755 tridactyl/native_messenger 'native_main-Linux'
    [[ $? -eq 1 ]] && return 1  # 2 = already installed

    # same as upstream's installers/install.sh, we take the manifest from the release
    # tag of the binary, so e.g. changes to its allowed_extensions are picked up; its path
    # placeholder is replaced w/ our binary's location. tag is parsed from the asset url logged
    # for the binary actually installed:
    tag="$(grep -oP 'github\.com/tridactyl/native_messenger/releases/download/\K[^/]+(?=/native_main-Linux)' "$GIT_RLS_LOG" | tail -1)"
    [[ -n "$tag" ]] || { err "couldn't resolve installed tridactyl native_main release tag from [$GIT_RLS_LOG]"; return 1; }
    manifest="$(curl "${CURL_COMMON[@]}" "https://raw.githubusercontent.com/tridactyl/native_messenger/${tag}/tridactyl.json")" \
        || { err "fetching tridactyl native messaging manifest for [$tag] failed"; return 1; }
    jq -e --arg path "$data_d/native_main" '
        if .name == "tridactyl" and .path == "REPLACE_ME_WITH_SED" then .path = $path
        else error("unexpected manifest: \(.)") end' <<< "$manifest" >| "$manifest_d/tridactyl.json" \
        || { err "writing tridactyl native messaging manifest failed"; return 1; }
}


# ff & extension configs/customisation
# TODO: conf_dir does not exist during initial full install!
# TODO: consider https://github.com/yokoffing/Betterfox  <-- real cool!
# see also:
# - https://wiki.archlinux.org/title/Firefox/Tweaks
# - https://wiki.archlinux.org/title/Firefox
# - https://github.com/artsyfriedchicken/EdgyArc-fr/
# - https://github.com/sainnhe/dotfiles/tree/master/.firefox
# - https://wiki.archlinux.org/title/Firefox/Profile_on_RAM !!!
#   - note this should be in addition to profile-sync-daemon, see https://wiki.archlinux.org/title/Profile-sync-daemon / https://wiki.archlinux.org/title/Firefox/Profile_on_RAM
# - find how to best move cache to RAM; there's Anything-sync-daemon, but not avail in deb repo
# check out these extensions:
# - https://github.com/mbnuqw/sidebery
# - https://github.com/openstyles/stylus
setup_firefox() {
    local conf_dir profile chrome_d user_js begin end
    local -a prefs

    readonly conf_dir="$HOME/.config/mozilla/firefox"

    # install tridactyl native messenger:  https://github.com/tridactyl/tridactyl#extra-features
    #                                      https://github.com/tridactyl/native_messenger
    # TODO: do we want this? increases attack surface?
    # TODO 2: does ff in flatpak even support this? note native messaging portal is not working in flatpak as of '25: https://github.com/flatpak/xdg-desktop-portal/issues/655
    install_tridactyl_native_messenger
    install_anything_sync

    # the profile our firefox install uses; firefox only creates it on its first start:
    [[ -f "$conf_dir/profiles.ini" ]] && profile="$(awk -F= '/^\[/ {s = /^\[Install/} s && $1 == "Default" {print $2; exit}' "$conf_dir/profiles.ini")"
    if [[ -z "$profile" ]]; then
        report "no firefox profile in [$conf_dir] yet, skipping its config"
        MANUAL_STEPS+=("start firefox once, then re-run ${FUNCNAME[0]}()")
        return 0
    fi
    [[ "$profile" != /* ]] && profile="$conf_dir/$profile"
    is_d "$profile" || return 1

    # about:config prefs; firefox applies user.js on every start. we own the block between
    # the markers & rewrite it on every run:
    prefs=(
        'user_pref("toolkit.legacyUserProfileCustomizations.stylesheets", true);  // load chrome/userChrome.css'
        'user_pref("toolkit.cosmeticAnimations.enabled", false);  // no fullscreen animation'
        'user_pref("full-screen-api.ignore-widgets", true);  // no window decorations in non-fullscreen; still requires the F11 toggle'
        'user_pref("intl.charset.fallback.utf8_for_file", true);  // https://wiki.archlinux.org/title/Mutt#Viewing_HTML ; see neomutt/macros for [iconv -c --to-code=UTF8]'
        # TODO: are these 2 really needed? those addresses could already be blocked by hosts?
        'user_pref("toolkit.telemetry.dap_leader", "127.0.0.1");'
        'user_pref("toolkit.telemetry.dap_helper", "127.0.0.1");'
        # TODO: any point if profile is in memory anyway?
        'user_pref("browser.sessionstore.interval", 600000);  // store session to disk every 10m (default is 15s)'
    )
    user_js="$profile/user.js"
    begin='// BEGIN prov-sh managed prefs'
    end='// END prov-sh managed prefs'
    if [[ -f "$user_js" ]]; then
        sed -i "\\|^${begin}\$|,\\|^${end}\$|d" "$user_js" || { err "removing old managed block from [$user_js] failed"; return 1; }
    fi
    printf '%s\n' "$begin" "${prefs[@]}" "$end" >> "$user_js" || { err "writing [$user_js] failed"; return 1; }

    # custom css/styling, see https://github.com/MrOtherGuy/firefox-csshacks
    # its modules only apply once @import'ed in chrome/userChrome.css (which the repo
    # .gitignores, so pulls never touch it); see its userChrome_example.css for upstream's
    # example set, and https://mrotherguy.github.io/firefox-csshacks/ to browse modules:
    chrome_d="$profile/chrome"
    clone_or_pull_repo  MrOtherGuy/firefox-csshacks  "$chrome_d/" || return 1
    if [[ ! -e "$chrome_d/userChrome.css" ]]; then
        printf '%s\n' \
            '/* @import modules from chrome/ here, before any other rules, e.g.:' \
            ' *   @import url(chrome/autohide_menubar.css);' \
            ' * see userChrome_example.css for an example set. */' >| "$chrome_d/userChrome.css" || return 1
    fi
}


# note plocate has its db in /var/lib/plocate
# db indexing is managed by systemd, see $ systemctl status plocate-updatedb.timer
configure_updatedb() {
    local conf
    local -a values

    readonly conf='/etc/updatedb.conf'
    is_f -n "$conf" || return 1

    _update_key() {
        local key line i modified
        key="$1"

        line="$(grep -Po "^${key}=\"\K.*(?=\"$)" "$conf")"  # extract the value between quotes
        for i in "${values[@]}"; do
            [[ "$line" =~ ([[:space:]]|^)"$i"([[:space:]]|$) ]] && continue  # path already included; note quoted part is matched literally
            line+="${line:+ }$i"
            modified=1
        done

        if [[ -n "$modified" ]]; then
            exe "sudo sed -i --follow-symlinks '/^${key}=.*$/d' '$conf'"  # nuke previous setting
            exe "echo '${key}=\"$line\"' | sudo tee -a '$conf' > /dev/null"
        fi
    }

    #values=(/mnt /run/media /media /var/cache /data/seafile-data "$HOME/.cache" "$BASE_DATA_DIR/nocow/container-storage" "$BASE_DATA_DIR/nocow/dev-container-storage" "$BASE_DATA_DIR/nocow/mail")
    values=(/mnt /run/media /media /var/cache /data/seafile-data "$HOME/.cache" "$BASE_DATA_DIR/nocow")  # paths to be added to PRUNEPATHS definition
    is_btrfs && values+=(/home/.snapshots /.snapshots)  # */.snapshots are snapper/btrfs locations
    _update_key PRUNEPATHS

    values=(.git .bzr .hg .svn)  # names to be added to PRUNENAMES definition
    _update_key PRUNENAMES
}


# add our USER to given group, if not already in it
add_to_group() {
    local group="$1"
    if ! id -Gn "$USER" | tr ' ' '\n' | grep -Fxq -- "$group"; then
        exe "sudo adduser $USER $group" || return $?
    fi
}


add_group() {
    local group opt OPTIND
    local -a opts

    while getopts 's' opt; do
        case "$opt" in
            s) opts+=('--system') ;;
            *) return 1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    group="$1"

    # note exit 9 means group exists
    exe -c 0,9 "sudo groupadd ${opts[*]} $group" || return $?
}


add_user() {
    local user opt OPTIND
    local -a opts

    while getopts 'sg:' opt; do
        case "$opt" in
            s) opts+=('--system') ;;
            g) opts+=('--groups' "$OPTARG") ;;  # comma-separated list of groups
            *) return 1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    user="$1"

    if ! id -- "$user" &>/dev/null; then
        # note useradd exits w/ 9 just like groupadd if target already exists
        exe "sudo useradd --no-create-home ${opts[*]} --shell /bin/false --user-group $user" || return $?
    fi
    return 0
}


# do not disable swap, read https://chrisdown.name/2018/01/02/in-defence-of-swap.html
# - atop in logging mode can also show you which applications are having their pages swapped out in the SWAPSZ column
#
# Also note there are userspace OOM killers to help system not hand on memory exhaustion. e.g.:
# - https://github.com/rfjakob/earlyoom
#   - popular alternative, written in C
# - systemd-oomd: https://man7.org/linux/man-pages/man8/systemd-oomd.service.8.html
# - https://github.com/facebookincubator/oomd
# - https://github.com/hakavlad/nohang
#
# NOTE: as of '25, we just install systemd-zram-generator that configures us a zram
setup_swappiness() {
    local target current

    readonly target=100  # on spinning disks you'd want to set this lower; believe kernel default is 60
    current="$(</proc/sys/vm/swappiness)"
    is_digit "$current" || { err "couldn't find current swappiness value, not a digit: [$current]"; return 1; }
    [[ "$target" == "$current" ]] && return 0

    _sysctl_conf '50-swappiness.conf' 'vm.swappiness' "$target"
}


# configs & settings that can/need to be installed  AFTER  the related programs have
# been installed.
#
# note that this block overlaps logically a bit with setup_config_files() (though
# that function should contain configuration that doesn't depend on some programs
# being installed beforehand; also, should be mostly dependent on config files being
# pulled with chezmoi);
post_install_progs_setup() {

    is_native && install_acpi_events   # has to be after install_progs(), so acpid is already insalled and events/ dir present;
    enable_network_manager
    is_native && install_nm_dispatchers  # has to come after install_progs; otherwise NM wrapper dir won't be present  # TODO: do we want to install these only on native systems?
    #is_native && exe -i "sudo alsactl init"  # TODO: cannot be done after reboot and/or xsession.
    #is_native && is_pkg_installed mopidy && setup_mopidy
    [[ "$MODE" -eq 1 ]] && is_native && is_pkg_installed lm-sensors && exe 'sudo sensors-detect --auto'   # answer enter for default values (this is lm-sensors config)
    is_pkg_installed 'command-not-found' && exe 'sudo apt-file update && sudo update-command-not-found'
    increase_inotify_watches_limit         # for intellij IDEA
    allow_user_run_dmesg
    #increase_ulimit
    #enable_unprivileged_containers_for_regular_users
    setup_tcpdump
    setup_nvim
    #setup_keyd
    is_pkg_installed wireshark && add_to_group wireshark         # add user to wireshark group, so it could be run as non-root;
                                                # (implies wireshark is installed with allowing non-root users
                                                # to capture packets - it asks this during installation); see https://github.com/wireshark/wireshark/blob/master/packaging/debian/README.Debian
                                                # if wireshark is installed manually/interactively, then installer asks whether
                                                # non-root users should be allowed to dump packets; this can later be reconfigured
                                                # by running  $ sudo dpkg-reconfigure wireshark-common
                                                # TODO: in order to avoid this extra step, see how to preseed debconf database.
                                                #       basically: install manually, then extract debconf stuff: $debconf-get-selections | grep wireshark
                                                #       then before auto-install, set it via :$ echo ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true | sudo debconf-set-selections
                                                #       see also https://unix.stackexchange.com/a/96227
                                                #       note debconf-get-selections is provided by debconf-utils pkg;

    #exe "newgrp wireshark"                  # log us into the new group; !! will stop script execution
    is_native && is_pkg_installed virtualbox && add_to_group vboxusers   # add user to vboxusers group (to be able to pass usb devices for instance); (https://wiki.archlinux.org/index.php/VirtualBox#Add_usernames_to_the_vboxusers_group)
    is_virtualbox && add_to_group vboxsf  # add user to vboxsf group (to be able to access mounted shared folders);
    #exe "newgrp vboxusers"                  # log us into the new group; !! will stop script execution
    #configure_ntp_for_work  # TODO: confirm if ntp needed in WSL
    is_native && config_fw
    verify_nsswitch
    #add_to_group fuse  # not needed anymore?
    setup_firefox
    configure_updatedb
    setup_apparmor
    setup_earlyoom
    setup_bubblebox
    is_pkg_installed needrestart && setup_needrestart  # TODO: should we include needrestart pkg?
    setup_secret_service
    setup_xsecurelock
    is_native && setup_smartd
    is_secure_boot && setup_mok  # otherwise e.g. dkms dirs won't be there
    is_pkg_installed mpv && setup_mpv
    is_pkg_installed glances && sudo systemctl mask --now glances.service  # do not start the glances server
}


install_ssh_server_or_client() {
    while true; do
        select_items -s -h 'installing ssh. what do you want to do' client-side server-side
        if [[ -n "$__SELECTED_ITEMS" ]]; then
            break
        elif confirm 'no items were selected; quit SSH setup?'; then
            return
        fi
    done

    case "$__SELECTED_ITEMS" in
        'server-side') install_ssh_server ;;
        'client-side') install_sshfs ;;
    esac
}


install_nfs_server_or_client() {
    while true; do
        select_items -s -h 'installing nfs. what do you want to do' client-side server-side
        if [[ -n "$__SELECTED_ITEMS" ]]; then
            break
        elif confirm 'no items were selected; quit NFS setup?'; then
            return
        fi
    done

    case "$__SELECTED_ITEMS" in
        'server-side') install_nfs_server ;;
        'client-side') install_nfs_client ;;
    esac
}


# https://github.com/rfjakob/earlyoom
# early oom daemon
#
# - test OOM via `tail /dev/zero`
#
# for logs: `sudo journalctl -u earlyoom`
setup_earlyoom() {
    local conf file
    conf='/etc/default/earlyoom'
    file="$CZ_DOTFILES/config_files/earlyoom"

    is_f -nm 'cannot configure earlyoom' "$conf" "$file" || return 1
    exe "sudo install -m644 -CT '$file' '$conf'" || { err "installing [$file] failed w/ $?"; return 1; }

    # as the default systemd service is hardened, we need a drop-in to allow access to our notifier script:
    is_f -nm 'cannot configure earlyoom systemd service' /usr/lib/systemd/system/earlyoom.service || return 1  # installed by the package
    # note drop-in dirs are looked up in all unit paths, regardless of where the unit itself
    # lives; /etc is the admin's, /usr/lib the package's.
    # (as for sudo's -C opt, see https://stackoverflow.com/a/39549585/1803648)
    sudo -C64 install -DCTm644 <(cat <<EOF
# require the user manager, so its notification bus proxy (dbus-proxy@notify.service)
# is available at launch to bind to; requires user linger to be enabled! Ordering after
# user@ suffices: the user manager is only considered started once its bus proxies are up
# (they're part of its dbus-proxies.target, which comes before basic.target):
[Unit]
Wants=user@$EUID.service
After=user@$EUID.service
[Service]
RestartSec=5
# note we run as our regular user just so the notification script is able to push
# notifs over the session bus.
DynamicUser=false
User=$USER
# we need tmpfs so dirs under /home/$USER/... can be bound:
ProtectHome=tmpfs
# allow access to our notifier script, as default service hardening hides it.
# /data/scripts/shell contains e.g. our shell __utils that's imported by many scripts/services;
# likewise, ~/.config/shell contains stuff (like env vars) referenced from /etc our scripts use
BindReadOnlyPaths=$BASE_DATA_DIR/scripts  $HOME/.config/shell
# mount the notification-only bus proxy's dir over our runtime dir, so the bus at
# /run/user/$EUID/bus (picked up by ~/.config/shell/env_vars) is the filtered proxy, not the real
# session bus; the proxy dir survives proxy restarts, unlike a bind of the socket itself.
# '-' prefix: if the proxy isn't running, earlyoom still starts, just w/o notifications:
BindReadOnlyPaths=-/run/user/$EUID/dbus-proxy/notify:/run/user/$EUID
EOF
) /etc/systemd/system/earlyoom.service.d/10-allow-access-to-scripts-and-bus.conf || { err "installing earlyoom service drop-in config failed w/ $?"; return 1; }

    exe 'sudo systemctl daemon-reload'
    exe 'sudo systemctl try-restart earlyoom.service'
}


# record given item's version as installed in $GIT_RLS_LOG (replacing its previous
# entry), so is_installed() can skip it next time.
#
# $1 - item id
# $2 - version
add_to_dl_log() {
    local id="$1" ver="$2"

    # exact id match, as ids may contain regex metachars (e.g. 'cht.sh'); note we write
    # back through the log path, in case it's a symlink:
    if [[ -s "$GIT_RLS_LOG" ]]; then
        awk -F'\t' -v id="${id}:" '$1 != id' "$GIT_RLS_LOG" > "$GIT_RLS_LOG.tmp" \
            && cat -- "$GIT_RLS_LOG.tmp" > "$GIT_RLS_LOG" && rm -- "$GIT_RLS_LOG.tmp"
    fi
    echo -e "${id}:\t${ver}\t$(date +'%d %b %Y %R')" >> "$GIT_RLS_LOG"
}


# record a git release asset fetched by _fetch_release_common() as pending
# installation. as that runs in a subshell, the caller confirms successful
# installation via dl_log_commit(), only after which the version is logged;
# that way failed installations get retried on next run.
#
# $1 - path of the fetched asset, as returned to the caller
# $2 - installation id
# $3 - version
_dl_log_pending() {
    [[ -n "$GIT_RLS_PENDING" ]] || { add_to_dl_log "$2" "$3"; return; }  # e.g. sourced as a library
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$GIT_RLS_PENDING"
}


# confirm successful installation of an asset returned by fetch_release_from_git()
# et al, logging its version. no-op if nothing's pending for it (e.g. fetched w/ -s).
#
# $1 - path of the asset as returned by fetch_release_from_git()
dl_log_commit() {
    local path="$1" id ver

    [[ -s "$GIT_RLS_PENDING" ]] || return 0
    IFS=$'\t' read -r id ver < <(awk -F'\t' -v p="$path" '$1 == p {print $2 "\t" $3; exit}' "$GIT_RLS_PENDING")
    [[ -n "$id" ]] || return 0
    add_to_dl_log "$id" "$ver"
    awk -F'\t' -v p="$path" '$1 != p' "$GIT_RLS_PENDING" > "$GIT_RLS_PENDING.tmp" && mv -- "$GIT_RLS_PENDING.tmp" "$GIT_RLS_PENDING"
}


# whether given version of given item has already been installed, as per $GIT_RLS_LOG;
# typically used as `is_installed "$ver" "$id" && return 2`
#
# $1 - version
# $2 - item id, e.g. git user/repo
#
# returns 0 if installed, 1 if not, 2 on bad args
is_installed() {
    local ver="$1" id="$2"

    [[ "$#" -eq 2 && -n "$ver" ]] || { err "2 non-empty args needed for ${FUNCNAME[0]}()" -1; return 2; }  # sanity
    # exact match on both fields, e.g. ver 1.2.1 must not match logged 1.2.10:
    if awk -F'\t' -v id="${id}:" -v ver="$ver" '$1 == id && $2 == ver {f=1; exit} END {exit !f}' "$GIT_RLS_LOG" 2>/dev/null; then
        report "[${COLORS[GREEN]}$ver${COLORS[OFF]}] already processed, skipping ${id:+${COLORS[YELLOW]}${id}${COLORS[OFF]} }installation..." -1
        return 0
    fi
    return 1
}


# whether given apt package is installed
#
# $1 - package name
is_pkg_installed() {
    # TODO: consider considerably faster [[ "$(dpkg-query -Wf '${db:Status-Status}' "$*" 2>/dev/null)" == installed ]]
    #       or:
              #local res="$(apt-cache -qq policy "$*" 2>/dev/null)"
              #[[ -n "$res" && "$res" != *'Installed: (none)'* ]]
    apt list -qq --installed "$*" 2>/dev/null | grep -q .
}


# unhold pkg if it's being held
unhold_pkg() {
    local pkg="$1"
    if apt-mark showhold | grep -qx "$pkg"; then
        exe "sudo apt-mark unhold '$pkg'"
    fi
}


# Fetch last/latest tag of given git repo.
# from https://stackoverflow.com/a/12704727/1803648
#
# @param {string}  url  git repo url
#
# @returns {string} last git tag
# @returns {bool} false if anything went wrong
get_git_tag() {
    local repo="$1" tag

    # NOTE: it filters for semver tag format only; perhaps change to `git -c 'versionsort.suffix=-' ls-remote --exit-code --tags --sort='v:refname' "$repo"`?
    if ! tag="$(git -c 'versionsort.suffix=-' \
            ls-remote --exit-code --refs --sort='version:refname' --tags "$repo" '*.*.*' \
            | tail --lines=1 \
            | cut --delimiter='/' --fields=3)" || ! is_single "$tag"; then
        err "fetching [$repo] latest tag failed"
        return 1
    fi

    echo -n "$tag"
}

# Fetch the sha of HEAD of given git repo.
#
# @param {string}  url  git repo url
#
# @returns {string} url's HEAD git sha
# @returns {bool} false if anything went wrong
get_git_sha() {
    local repo="$1" sha

    [[ -z "$repo" ]] && { err "no repo url provided"; return 1; }
    if ! sha="$(git ls-remote --exit-code "$repo" HEAD | cut -f1)" || ! is_single "$sha"; then
        err "fetching [$repo] HEAD sha failed"
        return 1
    fi

    echo -n "$sha"
}

###################
# UTILS (contains no setup-related logic)
###################

# prompt for y/n; returns 0 on yes, 1 on no or EOF.
# if is_noninteractive, then reads w/ a timeout and falls back to the -d default.
#
# -d Y|N  - default answer, only used in non-interactive mode
# -t sec  - read timeout in non-interactive mode; defaults to 2
# $1      - optional question to print
confirm() {
    local msg yno opt OPTIND default timeout

    timeout=2  # default
    while getopts 'd:t:' opt; do
        case "$opt" in
           d) default="$OPTARG" ;;
           t) timeout="$OPTARG" ;;
           *) print_usage; return 1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    readonly msg=${1:+"\n$1"}

    while true; do
        [[ -n "$msg" ]] && >&2 echo -e "$msg"

        if is_noninteractive; then
            read -r -t "$timeout" yno || yno="$default"  # timed out or EOF
            [[ -z "$yno" ]] && yno="$default"
            [[ -z "$yno" ]] && { err "no answer nor default given in non-interactive mode, assuming [no]" "->"; return 1; }
        else
            read -r yno || { err 'EOF on stdin, assuming [no]' "->"; return 1; }
        fi

        case "$(tr '[:lower:]' '[:upper:]' <<< "$yno")" in
            Y | YES)
                report "Ok, continuing..." "->";
                return 0 ;;
            N | NO)
                >&2 echo "Abort.";
                return 1 ;;
            *)  err "incorrect answer; try again. (y/n accepted)" "->" ;;
        esac
    done
}


# err() & exit 1; see Conventions at the top for $2
fail() {
    local msg caller_name

    readonly msg="$1"
    caller_name="$2"  # OPTIONAL

    if [[ -z "$caller_name" || "$caller_name" =~ ^-[0-9]+$ ]]; then
        local stack=1
        [[ -n "$caller_name" ]] && (( stack += ${caller_name:1} ))
        caller_name="$(funname "$stack")"
        [[ -n "$caller_name" ]] && caller_name="fail @ $caller_name" || caller_name=ERR
    fi

    err "$msg" "$caller_name"  # note caller_name has to be resolved by the time err() is invoked from here
    exit 1
}



# print error msg to stderr (& execution log); see Conventions at the top for $2
err() {
    local msg caller_name

    readonly msg="$1"
    caller_name="$2"  # OPTIONAL

    if [[ -z "$caller_name" || "$caller_name" =~ ^-[0-9]+$ ]]; then
        local stack=1
        [[ -n "$caller_name" ]] && (( stack += ${caller_name:1} ))
        caller_name="$(funname "$stack")"
    fi

    [[ "$LOGGING_LVL" -ge 10 ]] && echo -e "    ERR LOG: ${caller_name:+[$caller_name]: }$msg" >> "$EXECUTION_LOG"
    echo -e "${COLORS[RED]}${caller_name:-ERR}:${COLORS[OFF]} ${msg:-Abort}" 1>&2
}


# print info msg to stderr (& execution log); see Conventions at the top for $2
report() {
    local msg caller_name

    readonly msg="$1"
    caller_name="$2"  # OPTIONAL

    if [[ -z "$caller_name" || "$caller_name" =~ ^-[0-9]+$ ]]; then
        local stack=1
        [[ -n "$caller_name" ]] && (( stack += ${caller_name:1} ))
        caller_name="$(funname "$stack")"
    fi

    [[ "$LOGGING_LVL" -ge 10 ]] && echo -e "OK LOG: ${caller_name:+[$caller_name]: }$msg" >> "$EXECUTION_LOG"
    >&2 echo -e "${COLORS[YELLOW]}${caller_name:-INFO}:${COLORS[OFF]} ${msg:-"--info lvl message placeholder--"}"
}


# this is to avoid the warning apt prints when installing:
# > Download is performed unsandboxed as root...
#
# see https://askubuntu.com/a/908825
# see https://unix.stackexchange.com/questions/468807/strange-error-in-apt-get-download-bug
# TODO: consider removing
sanitize_apt() {
    local target="$1"

    if ! [[ -e "$target" ]]; then
        err "tried to sanitize [$target] for apt, but it doesn't exist"
        return 1
    fi

    exe "sudo chown -R _apt:root '$target'"
    exe "sudo chmod -R 700 '$target'"
}


_sanitize_ssh() {
    is_d -m "cannot sanitize it" "$HOME/.ssh" || return 1
    find -L "$HOME/.ssh/" -maxdepth 25 \( -type f -o -type d \) -exec chmod 'u=rwX,g=,o=' -- '{}' \+
}


# check whether _any_ key is loaded to ssh-agent.
# or to check specific key: `ssh-add -L | grep -Eq '^\S+\s+\S+\s+first\.name@gmail\.com$'`
is_ssh_key_loaded() {
    ssh-add -l &>/dev/null
}


# Check whether the client is connected to the internet
check_connection() {
    local timeout ip

    timeout=3  # in seconds
    ip='http://www.google.com'
    wget --no-check-certificate -q --user-agent="$USER_AGENT" --spider \
        --timeout=$timeout -- "$ip" &>/dev/null  # works in networks where ping is not allowed
}


# https://docs.github.com/en/authentication/connecting-to-github-with-ssh/generating-a-new-ssh-key-and-adding-it-to-the-ssh-agent
# or: https://support.atlassian.com/bitbucket-cloud/docs/set-up-personal-ssh-keys-on-linux/
generate_ssh_key() {
    local comment

    if is_ssh_key_loaded; then
        confirm -d N "some key(s) are already loaded to agent; still generate key?" || return 1
    fi

    cmd_avail ssh-keygen || { err "ssh-keygen is not installed; won't generate ssh key."; return 1; }
    report 'generating ssh key...'
    while [[ -z "$comment" ]]; do
        read -rp 'enter a comment (e.g. your mail): ' comment
    done

    exe "ssh-keygen -t ed25519 -C '$comment'" || return $?
    #_sanitize_ssh
}


# required for common point of logging and exception catching.
#
#  -i       ignore erroneous exit - in this case still exits 0 and doesn't log
#           on ERR level to exec logfile
#  -c code  provide value of successful exit code (defaults to 0); may be comma-separated
#           list of values if multiple exit codes are to be considered a success.
#  -r       return the original return code in order to catch the code even when
#           -c <code> or -i options were passed
#  -s       silent stdout - do not print
exe() {
    local opt OPTIND cmd e ignore_errs retain_code silent ok_code
    local -a ok_codes

    ok_codes=(0)  # default
    while getopts 'irsc:' opt; do
        case "$opt" in
           i) ignore_errs=1 ;;
           r) retain_code=1 ;;
           s) silent=1 ;;
           c) IFS=',' read -ra ok_codes <<< "$OPTARG"
              for ok_code in "${ok_codes[@]}"; do
                is_digit "$ok_code" || { err "non-digit ok_code arg passed to ${FUNCNAME[0]}: [$ok_code]"; return 1; }
                [[ "${#ok_code}" -gt 3 ]] && { err "too long ok_code arg passed to ${FUNCNAME[0]}: [$ok_code]"; return 1; }
              done ;;
           *) err "unexpected opt [$opt] passed to ${FUNCNAME[0]}"; return 1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    # trim leading-trailing whitespace of the whole cmd, not of each line, so indentation
    # within multi-line cmds (e.g. heredocs) is retained:
    cmd="${1##+([[:space:]])}"
    readonly cmd="${cmd%%+([[:space:]])}"

    [[ -z "$silent" ]] && >&2 echo -e "${COLORS[GREEN]}-->${COLORS[OFF]} exe [${COLORS[YELLOW]}${cmd}${COLORS[OFF]}]"
    # TODO: collect and log command execution stderr?
    eval "$cmd"
    readonly e=$?

    if [[ -z "$ignore_errs" ]] && ! list_contains "$e" "${ok_codes[@]}"; then
        if [[ "$LOGGING_LVL" -ge 1 ]]; then
            echo -e "    ERR CMD: [$cmd] (exit code [$e])" >> "$EXECUTION_LOG"
            echo -e "        LOC: [$(pwd -P)]" >> "$EXECUTION_LOG"
        fi

        err "command exited w/ [$e]"
        return $e
    fi

    [[ "$LOGGING_LVL" -ge 10 ]] && echo "OK CMD: $cmd" >> "$EXECUTION_LOG"
    [[ -n "$retain_code" ]] && return $e || return 0
}


# Provides an interface user can select items with.
#
# Opts:
#    s - force single item selection; by default multiples can be selected;
#    h - header/topic to print next to list of options to choose from;
#
# @param {string...}     options  list of options user can choose from.
#
# @returns {bool}  false if no items were selected or single empty selection was passed.
#                  doesn't return selected values, but defines global __SELECTED_ITEMS
#                  array that contains list of user selected items.
#
# original version stolen from http://serverfault.com/a/298312
# TODO: instead of bash, use whiptail or dialog, but former preferred
#       e.g.  TERM=ansi whiptail --title "Example Dialog" --infobox "This is an example of an info box" 8 78
select_items() {
    local opt OPTIND is_single_selection hdr

    hdr='Available options:'  # default

    while getopts 'sh:' opt; do
        case "$opt" in
           s) is_single_selection=1 ;;
           h) hdr="$OPTARG" ;;
           *) echo -e "unexpected opt [$opt] passed to ${FUNCNAME[0]}"; return 1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    __SELECTED_ITEMS=()  # reset
    local -a options=("$@")
    [[ "$hdr" != *: ]] && hdr+=':'
    hdr="${COLORS[BLUE]}${COLORS[BOLD]}${hdr}${COLORS[OFF]}"

    if [[ -z "${options[*]}" ]]; then
        return 1
    elif [[ "${#options[@]}" -eq 1 ]]; then
        __SELECTED_ITEMS+=("${options[0]}")
        return 0
    fi

    if cmd_avail fzf; then
        local opts out

        opts="$FZF_DEFAULT_OPTS --height 50%"
        [[ -n "$is_single_selection" ]] && opts+=' --no-multi' || opts+=' --multi'

        out="$(printf '%s\n' "${options[@]}" | FZF_DEFAULT_OPTS="$opts" fzf --header "$hdr")" || return 1
        mapfile -t __SELECTED_ITEMS <<< "$out"
    else  # bash-only selection prompt
        local i prompt msg num
        local -a choices

        __menu() {
            local i

            echo -e '\n---------------------'
            echo "$hdr"

            #for i in "${!options[@]}"; do
            for ((i = ${#options[@]} - 1; i >= 0; i--)); do
                printf '%3d%s) %s\n' "$((i+1))" "${choices[i]:- }" "${choices[i]:+${COLORS[BOLD]}}${options[i]}${COLORS[OFF]}"
            done
            if [[ "$msg" ]]; then echo "$msg"; fi
        }

        if [[ -n "$is_single_selection" ]]; then
            readonly prompt="Check an option, only 1 item can be selected (again to uncheck, ENTER when done): "
        else
            readonly prompt="Check an option, multiple items allowed (again to uncheck, ENTER when done): "
        fi

        while __menu && read -rp "$prompt" num && [[ "$num" ]]; do
            [[ "$num" != *[![:digit:]]* ]] &&
            (( num = 10#$num, num > 0 && num <= ${#options[@]} )) ||  # 10#: as input w/ leading 0 (e.g. 08) would be parsed as octal
            { msg="${COLORS[RED]}Invalid option: ${COLORS[BOLD]}${num}${COLORS[OFF]}"; continue; }
            ((num--)); msg="[${COLORS[YELLOW]}${COLORS[BOLD]}${options[num]}${COLORS[OFF]}] was ${choices[num]:+un}checked"

            if [[ -n "$is_single_selection" ]]; then
                # un-select others to enforce single item only:
                for i in "${!choices[@]}"; do
                    [[ "$i" -ne "$num" ]] && choices[i]=''
                done
            fi

            [[ "${choices[num]}" ]] && choices[num]='' || choices[num]="${COLORS[PURPLE]}${COLORS[BOLD]}>${COLORS[OFF]}"
        done

        # collect the selections:
        for i in "${!options[@]}"; do
            [[ -n "${choices[i]}" ]] && __SELECTED_ITEMS+=( "${options[i]}" )
        done

        unset __menu  # to keep the inner function really an inner one (ie private).
    fi

    [[ "${#__SELECTED_ITEMS[@]}" -eq 0 ]] && return 1 || return 0
}


remove_items_from_list() {
    local i j
    local -
    set -o noglob  # lists are passed as strings

    [[ "$#" -ne 2 ]] && { err "exactly 2 args required"; return 1; }

    # shellcheck disable=SC2206  # word splitting intended
    local -a orig_list=( $1 )
    # shellcheck disable=SC2206
    local -ar elements_to_remove=( $2 )

    for i in "${!orig_list[@]}"; do
        for j in "${elements_to_remove[@]}"; do
            [[ "$j" == "${orig_list[i]}" ]] && unset 'orig_list[i]'  # quoted, as w/ nullglob unquoted [i] glob would expand to nothing
        done
    done

    echo "${orig_list[*]}"
}


# deprecated by aunpack?
extract() {
    local file

    readonly file="$*"

    if [[ -z "$file" ]]; then
        err "gimme file to extract plz."
        return 1
    elif [[ ! -f "$file" || ! -r "$file" ]]; then
        err "[$file] is not a regular file or read rights not granted."
        return 1
    fi

    case "$file" in
        *.tar.bz2) tar xjf "$file" ;;
        *.tar.gz) tar xzf "$file" ;;
        *.tar.xz) tar xpvf "$file" ;;
        *.bz2) bunzip2 -k -- "$file" ;;
        *.rar) unrar x "$file" ;;
        *.gz) gunzip -kd -- "$file" ;;
        *.tar) tar xf "$file" ;;
        *.tbz|*.tbz2) tar xjf "$file" ;;
        *.tgz) tar xzf "$file" ;;
        *.zip) unzip -- "$file" ;;
        *.7z) 7z x -- "$file" ;;
        *.Z) uncompress -- "$file" ;;
        *) err "[$file] cannot be extracted; this filetype is not supported."
           return 1 ;;
    esac
}


is_server() {
    [[ "$HOSTNAME" == *'server'* ]]
}


# Checks whether system is a laptop.
#
# @returns {bool}   true if system is a laptop.
is_laptop() {
    local d
    for d in /sys/class/power_supply /proc/acpi/battery; do
        [[ -d "$d" ]] && find "$d" -mindepth 1 -maxdepth 1 -name 'BAT*' -print -quit 2>/dev/null | grep -q . && return 0
    done

    # note we're checking /sys/class/power_supply/battery/status for WSL
    for d in /sys/class/power_supply/battery/status /sys/module/battery/initstate; do
        [[ -f "$d" ]] && return 0
    done

    return 1
}


# see https://unix.stackexchange.com/a/630956
#     https://github.com/AppImage/AppImageSpec/blob/master/draft.md#type-2-image-format
is_appimage() {
    local file i

    readonly file="$1"

    [[ $# -ne 1 ]] && { err "exactly 1 argument (node path) required."; return 1; }
    is_f -n "$file" || return 1
    check_progs_installed  xxd || return 2

    #i="$(xxd "$file" 2>/dev/null | head -1)"   # note likely exits w/ code 3
    i="$(xxd -l 12 -- "$file")"
    #grep -q '^00000000: 7f45 4c46 0201 0100 4149 0200' <<< "$i"    # only verifies appimage type 2 format, i.e. w/ magic hex 0x414902
    grep -q '^00000000: 7f45 4c46 0201 0100 4149 0[12]00' <<< "$i"  # also includes appimage type 1 format, i.e. w/ magic hex 0x414901
}


# Checks whether system is a thinkpad laptop.
#
# @returns {bool}   true if system is a thinkpad laptop.
is_thinkpad() {
    local out
    check_progs_installed  dmidecode || return 2
    is_laptop || return 1
    out="$(sudo dmidecode -t system)" || return 1  # capture first; piping into grep -q could SIGPIPE dmidecode
    [[ "$out" == *ThinkPad* ]]
}


# Checks whether system is running in WSL.
#
# @returns {bool}   true if we're running inside Windows.
is_windows() {
    if [[ -z "$_IS_WIN" ]]; then
        is_f -m 'cannot test if windows' /proc/version || return 2
        grep -Eq '[Mm]icrosoft|WSL' /proc/version &>/dev/null
        readonly _IS_WIN=$?
    fi

    return $_IS_WIN
}


# Checks whether system is virtualized (including WSL)
# see also: virt-what, $ systemd-detect-virt (latter detects also systemd- and  containerised isolations)
#
# @returns {bool}   true if we're running in virt mode.
is_virt() {
    if [[ -z "$_IS_VIRT" ]]; then
        is_f -m 'cannot test if virtualized' /proc/cpuinfo || return 2
        grep -qE '^flags.*\s+hypervisor' /proc/cpuinfo &>/dev/null  # detects all virtualizations, including WSL
        readonly _IS_VIRT=$?
    fi

    return $_IS_VIRT
}


# Checks whether system is running in _virtualbox_ (not just in any virtualization)
#
# @returns {bool}   true if we're running in a virtualbox vm
is_virtualbox() {
    if [[ -z "$_IS_VIRTUALBOX" ]]; then
        is_virt && lspci | grep -qi virtualbox
        readonly _IS_VIRTUALBOX=$?
    fi

    return $_IS_VIRTUALBOX
}


# Checks whether we're running native, ie we're not running in
# vbox, hyper-v, wsl et al.
#
# @returns {bool}   true if we're native.
is_native() {
    if [[ -z "$_IS_NATIVE" ]]; then
        ! is_windows && ! is_virt
        readonly _IS_NATIVE=$?
    fi

    return $_IS_NATIVE
}


# whether we're using BTRFS
#
# returns 2 if /etc/fstab is missing or empty, i.e. undeterminable
#
# TODO: depend on fstab or /run/systemd/generator/ contents?
is_btrfs() {
    local fstab='/etc/fstab'
    is_f -n "$fstab" || return 2
    grep -Eq '\bbtrfs\b' "$fstab"
}


is_64_bit() {
    # also could do  $ [[ "$(dpkg --print-architecture)" == amd64 ]]
    [[ "$(uname -m)" == x86_64 ]]
}


is_intel_cpu() {
    is_f /proc/cpuinfo || return 2
    grep -Eiq '^vendor_id.*intel' /proc/cpuinfo
}


is_amd_cpu() {
    is_f /proc/cpuinfo || return 2
    grep -Eq '^vendor_id.*AMD' /proc/cpuinfo
}


# Checks whether we're in a git repository.
#
# @returns {bool}  true, if we are in git repo.
is_git() {
    git rev-parse --is-inside-work-tree &>/dev/null
}


is_archive() {
    file --brief "$1" | grep -Eiq 'archive|compressed'
}


# Checks whether we're in graphical environment.
#
# @returns {bool}  true, if we're currently in graphical env.
is_gui() {
    is_x || is_wayland

    # from https://unix.stackexchange.com/a/681480/47501
    #case $((0${DISPLAY:+1} | 0${WAYLAND_DISPLAY:+2})) in
        #1) session=X11 ;;
        #2) session=WAYLAND ;;
        #3) session='both X11 and WAYLAND' ;;
        #*) session='neither X11 nor WAYLAND' ;;
    #esac
}


# @returns {bool}  true, if we're in an x11 session
is_x() {
    is_pkg_installed  xorg  # or xserver-xorg

    # TODO: confirm DISPLAY not set under wayland session!
    #[[ "$XDG_SESSION_TYPE" == x11 || -n "$DISPLAY" ]]
}


# @returns {bool}  true, if we're running in a wayland session
is_wayland() {
    [[ "$XDG_SESSION_TYPE" == wayland || -n "$WAYLAND_DISPLAY" ]]
}


# Checks whether given url is a valid url.
#
# @param {string}  url   url which validity to test.
#
# @returns {bool}  true, if provided url was a valid url.
is_valid_url() {
    # syntax check only, not a safe-for-eval check: shell metachars like ;&| are valid url chars
    local regex='^(https?|ftp|file)://[-A-Za-z0-9\+&@#/%?=~_|!:,.;]*[-A-Za-z0-9\+&@#/%=~_|]$'
    [[ "$1" =~ $regex ]]
}


# Checks whether given IP is a valid ipv4.
# from https://stackoverflow.com/a/13777424
#
# @param {string}  ip   ip which validity to test.
#
# @returns {bool}  true, if provided IP was a valid ipv4.
is_valid_ip() {
    local ip="$1"

    if [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        readarray -t -d '.' ip <<< "$ip"

        # 10#: parse as decimal, as octets w/ leading zeros (e.g. 08) would be parsed as octal
        (( 10#${ip[0]} <= 255 && 10#${ip[1]} <= 255 \
            && 10#${ip[2]} <= 255 && 10#${ip[3]} <= 255 ))
        return $?
    fi

    return 1
}


# did we boot as efi/uefi?
is_efi() {
    [[ -d /sys/firmware/efi ]]
}


# from https://wiki.debian.org/SecureBoot#Has_the_system_booted_via_Secure_Boot.3F
# and https://wiki.debian.org/SecureBoot/VirtualMachine#Checking_if_secure_boot_is_active
#
# note command outputs are captured before grepping, as w/ pipefail an early `grep -q` exit
# could fail the pipeline via SIGPIPE in the writer.
is_secure_boot() {
    local out
    if cmd_avail mokutil; then
        out="$(mokutil --sb-state 2>/dev/null)"
        [[ "$out" == 'SecureBoot enabled'* ]]  # may be followed by more lines, e.g. on shim validation state
    elif cmd_avail bootctl; then
        out="$(bootctl 2>/dev/null)"
        grep -Eiq '^\s*secure boot:\s*enabled' <<< "$out"
    else
        # TODO: this seems to be broken as of '26, at least when uptime is 3d+; only relevant messages are:
        #       > Bluetooth: hci0: Secure boot is enabled
        #       > integrity: Loaded X.509 cert 'Debian Secure Boot CA:
        out="$(sudo dmesg)"  # note need to exec as root as allow_user_run_dmesg() has not been set up yet
        grep -Eiq 'secureboot: secure boot enabled' <<< "$out"
    fi
}


# pass '-s' as first arg to execute as sudo
# pass '-c' if $1 is a dir whose contents should each be symlinked to directory at $2
#
# second arg, the target, should end with a slash if a containing dir is meant to be
# passed, not a literal path to the link-to-be-created. in this case dir needs to exist,
# it doesn't get automatically created
create_link() {
    local opt OPTIND src node target trgt sudo contents e

    while getopts 'sc' opt; do
        case "$opt" in
            s) sudo=sudo ;;
            c) contents=1 ;;
            *) fail "unexpected arg passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    readonly src="${1%/}"
    target="$2"

    local -a srcs
    if [[ -n "$contents" ]]; then
        [[ -d "$src" ]] || { err "source [$src] should be a dir, but is [$(file_type "$src")]"; return 1; }
        [[ -d "$target" ]] || { err "with -c opt, target [$target] needs to be a dir, but is [$(file_type "$target")]"; return 1; }
        [[ "$target" != */ ]] && target+='/'

        for node in "$src/"*; do
            srcs+=("$node")
        done
    else
        srcs=("$src")
    fi

    [[ "$target" == */ ]] && ! $sudo test -d "$target" && { err "if target ends w/ slash, then the dir needs to pre-exist"; return 1; }
    for node in "${srcs[@]}"; do
        if [[ "$target" == */ ]]; then
            trgt="${target}$(basename -- "$node")"
        else
            trgt="$target"
        fi

        $sudo test -h "$trgt" && exe "${sudo:+$sudo }rm -- '$trgt'"  # only remove $trgt if it's already a symlink
        # -T: fail if $trgt is a real dir, instead of creating the link inside it:
        exe "${sudo:+$sudo }ln -sT -- '$node' '$trgt'" || e=1
    done

    return "${e:-0}"
}


__is_work() {
    list_contains "$HOSTNAME" "$WORK_DESKTOP_HOSTNAME" "$WORK_LAPTOP_HOSTNAME"
}


# Checks whether the element is contained in an array/list.
#
# @param {string}        element to check.
# @param {string...}     string list to check passed element in
#
# @returns {bool}  true if array contains the element.
list_contains() {
    local element i

    #[[ "$#" -lt 2 ]] && { err "at least 2 args required"; return 1; }

    readonly element="$1"; shift

    for i; do
        [[ "$i" == "$element" ]] && return 0
    done
    return 1
}


# Checks whether the passed programs are installed on the system.
#
# @param {string...}   list of programs whose existence to check. NOT a bash array!
#
# @returns {bool}  true if ALL the passed programs are installed.
check_progs_installed() {
    local msg_beginning i
    local -a progs_missing

    # Check whether required programs are installed:
    for i; do
        if ! cmd_avail "$i"; then
            progs_missing+=("$i")
        fi
    done

    if [[ "${#progs_missing[@]}" -gt 0 ]]; then
        [[ "${#progs_missing[@]}" -eq 1 ]] && msg_beginning='[1] required program appears' || msg_beginning="[${#progs_missing[@]}] required programs appear"
        err "$msg_beginning not to be installed on the system:\n\t$(build_comma_separated_list "${progs_missing[@]}")\n\nAbort.\n"
        return 1
    fi

    return 0
}


# Checks if given two or more nodes have same checksums.
#
# @param {file...}   list of files/dirs whose equality to check.
#
# @returns {bool}  true if nodes are the same, else false
is_same() {
    local sum benchmark_sum n t

    if [[ "$#" -le 1 ]]; then
        err "at least 2 nodes whose equality to compare required"
        return 1
    fi

    for n; do
        if [[ ! -e "$n" ]]; then
            err "[$n] does not exist, abort"; return 1
        elif [[ "$n" == / ]]; then
            err "do not pass / as a node"; return 1
        fi

        if [[ -z "$t" ]]; then  # i.e. first run
            if [[ -f "$n" ]]; then
                check_progs_installed md5sum || return 2
                readonly t=f
            elif [[ -d "$n" ]]; then
                readonly t=d
            else
                err "only dirs and files supported"; return 1
            fi
        elif [[ ( "$t" == f && ! -f "$n" ) || ( "$t" == d && ! -d "$n" ) ]]; then
            err "all passed nodes need to be of same type"
            return 1
        fi
    done

    for n; do
        if [[ "$t" == f ]]; then
            sum="$(md5sum -- "$n" | cut -d' ' -f 1)" || { err "md5suming [$n] failed with $?"; return 1; }
        else  # we're comparing directories
            # note sumtree() is our own function
            sum="$(sumtree -- "$n" | cut -d' ' -f 1)" || { err "sumtreeing [$n] failed with $?"; return 1; }
        fi

        [[ -z "$sum" ]] && { err "empty checksum for [$n]"; return 1; }
        [[ -n "$benchmark_sum" && "$sum" != "$benchmark_sum" ]] && return 1
        benchmark_sum="$sum"
    done

    return 0
}


# Checks if given files are valid json files
#
# @param {file...}   list of files whose json-sanity to check
#
# @returns {bool}  true if all provided files contain valid json.
is_valid_json() {
    local file

    [[ "$#" -gt 0 ]] || return 2
    command -v jq &>/dev/null || return 2

    for file; do
        # TODO: think nowadays it should be: `jq empty "$file" 2>/dev/null`; although that ones allows for empty string...
        [[ -s "$file" ]] && jq -reM '""' "$file" &>/dev/null || return 1  # https://stackoverflow.com/a/67979464/1803648
    done
    return 0
}

is_json() { is_valid_json "$@"; }


# Checks if given two files are json files of same logical contents
#
# If you want diff, see json_diff()
#
# @param {file1}   first file to compare
# @param {file2}   second file to compare
#
# @returns {bool}  true if given files have same logical json contents
is_same_json() {
    local f1="$1" f2="$2"
    [[ "$#" -eq 2 && -f "$f1" && -f "$f2" ]] || { err "exactly 2 args expected, both json files"; return 1; }
    is_valid_json "$f1" "$f2" || { err "both files need to contain valid json"; return 1; }
    jq -en --slurpfile a "$f1" --slurpfile b "$f2" '$a == $b' &>/dev/null
}


# calculate md5sum of all files recursively from current PWD/given dir;
# note filenames are also taken into account!
#
# consider also py package 'checksumdir'
# https://unix.stackexchange.com/a/35834/47501
sumtree() {
    local f usage OPTIND opt dir e

    f="$(funname)"
    readonly usage="\n$f: get cumulative md5 sum of all files of either
         given directory, or current dir (default)
         Usage: $f  [-h]  [directory]
             -h  show this help\n"

    while getopts 'h' opt; do
        case "$opt" in
           h) echo -e "$usage"; return 0 ;;
           *) echo -e "$usage"; return 1 ;;
        esac
    done
    shift "$((OPTIND-1))"

    readonly dir="$1"
    [[ "$#" -gt 1 ]] && { err "max 1 arg -- a directory -- allowed"; return 1; }

    check_progs_installed find md5sum || return 2

    if [[ -n "$dir" ]]; then
        [[ -d "$dir" ]] || { err "directory [$dir] not a valid dir"; return 1; }
        pushd "$dir" &> /dev/null || return 1  # cd to dir in order to take relative paths
    fi

    if command -v parallel &>/dev/null; then
        find . -type f | parallel -k -n 100 md5sum -- {} | sort -k 2 | md5sum | cut -d' ' -f 1  # speeds up a bit, as it decreases number of calls to md5sum
    else
        find . -type f -exec md5sum -- {} \+ | sort -k 2 | md5sum | cut -d' ' -f 1
    fi
    e=$?

    # to ignore file names; note we could also bake parallel in this command as above
    #find . -type f -exec md5sum {} \; | cut -d' ' -f1 | sort | md5sum

    # if you care also about metadata (ownership, perms), use tar:
    #tar -cf - ./ | md5sum

    # hashdeep alternative:
    #hashdeep -r -l -j0 -c md5 . | md5sum  # follows symlinks by default!

    [[ -n "$dir" ]] && popd &>/dev/null
    return "$e"
}


# Checks whether a process with the given name is running.
#
# @param   {string}  proc   name of the process to check.
#
# @returns {bool}  true, if the process with given name is running.
is_proc_running() {
    local proc="$1"
    [[ -z "$proc" ]] && { err 'process name not provided! Abort.'; return 1; }

    #if pidof "$proc"; then
    pgrep -f -- "$proc" &>/dev/null  # TODO: add -x flag to search for EXACT commands? also,
                                     # -f seems like a bad idea, eg `is_proc_running somecmd`
                                     # would return true if file named 'somecmd' was opened in vim
}


# Checks whether _any_ of the passed programs are installed on the system.
#
# @param {string...}   list of programs whose existence to check. NOT a bash array!
#
# @returns {bool}  true if ANY of the passed programs is installed.
cmd_avail() {
    command -v -- "$@" &>/dev/null
}


# Retries a command on failure.
#
# @param {digit}  retries  number of retries (if 0, then no retries will be made)
# @param {string...}  cmd  command to run
#
# @returns {bool}  false, if command failed to execute successfully after
#                  given attempts.
retry() {
    local -r -i max_attempts="$1"; shift
    local -r cmd="$*"
    local -i attempt_num=1
    local s
    #local -ra cmd=("$@")
    #until "${cmd[@]}"; do

    # TODO: run via exe()
    until eval "$cmd"; do
        if (( attempt_num > max_attempts )); then
            err "Attempt $attempt_num failed and there are no more attempts left!"
            return 1
        else
            [[ "$attempt_num" != 1 ]] && s=s
            report "Attempt $attempt_num failed! Trying again in $attempt_num second${s}..."
            sleep $(( attempt_num++ ))
        fi
        unset s
    done
}


# Builds comma separated list.
# TODO: replaced by join_by()
#
# @param {string...}   list of elements to build string from.
#
# @returns {string}  comma separated list, eg "a, b, c"
build_comma_separated_list() {
    local list="$*"
    echo "${list// /, }"
}


# see https://stackoverflow.com/a/17841619/1803648
join_by() {
    local d=${1-} f=${2-}
    if shift 2; then
        printf %s "$f" "${@/#/$d}"
    fi
}


# Copies given text to system clipboard.
#
# @param {string}  input   text to put to the clipboard.
#
# @returns {bool}  true, if copying to clipboard succeeded.
copy_to_clipboard() {
    local input

    readonly input="$1"

    [[ -n "$DISPLAY" ]] || return 1  # TODO: x11-only

    { cmd_avail xsel && echo -n "$input" | xsel --clipboard; } \
        || { cmd_avail copyq && copyq add "$input" && copyq select 0; } \
        || { cmd_avail xclip && echo -n "$input" | xclip -selection clipboard; } \
        || return 1
    return 0
}


# Create links of files in given directory, into antther dir.
#
# @param {string}  src  directory whose contents should be linked to dest
# @param {string}  dest directory where links of files in $src should be created in.
create_symlinks() {
    local src="$1" dest="$2"
    is_d "$src" "$dest" || return 1

    # Create symlink of every file (note target file will be overwritten no matter what):
    find "$src" -maxdepth 1 -mindepth 1 -type f -printf 'ln -sf -- "%p" "$dest"\n' | dest="$dest" bash
    #find "$src" -maxdepth 1 -mindepth 1 -type f -print | xargs -I '{}' ln -sf -- "{}" "$dest"
}


# Tests whether given directory is empty.
#
# @param {string}  dir   directory whose emptiness to test.
#
# @returns {bool}  true, if directory IS empty.
is_dir_empty() {
    local dir="$1"
    sudo test -d "$dir" || { err "[$dir] is not a valid dir" -1; return 2; }
    sudo find "$dir" -mindepth 1 -maxdepth 1 -print -quit | grep -q . && return 1 || return 0
}


# Checks whether the argument is a non-negative integer.
#
# @param {digit}  arg   argument to check.
#
# @returns {bool}  true if argument is a valid (and non-negative) int.
is_digit() {
    [[ "$*" =~ ^[0-9]+$ ]]
}

# Checks whether the argument is a positive integer.
#
# @param {digit}  arg   argument to check.
#
# @returns {bool}  true if argument is a valid positive digit.
is_positive() {
    is_digit "$*" && [[ "$*" -gt 0 ]]
}


is_noninteractive() {
    [[ -n "$NON_INTERACTIVE" ]]
}


is_interactive() {
    ! is_noninteractive
}


# true until full_install() has completed on this system
is_initial_setup() {
    [[ ! -e "$FULL_INSTALL_MARKER" ]]
}


# Checks whether the provided function name is actually a defined function.
#
# @param {string}   fun     name of the function whose validity to check.
#
# @returns {bool}    true, if provided function name is a valid function.
is_function() {
    #typeset -f "$1" > /dev/null  # should work both in zsh & bash
    [[ "$(type -t -- "$*" 2>/dev/null)" == function ]]
}


funname() {
    local depth="${1:-0}"
    [[ "${#FUNCNAME[@]}" -ge "$((2+depth))" ]] && echo -n "${FUNCNAME[$((1+depth))]}"
}


# whether all given paths are (non-empty/executable) files; checked via sudo.
# prints err for each failing path, unless -q.
#
# -n      - file needs to be non-empty
# -x      - file needs to be executable
# -q      - quiet, don't print errors
# -m msg  - additional message to print on failure
# $@      - paths to check
is_f() {
    local opt nonempty executable msg quiet OPTIND f e m

    while getopts 'nxqm:' opt; do
        case "$opt" in
            n) nonempty=1 ;;
            x) executable=1 ;;
            q) quiet=1 ;;
            m) msg="$OPTARG" ;;  # additional message to print on failure
            *) fail "unexpected opt [$opt] passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    for f; do
        if ! sudo test -f "$f"; then
            if [[ -z "$quiet" ]]; then
                [[ ! -e "$f" ]] && unset m || m=" (but it exists, and is [$(file_type "$f")])"
                err "[$f] not a file${m}${msg:+; $msg}" -1
            fi
            e=1
        elif [[ -n "$nonempty" ]] && ! sudo test -s "$f"; then
            [[ -z "$quiet" ]] && err "[$f] is an empty file${msg:+; $msg}" -1
            e=1
        elif [[ -n "$executable" ]] && ! sudo test -x "$f"; then
            [[ -z "$quiet" ]] && err "[$f] is a nonexecutable file${msg:+; $msg}" -1
            e=1
        fi
    done
    return ${e:-0}
}


# whether all given paths are (non-empty) dirs; checked via sudo.
# prints err for each failing path, unless -q.
#
# -n      - dir needs to be non-empty
# -q      - quiet, don't print errors
# -m msg  - additional message to print on failure
# $@      - paths to check
is_d() {
    local opt nonempty msg quiet OPTIND d e m

    while getopts 'nqm:' opt; do
        case "$opt" in
            n) nonempty=1 ;;
            q) quiet=1 ;;
            m) msg="$OPTARG" ;;  # additional message to print on failure
            *) fail "unexpected opt [$opt] passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    for d; do
        if ! sudo test -d "$d"; then
            if [[ -z "$quiet" ]]; then
                [[ ! -e "$d" ]] && unset m || m=" (but it exists, and is [$(file_type "$d")])"
                err "[$d] not a dir${m}${msg:+; $msg}" -1
            fi
            e=1
        elif [[ -n "$nonempty" ]] && is_dir_empty "$d"; then
            [[ -z "$quiet" ]] && err "[$d] is an empty dir${msg:+; $msg}" -1
            e=1
        fi
    done
    return ${e:-0}
}


# remove files we installed on a previous run that no longer have a source, e.g. as
# they were removed or renamed (e.g. to *.disabled) in our repo. installed paths are
# recorded in a per-step manifest; paths that never got into a manifest are never touched.
#
# note callers should pass all the paths they _attempted_ to install, not only the
# successful ones, so a transient install failure doesn't get the old file removed.
#
# -s       - use sudo
# -c cmd   - command executed w/ each stale path as its last arg before its removal,
#            e.g. to disable a systemd unit; its failure doesn't prevent removal
# $1       - manifest name, e.g. 'udev'
# $2...    - paths installed (or attempted) on this run
prune_stale_installs() {
    local opt OPTIND sudo cmd name manifest p
    local -a failed  # stale paths we couldn't remove; kept in manifest, so they're retried next time

    while getopts 'sc:' opt; do
        case "$opt" in
            s) sudo=sudo ;;
            c) cmd="$OPTARG" ;;
            *) fail "unexpected opt [$opt] passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"

    name="$1"; shift
    manifest="${XDG_STATE_HOME:-$HOME/.local/state}/prov/manifests/$name"
    # sanity, e.g. if sources went missing, we don't want to wipe all that was installed:
    (( $# )) || { err "nothing installed for [$name], not pruning stale files"; return 1; }

    if [[ -s "$manifest" ]]; then
        while IFS= read -r p; do
            [[ -n "$p" ]] && ! list_contains "$p" "$@" || continue
            $sudo test -e "$p" || continue
            report "[$p] no longer has a source, removing it..."
            [[ -n "$cmd" ]] && exe "$cmd '$p'"
            exe "${sudo:+sudo }rm -f -- '$p'" || { failed+=("$p"); continue; }
            # remove now-empty systemd drop-in dir:
            if [[ "${p%/*}" == *.@(service|socket|timer|path|mount|automount|swap|target|slice).d ]]; then
                exe -c 0,1 "${sudo:+sudo }rmdir --ignore-fail-on-non-empty -- '${p%/*}' 2>/dev/null"
            fi
        done < "$manifest"
    fi

    ensure_d "${manifest%/*}" || return 1
    printf '%s\n' "$@" "${failed[@]}" >| "$manifest"
}


# create given dir(s) if missing; existing dirs are left untouched.
#
# -s           - use sudo
# -m mode      - mode of created dir(s), e.g. 700
# -o own[:grp] - owner (& group) of created dir(s)
#
# note -m & -o only apply to the leaf dir; missing parents are created w/ defaults.
ensure_d() {
    local opt sudo OPTIND d e mode owner group

    while getopts 'sm:o:' opt; do
        case "$opt" in
            s) sudo=sudo ;;
            m) mode="$OPTARG" ;;
            o) owner="$OPTARG" ;;
            *) fail "unexpected opt [$opt] passed to ${FUNCNAME[0]}()" ;;
        esac
    done
    shift "$((OPTIND-1))"
    [[ "$owner" == *:* ]] && group="${owner#*:}"

    for d; do
        if ! $sudo test -d "$d"; then
            [[ -e "$d" ]] && { err "[$d] exists, but is [$(file_type "$d")]" -1; e=1; continue; }
            # note we set [umask 2] for root to make sure other group can read&traverse created dir; from https://unix.stackexchange.com/a/132201/47501
            # keep this in sync w/ value set in sudoers file, if we modify it there!
            # NOTE: not doing this atm, as we're returning back to default umask AND
            #       it's better to enforce sudo umask via sudoers conf:
            #exe "(${sudo:+umask 2 && sudo }mkdir -p -- '$d')" || e=1
            if [[ -n "$mode$owner" ]]; then
                # install -d sets mode/owner atomically on creation:
                exe "${sudo:+sudo }install -d ${mode:+-m '$mode' }${owner:+-o '${owner%%:*}' }${group:+-g '$group' }-- '$d'" || e=$?
            else
                exe "${sudo:+sudo }mkdir -p -- '$d'" || e=$?
            fi
        fi
    done
    return ${e:-0}
}


mkpushd() {
    local d="$1"
    # or:  exe "mkdir -p -- '$d' && cd '$dir'"
    ensure_d "$d" || return 1
    exe "pushd $d"
}


file_type() {
    if [[ -h "$*" ]]; then
        echo symlink
    elif [[ -f "$*" ]]; then
        echo file
    elif [[ -d "$*" ]]; then
        echo dir
    elif ! [[ -e "$*" ]]; then
        echo 'does not exist'
    elif [[ -p "$*" ]]; then
        echo 'named pipe'
    elif [[ -c "$*" ]]; then
        echo 'character special'
    elif [[ -b "$*" ]]; then
        echo 'block special'
    elif [[ -S "$*" ]]; then
        echo socket
    else
        err "unknown filetype for [$*]"
        echo UNKNOWN
    fi
}


# create a new tempdir under $TMP_DIR & print its path
#
# $1 - optional name template; may contain a parent path, which is created under $TMP_DIR
mkt() {
    local template parent tmpdir
    template="${1:-.mktemp}"

    parent="$TMP_DIR"
    if [[ "$template" == */* ]]; then
        parent+="/${template%/*}"
        ensure_d "$parent" || return 1
        template="${template##*/}"
    fi

    if ! tmpdir="$(mktemp -d -p "$parent" -- "${template}.XXXXX" 2>/dev/null)"; then
        err "unable to create tempdir with [mktemp -d -p '$parent' -- ${template}.XXXXX]" -1
        return 1
    fi
    printf '%s' "$tmpdir"
}

# tags: regex escape()
rgxesc() {
    sed 's/[].\*^$()+?{}|[]/\\&/g' <<< "$*"
}


# Verifies given string is non-empty, non-whitespace-only and on a single line.
# Trailing newlines are ignored, e.g. $'foo\n' passes.
#
# @param {string}  s  string to validate.
#
# @returns {bool}  true, if passed string is non-empty, and on a single line.
is_single() {
    local s="${*//[[:blank:]]/}"  # [:blank:], not [:space:]: inner newlines must survive!
    while [[ "$s" == *$'\n' ]]; do s="${s%$'\n'}"; done
    [[ -n "$s" && "$s" != *$'\n'* ]]
}

# shellcheck disable=SC2329
pushd() {
    command pushd "$@" >/dev/null
}

# shellcheck disable=SC2329
popd() {
    command popd >/dev/null
}


# shellcheck disable=SC2329
cleanup() {
    [[ -z "$MODE" ]] && return  # defensive: our EXIT trap is only set once MODE is

    [[ -s "$NPMRC_BAK" ]] && exe "mv -- '$NPMRC_BAK' $HOME/.npmrc"   # move back

    if [[ -d "$ZSH_COMPLETIONS" && "$ZSH_COMPLETIONS" == /usr/* ]]; then
        exe -s "sudo chmod -R 'o+r' '$ZSH_COMPLETIONS'"  # ensure 'other' group has read rights
    fi

    [[ -d "$LUKS_USB" ]] && \
            exe "sudo umount '$LUKS_USB'" && \
            exe "sudo cryptsetup close luksvol1" && \
            exe "sudo rmdir -- '$LUKS_USB'"

    # shut down the build container:
    if cmd_avail docker && [[ -n "$(docker ps -qa -f status=running -f name="$BUILD_DOCK")" ]]; then
        exe "docker stop '$BUILD_DOCK'" || err "[cleanup] stopping build container [$BUILD_DOCK] failed"
    fi

    if [[ -e "$EXECUTION_LOG" ]]; then
        sed -i --follow-symlinks '/^\s*$/d' "$EXECUTION_LOG"  # strip empty lines

        echo -e "\n\n___________________________________________"
        echo -e "    script execution log can be found at [$EXECUTION_LOG]"
        grep -qF '    ERR' "$EXECUTION_LOG" && echo -en "${COLORS[RED]}    NOTE: log contains errors.${COLORS[OFF]}  "
        copy_to_clipboard "$EXECUTION_LOG" && echo -e '(logfile location has been copied to clipboard)'
        echo -e "___________________________________________"
    fi

    [[ "$MODE" -eq 1 ]] && remind_manual_steps

    if [[ -s "$GIT_RLS_PENDING" ]]; then
        echo -e "\n${COLORS[YELLOW]}installation of following git releases wasn't confirmed; they'll be retried on next run:${COLORS[OFF]}"
        cut -f2 -- "$GIT_RLS_PENDING" | sort -u | sed 's/^/    /'
    fi

    # note --one-file-system, so we'd never descend into e.g. a still-mounted $LUKS_USB:
    [[ "$TMP_DIR" == */."${SELF}".?????? && -d "$TMP_DIR" ]] && sudo rm -rf --one-file-system -- "$TMP_DIR"
}


#----------------------------
#---  Script entry point  ---
#----------------------------
# when sourced (e.g. by test/check-sources.sh), only provide the functions:
[[ "${BASH_SOURCE[0]}" != "$0" ]] && return 0

export LC_ALL=C
ORIG_OPTS=("$@")  # note our options must _not_ break on whitespace, given how ORIG_OPTS is referenced!
PLATFORM="$HOSTNAME"  # default platform to hostname if not explicitly provided:

while getopts 'NFSUQOP:L:T:h' OPT; do
    case "$OPT" in
        N) NON_INTERACTIVE=1 ;;
        F) MODE=1 ;;  # full install
        S) MODE=0 ;;  # single task
        U) MODE=2 ;;  # update/quick_refresh
        Q) MODE=3 ;;  # even faster update/quick_refresh
        O) ALLOW_OFFLINE=1 ;;  # allow running offline
        P) PLATFORM="$OPTARG" ;;  # force the platform-specific config to install (as opposed to deriving it from hostname);
                                  # best not use it and let platform be resolved from our hostname
        L) LOGGING_LVL="$OPTARG"
           is_digit "$OPTARG" || fail "log level needs to be an int, but was [$OPTARG]" ;;
        T) TMP_DIR="$OPTARG" ;;
        h) print_usage; exit 0 ;;
        *) print_usage; exit 1 ;;
    esac
done
shift "$((OPTIND-1))"
[[ "$#" -eq 1 ]] || fail "exactly 1 arg (profile) required, got $#"
# chezmoi is a hard requirement, and setting it up needs interaction:
is_noninteractive && is_initial_setup && fail 'initial setup needs to be run interactively'

# TODO: deprecate work/personal profile selection! if differentiation is needed,
#       then define it from env vars or pre-configured hostnames
readonly PROFILE="$1"   # work | personal

validate_and_init
check_dependencies

# we need to make sure our system clock is roughly right; otherwise stuff like apt-get might start failing:
#is_native || exe "rdate -s tick.greyware.com"
#is_native || exe "tlsdate -V -n -H encrypted.google.com"
is_native || update_clock || exit 1  # needs to be done _after_ check_dependencies as update_clock() uses some

choose_step


exit 0


# ISSUES:
# if no sound, make sure alsa is defaulting to right card:
# aplay -l   and check card number; probably it's defaulting to 0;
# you want it to use the PCH device; if somehtings wrong, then
# create either /etc/asound.conf or $HOME/.asoundrc with these 3 lines:
    #defaults.ctl.card 1
    #defaults.pcm.card 1
    #defaults.timer.card 1
# in that case you probably need to change the device xfce4-volumed is controlling

# common debugging:
#   sudo dmesg | grep -i apparmor | grep -i denied  <- shows if some stuff is blocked by apparmor (eg we had this issue with msmtp if .msmtprc was under /data, not somewhere under $HOME)
#   sudo journalctl -u apparmor   <- eg when at boot-time it compalined 'Failed to load AppArmor profiles'
#   journalctl --unit=fstrim.service
#   journalctl --disk-usage
#   journalctl --list-boot
#   sudo journalctl --vacuum-size=200M  <-- to clear up journal

# TODOS:
# - if apt-get update fails, then we should fail script fast?
#
# GAMES:
# - flightgear/unstable
# - openttd
#
# UTILS:
# - for another bandwidth monitor, see https://github.com/tgraf/bmon
# - yet another top: bpytop: https://github.com/aristocratos/bpytop
#   required true colors, so urxvt doesn't quite cut it :(
# - for laptop power management, see also laptop-mode-tools https://github.com/rickysarraf/laptop-mode-tools (there's also arch wiki on it)
#
# OTHER PROGS:
# - another raster image editor: krita (more for painting/raster & illustration)
# - TODO/productivity mngr: https://github.com/johannesjo/super-productivity
#
# vifm alternatives:
#  - https://github.com/jarun/nnn
#  - https://github.com/gokcehan/lf    - go-based ranger-alike
#  - https://github.com/sxyazi/yazi    - rust
#    - tl;dr: better OOTB ux than vifm?
#    - has zoxide integration?
#    - see gruvbox theme: https://github.com/bennyyip/gruvbox-dark.yazi
#  - https://github.com/dylanaraps/fff - bash file mngr [deprecated]
#  - https://github.com/dylanaraps/dfm
#  - https://github.com/kamiyaa/joshuto
#
#  TODO:
#  - replace cron w/ systemd timers
#    - consider installing systemd-cron if needed - converts legacy cron to sd-timers
#    - see https://www.reddit.com/r/archlinux/comments/16x5ajh/example_here_is_a_reusable_systemd_timer_template/
#      to create simple templates for timers
#  - migrate to zfs (or bcachefs ?)
#   - if zfs, look into installing timeshift & integrating it w/ zfs
#   - same for btrfs - timeshift & snapper
#  - enable keepassxc integration w/ ssh-agent? see https://www.techrepublic.com/article/how-to-integrate-ssh-key-authentication-into-keepassxc/
#  - verify our smartd setup
#  - install TLP
#    - see these grub edits for TLP: https://linuxblog.io/thinkpad-t14s-gen-3-amd-linux-user-review-tweaks/#My_etcdefaultgrub_edits
#    - there's tlpui for GUI
#    - should we install auto-cpufreq w/ tlp?
#      - its author says it works w/ TLP as long as you disable tlp's cpu settings: https://www.reddit.com/r/linux/comments/ejxx9f/github_autocpufreq_automatic_cpu_speed_power/fd4y36k/
#      - some other discussion in the project recommends just not using TLP; but
#        how to do battery threshold?
#    - it has USB_EXCLUDE_BTUSB opt to exclude bluetooth devices from usb autosuspend feature
#    - there's also https://gitlab.freedesktop.org/upower/power-profiles-daemon
#    - consider sleepd pkg -- put computer to sleep on inactivity and/or low battery
#    - there's also powerprofilesctl (cli for power-profiles-daemon)
#    - there's also https://tuned-project.org/
#    - there's also https://github.com/intel/thermal_daemon (intel only?)
#       - note auto-cpufreq readme recommends this
#  - databse defrag/compactions should be scheduled, e.g. "notmuch compact"
#  - consider installing & setting up logwatch & fwlogwatch
#  - consider using Timeshift creator's tinytools: https://teejeetech.com/tinytools/
#  - consider zsh:
#    - w/ p10k prompt
#    - _if_ we go for plugin mngr, check out zinit
#      - does it inlcude caching logic like znap does, e.g. $ znap eval zcolors zcolors   ?
#      - or zim: https://github.com/zimfw/zimfw
#      - of better yet, no manager: https://github.com/mattmc3/zsh_unplugged
#        - see also https://www.reddit.com/r/zsh/comments/1etl9mz/fastest_plugin_manager/lie04dt/
#  - 'sides zsh, maybe fish or nushell
#    - loads of traction, x-platform, looks interesting
#    - other interesting interactive shells:
#      - elvish
#      - murex
#      - xonsh - python-powered shell
#        - looks interesting zsh/nushell alternative
#      - see also pharo: https://github.com/pharo-project/pharo (smalltalk-like lang with a repl/ide tooling)
#  - for shell: consider
#    - ble.sh (readline alternative for bash)
#      - be sure to test for input lag
#    - atuin (shell agnostic history nicety)
#  - window managers:
#    - gnome has paperWM for scrollable tiling
#    - niri - another scrollable tiling wm
#    - scroll - sway-compatible scroller: https://github.com/dawsers/scroll  ! looks cool !!
#       - alternatively, there's also papersway: https://spwhitton.name/tech/code/papersway/
#  - consider https://gitlab.com/Zesko/systemd-timer-notify/
#    - displays desktop notifications when systemd timers start services. Notifications close automatically when the services finish
#  - TODO: see how gpg agent is to be started; we used to start it from
#          common_startup w/  $ eval "$(/usr/bin/gpg-agent --daemon)"
#  - consider replacing getnetrc w/ passhole (or keepassxc-cli)
#  - TODO: verify which/if extra xdg-desktop-portal* packages are needed
#  - TODO: look into using https://github.com/CISOfy/lynis
#          for paid security, see crowdstrike
#
#
# list of sysadmin cmds:  https://haydenjames.io/90-linux-commands-frequently-used-by-linux-sysadmins/
#
# some gsettings stuff: related to gsettings is dconf family of commands
# $ gsettings get org.gnome.desktop.interface color-scheme
#
# for review/consideration, see also default bluefin packages:  https://github.com/ublue-os/bluefin/blob/main/build_files/base/04-packages.sh
# useful software list: https://www.reddit.com/r/linux/comments/1ol5a1k/my_musthave_apps_since_switching_to_linux/
#   interesting ones from there:
#   - https://github.com/espanso/espanso
#   - okular
#   - Czkawka
#   - Heroic Games Launcher
#   - lutris
#   - newsboat
#   - scrcpy - mirror android screen to pc
#     - also Aurynk - https://flathub.org/en/apps/io.github.IshuSinghSE.aurynk
#   - Opensnitch - see which programs communicate over network
#   - Quod Libet - yet another music player
#   - stremio + plugins (see https://stremio-addons.com/)
#   - usbguard (https://github.com/infokiller/config-public/tree/master/install#whitelist-needed-usb-devices-in-usbguard)

