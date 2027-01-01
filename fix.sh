#!/bin/bash
# Codex sandbox repair for Ubuntu 24.04. Run the probe as the actual Codex user.
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: bash fix.sh [--check] [--user NAME] [--codex /absolute/path/to/codex]
  --check       Only test the sandbox. Does not install packages or load policy.
  --user NAME   Non-root account running Codex (default: sudo caller/current user).
  --codex PATH  Use a specific Codex binary for the probe.
  -h, --help    Print this help.
Run repairs with sudo, or as root with --user NAME.
HELP
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

probe() {
    local output status=0
    local -a as_user=()
    if (( EUID == 0 )); then
        as_user=(runuser -u "$target" --)
    fi

    # No login scripts, model requests, API keys or shell snippets from the caller.
    # Expand HOME and $1 only inside the unprivileged shell.
    # shellcheck disable=SC2016
    output=$("${as_user[@]}" /usr/bin/env -i \
        HOME="$user_home" USER="$target" LOGNAME="$target" LANG=C.UTF-8 \
        PATH="$user_home/.local/bin:$user_home/.bun/bin:/usr/local/bin:/usr/bin:/bin" \
        XDG_RUNTIME_DIR="/run/user/$uid" \
        /usr/bin/timeout 45s /bin/bash --noprofile --norc -c '
            cd "$HOME" || exit 126
            exec "$1" sandbox -P :workspace -- /usr/bin/id -un
        ' probe "$codex_bin" </dev/null 2>&1) || status=$?
    if (( status == 0 )) && grep -Fxq -- "$target" <<<"$output"; then
        info "PASS: sandbox ran id -un as $target."
        return 0
    fi
    printf '%s\n' "$output" >&2
    case "$status" in
        124) die 'Codex probe timed out. Check the CLI installation first.' ;;
        126|127) die 'Cannot run Codex. Check the account and --codex path.' ;;
    esac
    if ! grep -Eiq 'bwrap:.*(RTM_NEWADDR|RTM_NEWLINK|namespace|uid map|gid map).*(not permitted|permission denied)|bwrap:.*no permissions to create.*namespace|bubblewrap.*(cannot|can.t|failed to) create.*user namespace' <<<"$output"; then
        die "Not a recognized Bubblewrap namespace failure (exit $status). Stopping."
    fi
    return 1
}

install_packages() {
    if (( ! apt_updated )); then
        apt-get -o DPkg::Lock::Timeout=600 update
        apt_updated=1
    fi
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 \
        install --no-install-recommends --no-remove -y "$@"
}

check_host() {
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ $ID == ubuntu && $VERSION_ID == 24.04 ]] ||
        die 'Automatic repair is limited to Ubuntu 24.04 LTS.'
    if [[ -e /.dockerenv || -e /run/.containerenv ]] ||
       { command -v systemd-detect-virt >/dev/null && systemd-detect-virt --container --quiet; }; then
        die 'Run the repair on the Ubuntu host, not inside a container or WSL.'
    fi
}

load_profile() {
    # The optional prefix is used only by the offline tests, never from argv or env.
    local root=${1:-}
    local src=$root/usr/share/apparmor/extra-profiles/bwrap-userns-restrict
    local dst=$root/etc/apparmor.d/bwrap-userns-restrict
    local policy=$root/sys/kernel/security/apparmor/profiles
    local flag=$root/proc/sys/kernel/apparmor_restrict_unprivileged_userns
    local disabled=$root/etc/apparmor.d/disable/bwrap-userns-restrict

    [[ -r $flag && $(<"$flag") == 1 && -r $policy ]] ||
        die 'Cannot confirm the Ubuntu AppArmor user namespace restriction. Check the kernel audit log.'
    if grep -Eq '^(bwrap|unpriv_bwrap)[[:space:]]' "$policy"; then
        die 'A bwrap profile is already loaded. Inspect the audit log; no profile was replaced.'
    fi
    if [[ -L $dst || -e $disabled || -L $disabled ]]; then
        die 'Found a linked or explicitly disabled policy. Review it manually.'
    fi
    if [[ ! -f $src ]] || ! command -v apparmor_parser >/dev/null; then
        install_packages apparmor-profiles apparmor-utils
    fi
    [[ -f $src && ! -L $src ]] || die 'Missing Ubuntu profile. Check noble-updates.'
    if [[ -e $dst ]] && ! cmp -s "$src" "$dst"; then
        die "Custom profile found at $dst. Refusing to overwrite it."
    fi
    apparmor_parser -Q -T "$src" || die 'The packaged AppArmor profile did not pass validation.'

    # Publish atomically without ever overwriting a file, then add (never replace)
    # the two profiles. On a load error, remove only the file created in this run.
    local staged=''
    if [[ ! -e $dst ]]; then
        staged=$(mktemp "${dst%/*}/.codex-bwrap.XXXXXXXX")
        if ! install -m 0644 "$src" "$staged" || ! ln -T "$staged" "$dst"; then
            rm -f -- "$staged"
            die 'Could not safely install the profile.'
        fi
    fi
    if ! apparmor_parser -a -T "$dst"; then
        if [[ -n $staged && $staged -ef $dst ]]; then rm -f -- "$dst"; fi
        if [[ -n $staged ]]; then rm -f -- "$staged"; fi
        die 'Profile could not be loaded. Check AppArmor diagnostics.'
    fi
    if [[ -n $staged ]]; then rm -f -- "$staged"; fi
    info "Loaded $dst. The global user namespace restriction was not changed."
}

main() {
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    local target='' codex_bin=codex check_only=0 apt_updated=0 uid user_home
    while (( $# )); do
        case "$1" in
            --user) [[ $# -ge 2 && -n $2 ]] || die 'Missing --user NAME.'
                    target=$2; shift 2 ;;
            --codex) [[ $# -ge 2 && $2 == /* ]] || die 'Expected --codex /absolute/path.'
                     codex_bin=$2; shift 2 ;;
            --check) check_only=1; shift ;;
            -h|--help) usage; return 0 ;;
            *) usage >&2; die 'Unknown option.' ;;
        esac
    done

    if [[ -z $target ]]; then
        if (( EUID == 0 )); then target=${SUDO_USER:-}; else target=$(id -un); fi
    fi
    [[ -n $target && $target != -* && $target != *:* && $target != */* ]] ||
        die 'Specify a non-root Codex account with --user NAME.'
    target=$(id -un -- "$target") || die 'Unknown user.'
    uid=$(id -u -- "$target") || die 'Unknown user.'
    (( uid != 0 )) || die 'Do not test Codex as root. Use --user NAME.'
    (( EUID == 0 || EUID == uid )) || die 'Use your own account for --check.'
    user_home=$(getent passwd "$target" | cut -d: -f6)
    [[ $user_home == /* && -d $user_home ]] || die 'No usable home directory.'
    info "Testing Codex as $target (no model call)."
    if probe; then return 0; fi
    (( ! check_only )) || die 'Sandbox check failed; no repair requested.'
    (( EUID == 0 )) || die 'The repair needs root. Use sudo bash fix.sh or root with --user NAME.'
    check_host

    if [[ ! -x /usr/bin/bwrap ]]; then
        info 'Installing Ubuntu bubblewrap.'
        install_packages bubblewrap
        [[ -x /usr/bin/bwrap ]] || die 'Ubuntu bubblewrap executable is still missing.'
        if probe; then return 0; fi
    fi
    info 'Checking the Ubuntu AppArmor profile for /usr/bin/bwrap.'
    load_profile
    probe || die 'The sandbox is still blocked. Check the kernel audit log; no broader change was attempted.'
}

# Run both from a file and from stdin (bash -s). Sourcing only defines functions.
if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]:-} == "$0" ]]; then
    main "$@" </dev/null
fi
