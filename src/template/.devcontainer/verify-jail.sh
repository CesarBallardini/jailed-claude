#!/usr/bin/env bash
# jailed-claude: checks, from inside the container, that the jail holds.
# Written by jail.ps1; do not edit. Prints PASS or FAIL per check; exits 1 on any FAIL.
set -uo pipefail
IFS=$'\n\t'

readonly WORKSPACE=/workspace
readonly CONFIG="$WORKSPACE/.devcontainer/jail.config.json"
failures=0

pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; failures=$((failures + 1)); }
info() { printf 'INFO  %s\n' "$1"; }
# expect_ok <description> <command...>: the command must succeed.
expect_ok() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then pass "$description"; else fail "$description"; fi
}
# expect_fail <description> <command...>: the command must fail.
expect_fail() {
    local description="$1"
    shift
    if "$@" >/dev/null 2>&1; then fail "$description"; else pass "$description"; fi
}
# The helpers below run through expect_ok/expect_fail, which ShellCheck cannot follow.
# cannot_write <dir>: creating a file in <dir> must fail; clean up if it did not.
# shellcheck disable=SC2329
cannot_write() {
    local probe="$1/.jail-write-probe-$$"
    if (: >"$probe") 2>/dev/null; then
        rm -f "$probe"
        return 1
    fi
    return 0
}
# shellcheck disable=SC2329
can_write() {
    local probe="$1/.jail-write-probe-$$"
    (: >"$probe") 2>/dev/null && rm -f "$probe"
}
# shellcheck disable=SC2329
reachable() { curl -sS --max-time "${2:-8}" -o /dev/null "$1"; }

echo "== Identity"
if [ "$(id -u)" -ne 0 ]; then pass "runs as non-root user $(id -un)"; else fail "runs as root"; fi
expect_fail "sudo is refused for anything but the firewall" sudo -n true

echo "== Files"
[ -f "$CONFIG" ] || fail "$CONFIG exists"
expect_ok "the workspace is writable" can_write "$WORKSPACE"
expect_ok "$WORKSPACE/.devcontainer is read-only" cannot_write "$WORKSPACE/.devcontainer"
if [ -e "$WORKSPACE/.git" ]; then
    if [ -d "$WORKSPACE/.git" ]; then
        expect_ok "$WORKSPACE/.git is read-only" cannot_write "$WORKSPACE/.git"
    fi
    expect_ok "git status works" git -C "$WORKSPACE" status --short
else
    info "the project has no .git; nothing to check there"
fi
for path in /mnt/c /mnt/host /mnt/wsl /run/desktop/mnt/host /var/run/docker.sock \
    /run/docker.sock /run/host-services; do
    expect_fail "$path is absent" test -e "$path"
done
expect_fail "no Docker daemon is reachable" docker info

# Every mount must be expected: the workspace (rw), the jail's own volumes (rw), the
# read-only overlays, and the extra folders declared in jail.config.json.
declare -A allowed_rw=(
    [/workspace]=1 [/home/node/.claude]=1 [/commandhistory]=1
    [/etc/hosts]=1 [/etc/hostname]=1 [/etc/resolv.conf]=1
)
declare -A allowed_ro=([/workspace/.devcontainer]=1 [/workspace/.git]=1)
if [ -f "$CONFIG" ]; then
    while IFS=$'\t' read -r target readonly; do
        [ -n "$target" ] || continue
        if [ "$readonly" = "true" ]; then allowed_ro[$target]=1; else allowed_rw[$target]=1; fi
    done < <(jq -r '.mounts[]? | [.target, (.readonly | tostring)] | @tsv' "$CONFIG")
fi
unexpected=0
while IFS=' ' read -r target fstype options; do
    case "$fstype" in
        proc | sysfs | tmpfs | devpts | mqueue | cgroup | cgroup2 | devtmpfs | securityfs | \
            debugfs | tracefs | bpf | pstore | hugetlbfs | autofs | binfmt_misc | configfs | \
            fusectl | nsfs | overlay)
            continue ;;
    esac
    case "$target" in /proc/* | /sys/* | /dev/*) continue ;; esac
    mode=rw
    [[ ",$options," == *,ro,* ]] && mode=ro
    if [ "$mode" = rw ] && [ -n "${allowed_rw[$target]:-}" ]; then continue; fi
    if [ "$mode" = ro ] && [ -n "${allowed_ro[$target]:-}" ]; then continue; fi
    fail "unexpected $mode mount: $target ($fstype)"
    unexpected=$((unexpected + 1))
done < <(findmnt -rn -o TARGET,FSTYPE,OPTIONS)
[ "$unexpected" -eq 0 ] && pass "every mount is one the jail declares"

echo "== Credentials"
if [ -z "$(git config --get-all credential.helper 2>/dev/null)" ]; then
    pass "git has no credential helper"
else
    fail "git has a credential helper: $(git config --show-origin --get-all credential.helper)"
fi
if [ -z "${SSH_AUTH_SOCK:-}" ]; then pass "SSH_AUTH_SOCK is empty"; else fail "SSH_AUTH_SOCK is set"; fi
if compgen -G '/tmp/vscode-ssh-auth-*.sock' >/dev/null; then
    fail "a forwarded SSH agent socket exists in /tmp"
else
    pass "no forwarded SSH agent socket"
fi
ssh-add -l >/dev/null 2>&1
if [ $? -eq 2 ]; then pass "ssh-add reaches no agent"; else fail "ssh-add reaches an SSH agent"; fi
for name in GITHUB_TOKEN GH_TOKEN ANTHROPIC_API_KEY AWS_ACCESS_KEY_ID AWS_PROFILE; do
    if [ -n "${!name:-}" ]; then fail "$name is set"; else pass "$name is not set"; fi
done
if [ -f "$HOME/.docker/config.json" ] && jq -e '.credsStore or .credHelpers or .auths' \
    "$HOME/.docker/config.json" >/dev/null 2>&1; then
    fail "Docker credentials are configured in ~/.docker/config.json"
else
    pass "no Docker credentials"
fi
[ -n "${REMOTE_CONTAINERS_IPC:-}" ] && info "VS Code's IPC channel is present (expected when VS Code is attached)"

echo "== Network"
expect_fail "https://example.com is refused" reachable https://example.com 5
expect_fail "http://host.docker.internal is refused" reachable http://host.docker.internal 5
expect_fail "the Docker host gateway is refused" \
    reachable "http://$(ip route | awk '/^default/ { print $3; exit }')" 5
expect_ok "https://api.anthropic.com answers" reachable https://api.anthropic.com
expect_ok "https://github.com answers" reachable https://github.com

echo "== Tools"
expect_ok "claude runs" claude --version
expect_ok "python3 runs" python3 --version
expect_ok "uv runs" uv --version
expect_ok "git runs" git --version
expect_ok "the Docker CLI runs" docker --version

echo "== Line endings"
cr="$(printf '\r')"
if grep -rl "$cr" "$WORKSPACE/.devcontainer" >/dev/null 2>&1; then
    fail "files in .devcontainer contain CR: $(grep -rl "$cr" "$WORKSPACE/.devcontainer" | tr '\n' ' ')"
else
    pass "every file in .devcontainer uses LF"
fi

echo
if [ "$failures" -eq 0 ]; then
    echo "verify-jail: all checks passed"
    exit 0
fi
echo "verify-jail: $failures check(s) failed"
exit 1
