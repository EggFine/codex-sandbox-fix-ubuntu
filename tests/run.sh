#!/bin/bash
# Offline contract tests. No real Codex, APT or AppArmor changes.
set -euo pipefail
cd "$(dirname "$0")/.."
if (( EUID == 0 )); then
    echo 'Run these tests as an ordinary user.' >&2
    exit 1
fi
# shellcheck source=fix.sh
source ./fix.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

expect() {
    local expected=$1 name=$2 rc=0
    shift 2
    "$@" >"$tmp/out" 2>&1 || rc=$?
    if (( rc != expected )); then
        cat "$tmp/out" >&2
        printf 'FAIL %s: expected %s, got %s\n' "$name" "$expected" "$rc" >&2
        exit 1
    fi
    printf 'ok - %s\n' "$name"
}

cat >"$tmp/codex" <<'MOCK'
#!/bin/bash
[[ $EUID != 0 && $* == 'sandbox -P :workspace -- /usr/bin/id -un' ]] || exit 99
/usr/bin/id -un
MOCK
printf '#!/bin/bash\necho "bwrap: loopback: Failed RTM_NEWADDR: Operation not permitted" >&2\nexit 1\n' >"$tmp/blocked"
printf '#!/bin/bash\necho "invalid config" >&2\nexit 1\n' >"$tmp/bad"
printf '#!/bin/bash\necho wrong-account\n' >"$tmp/wrong"
chmod 755 "$tmp"/{codex,blocked,bad,wrong}
expect 0 'working sandbox, no privilege required' bash fix.sh --codex "$tmp/codex"
expect 0 'stdin invocation' bash -s -- --check --codex "$tmp/codex" <fix.sh
grep -q 'PASS:' "$tmp/out"
expect 1 'blocked sandbox, diagnostic only' bash fix.sh --check --codex "$tmp/blocked"
grep -q 'no repair requested' "$tmp/out"
expect 1 'unrelated Codex error' bash fix.sh --codex "$tmp/bad"
grep -q 'Not a recognized' "$tmp/out"
expect 1 'wrong output despite exit 0' bash fix.sh --codex "$tmp/wrong"
expect 1 'missing CLI' bash fix.sh --codex "$tmp/not-found"
expect 1 'root is not a valid probe target' bash fix.sh --user root
expect 1 'unknown arguments' bash fix.sh --bogus

# The profile installer is called with a private tree and a mock parser.
install_packages() { die 'unexpected package installation'; }
apparmor_parser() {
    [[ $2 == -T && $3 == "$tmp/"* ]] || die 'unexpected parser invocation'
    case "$1" in
        -Q) [[ $mode != invalid ]] ;;
        -a) [[ $mode != failure ]] ;;
        *) die 'unexpected parser mode' ;;
    esac
}
profile() ( load_profile "$tmp" )
dest=$tmp/etc/apparmor.d/bwrap-userns-restrict
source_file=$tmp/usr/share/apparmor/extra-profiles/bwrap-userns-restrict
profiles=$tmp/sys/kernel/security/apparmor/profiles
restriction=$tmp/proc/sys/kernel/apparmor_restrict_unprivileged_userns
mkdir -p "${dest%/*}/disable" "${source_file%/*}" "${profiles%/*}" "${restriction%/*}"
printf 'official fixture\n' >"$source_file"
printf '1\n' >"$restriction"
: >"$profiles"
mode=invalid
expect 1 'invalid profile fails before installation' profile
[[ ! -e $dest ]]
mode=failure
expect 1 'failed load rolls back new file' profile
[[ ! -e $dest ]]
mode=success
expect 0 'new profile' profile
cmp "$dest" "$source_file"
[[ $(stat -c %a "$dest") == 644 ]]
expect 0 'matching profile already on disk' profile
printf 'local edits\n' >"$dest"
expect 1 'preserve custom policy' profile
grep -Fxq 'local edits' "$dest"
rm -- "$dest"
ln -s "$tmp/nonexistent" "$dest"
expect 1 'reject dangling symlinks' profile
[[ -L $dest ]]
rm -- "$dest"
touch "${dest%/*}/disable/bwrap-userns-restrict"
expect 1 'respect explicit disablement' profile
rm -- "${dest%/*}/disable/bwrap-userns-restrict"
printf 'bwrap (enforce)\n' >"$profiles"
expect 1 'do not replace a loaded profile' profile
: >"$profiles"
printf '0\n' >"$restriction"
expect 1 'leave different host settings untouched' profile
[[ ! -e $dest ]]
