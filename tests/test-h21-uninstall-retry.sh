#!/usr/bin/env bash
# Offline regression: failed credential deletion must remain retryable.
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
PRODUCT=${1:-$ROOT/vless-server.sh}
[[ -f "$PRODUCT" ]] || fail 'usage: test-h21-uninstall-retry.sh [PRODUCT]'
testdir=$(mktemp -d) || fail 'mktemp failed'
[[ -n "$testdir" && -d "$testdir" && "$testdir" != / ]] || fail 'unsafe testdir'
trap 'command rm -rf -- "$testdir"' EXIT
export VLESS_SOURCE_ONLY=1
export VLESS_TEST_CFG="$testdir/cfg"
export VLESS_TEST_LOG_ROOT="$testdir/log"
source "$PRODUCT" || fail 'source failed'
set +e
[[ "$CFG" == "$testdir/cfg" ]] || fail 'product ignored test configuration'
_info() { :; }
_ok() {
    printf 'OK:%s\n' "$*" >> "$testdir/ok.events" || fail 'write OK event'
    if [[ -e "$CFG/.uninstall.pending" || -L "$CFG/.uninstall.pending" ]]; then
        printf 'premature OK\n' >> "$testdir/violation" || fail 'write success violation'
    fi
    printf 'OK:%s\n' "$*"
}
_err() { printf '%s\n' "$*" >&2; }
warp_status() { :; }
db_get_warp_mode() { :; }
WARP_CONF_FILE="$testdir/absent-warp.conf"
[[ ! -e "$WARP_CONF_FILE" ]] || fail 'unexpected WARP configuration'
section=$(declare -f do_uninstall | awk '
    /_info "删除配置目录\.\.\."/ {capture=1}
    capture {
        print
        if ($0 ~ /_ok "配置文件已清理"/) {seen_success=1}
        else if (seen_success && $0 ~ /^    fi/) exit
    }
')
[[ "$section" == *'_info "删除配置目录..."'* ]] || fail 'cleanup start missing'
[[ "$section" == *'_info "删除快捷命令..."'* && "$section" == *'_ok "配置文件已清理"'* ]] || fail 'cleanup end missing'
raw_cleanup_section() {
    eval "$section"
}
cleanup_section() {
    : > "$testdir/ok.events" || fail 'reset OK events'
    raw_cleanup_section
    local rc=$?
    if [[ "$rc" -ne 0 && -s "$testdir/ok.events" ]]; then
        printf 'failed cleanup emitted OK\n' >> "$testdir/violation" || fail 'write failure violation'
    fi
    return "$rc"
}
find() {
    local arg
    local -a args=()
    for arg in "$@"; do
        if [[ "$arg" == -delete && "$FAIL_FIND" == 1 ]]; then
            args+=('!' -path "$CFG/join.txt" '!' -path "$CFG/sub_uuid")
        fi
        if [[ "$arg" == -delete && "${FAIL_JSON_FIND:-0}" == 1 ]]; then
            args+=('!' -path "$CFG/config.json" '!' -path "$CFG/db.json")
        fi
        args+=("$arg")
    done
    command find "${args[@]}"
}
assert_no_locks() {
    local remaining path
    [[ ! -s "$testdir/violation" ]] || fail "success event violation: $(cat "$testdir/violation")"
    remaining=$(command find "$CFG" -type d -name '*.lock' -print) || fail 'lock scan failed'
    [[ -z "$remaining" ]] || fail "directory locks remain: $remaining"
    for path in "${!flock_inodes[@]}"; do
        [[ -f "$path" && ! -L "$path" ]] || fail "flock file missing or unsafe: $path"
        [[ "$(stat -c '%i' "$path")" == "${flock_inodes[$path]}" ]] || fail "flock inode changed: $path"
    done
}
mkdir -p "$CFG/cache" || fail 'mkdir failed'
declare -A flock_inodes=()
for path in "$CFG/.reload-apply.xray.lock.flock" "$CFG/.reload-apply.singbox.lock.flock" "$CFG/cache/traffic.lock.flock" "$CFG/db.json.lock.flock"; do
    : > "$path" || fail 'seed flock failed'
    flock_inodes["$path"]=$(stat -c '%i' "$path") || fail 'flock stat failed'
done
printf '{}\n' > "$CFG/config.json" || fail 'seed config failed'
printf '{}\n' > "$CFG/db.json" || fail 'seed database failed'
printf 'credential\n' > "$CFG/join.txt" || fail 'seed join failed'
printf 'token\n' > "$CFG/sub_uuid" || fail 'seed token failed'
FAIL_FIND=1
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -ne 0 ]] || fail 'faulted cleanup succeeded'
[[ "$output" == *'配置残留清理失败'* ]] || fail "residue diagnostic missing: $output"
[[ ! -e "$CFG/config.json" && ! -e "$CFG/db.json" ]] || fail 'config/database remain'
[[ -f "$CFG/join.txt" && -f "$CFG/sub_uuid" ]] || fail 'fault did not preserve credentials'
marker="$CFG/.uninstall.pending"
[[ -f "$marker" && ! -L "$marker" ]] || fail 'pending marker missing or unsafe'
[[ "$(cat "$marker")" == vless-uninstall-pending-v1 ]] || fail 'invalid pending marker'
[[ "$(stat -c '%a' "$marker")" == 600 ]] || fail 'pending marker mode is not 600'
_uninstall_pending || fail 'real pending predicate rejected marker'
assert_no_locks
mkdir -p "$CFG/nested" || fail 'seed nested directory failed'
printf 'ordinary\n' > "$CFG/nested/.uninstall.pending" || fail 'seed nested marker failed'
FAIL_FIND=0
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -eq 0 ]] || fail "retry failed: $output"
[[ ! -e "$marker" && ! -L "$marker" ]] || fail 'pending marker remains'
[[ ! -e "$CFG/join.txt" && ! -e "$CFG/sub_uuid" ]] || fail 'credentials remain'
[[ ! -e "$CFG/nested/.uninstall.pending" && ! -e "$CFG/nested" ]] || fail 'nested marker or empty directory remains'
assert_no_locks
printf 'credential\n' > "$CFG/join.txt" || fail 'reseed join failed'
FAIL_FIND=1
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -ne 0 && "$output" == *'配置残留清理失败'* ]] || fail "marker setup cleanup did not fail: $output"
[[ -f "$CFG/join.txt" ]] || fail 'marker setup did not preserve join'
_uninstall_pending || fail 'marker setup did not create valid marker'
assert_no_locks
FAIL_FIND=0
rm() {
    local arg
    for arg in "$@"; do
        [[ "$arg" != "$CFG/.uninstall.pending" ]] || return 1
    done
    command rm "$@"
}
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -ne 0 && "$output" == *'配置残留清理失败'* ]] || fail "marker removal fault not reported: $output"
[[ ! -e "$CFG/join.txt" ]] || fail 'join remains after marker removal fault'
[[ -f "$marker" && ! -L "$marker" && "$(cat "$marker")" == vless-uninstall-pending-v1 ]] || fail 'marker removal fault damaged marker'
_uninstall_pending || fail 'marker removal fault left invalid marker'
assert_no_locks
unset -f rm
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -eq 0 && ! -e "$marker" && ! -L "$marker" ]] || fail "marker removal retry failed: $output"
assert_no_locks
printf '{}\n' > "$CFG/config.json" || fail 'reseed config failed'
printf '{}\n' > "$CFG/db.json" || fail 'reseed database failed'
printf() {
    if [[ "$1" == '%s\n' && "${2-}" == vless-uninstall-pending-v1 ]]; then return 1; fi
    builtin printf "$@"
}
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -ne 0 && "$output" == *'无法创建卸载待处理标记'* ]] || fail "partial marker write fault not reported: $output"
[[ ! -e "$marker" && ! -L "$marker" ]] || fail 'empty marker remains'
[[ "$(cat "$CFG/config.json")" == '{}' && "$(cat "$CFG/db.json")" == '{}' ]] || fail 'partial marker write changed core config/database'
assert_no_locks
unset -f printf
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -eq 0 && ! -e "$marker" && ! -L "$marker" ]] || fail "partial marker write retry failed: $output"
[[ ! -e "$CFG/config.json" && ! -e "$CFG/db.json" ]] || fail 'core config/database remain after retry'
assert_no_locks
mkdir -p "$CFG/certs" "$CFG/cache" || fail 'certificate directories'
printf 'certificate\n' > "$CFG/certs/test.pem" || fail 'certificate fixture'
printf '{"account":1}\n' > "$CFG/certs/acme-account.json" || fail 'certificate json fixture'
printf 'credential\n' > "$CFG/join.txt" || fail 'certificate join fixture'
printf 'token\n' > "$CFG/sub_uuid" || fail 'certificate token fixture'
printf 'retained\n' > "$CFG/cache/retained" || fail 'certificate cache fixture'
printf 'paused\n' > "$CFG/paused" || fail 'certificate paused fixture'
printf 'example.com\n' > "$CFG/cert_domain" || fail 'certificate domain fixture'
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -eq 0 ]] || fail "certificate cleanup failed: $output"
[[ "$output" != *'配置残留清理失败'* ]] || fail "successful cleanup emitted failure diagnostic: $output"
[[ ! -e "$marker" && ! -L "$marker" ]] || fail 'certificate marker remains'
grep -q '^OK:证书已保留' "$testdir/ok.events" || fail 'certificate success event missing'
for file in certs/test.pem certs/acme-account.json join.txt sub_uuid cache/retained paused cert_domain; do
    [[ -f "$CFG/$file" ]] || fail "certificate retention lost $file"
done
assert_no_locks
# 有证书 + 扩展名类产物删不掉：必须报残留、保住可重试标记、且不得发成功事件（H21 复核 I2 回归）。
printf '{}\n' > "$CFG/config.json" || fail 'reseed config for certificate fault'
printf '{}\n' > "$CFG/db.json" || fail 'reseed database for certificate fault'
FAIL_JSON_FIND=1
output=$(cleanup_section 2>&1)
rc=$?
FAIL_JSON_FIND=0
[[ "$rc" -ne 0 ]] || fail 'certificate-path residue reported success'
[[ "$output" == *'配置残留清理失败'* ]] || fail "certificate-path residue diagnostic missing: $output"
[[ -f "$marker" && ! -L "$marker" ]] || fail 'certificate-path residue cleared retry marker'
[[ -f "$CFG/config.json" && -f "$CFG/db.json" ]] || fail 'certificate-path fault did not preserve core files'
[[ ! -s "$testdir/violation" ]] || fail "certificate-path residue emitted OK: $(cat "$testdir/violation")"
grep -q '^OK:证书已保留' "$testdir/ok.events" && fail 'certificate-path residue emitted certificate OK'
assert_no_locks
output=$(cleanup_section 2>&1)
rc=$?
[[ "$rc" -eq 0 ]] || fail "certificate-path residue retry failed: $output"
[[ ! -e "$marker" && ! -L "$marker" ]] || fail 'certificate-path retry left marker'
[[ ! -e "$CFG/config.json" && ! -e "$CFG/db.json" ]] || fail 'certificate-path retry left core files'
assert_no_locks
# 标记创建失败且残留标记也清不掉：必须给出可执行指引，而不是留一个静默死锁（复审 N3）。
printf() {
    if [[ "$1" == '%s\n' && "${2-}" == vless-uninstall-pending-v1 ]]; then return 1; fi
    builtin printf "$@"
}
rm() {
    local arg
    for arg in "$@"; do
        [[ "$arg" != "$CFG/.uninstall.pending" ]] || return 1
    done
    command rm "$@"
}
output=$(cleanup_section 2>&1)
rc=$?
unset -f printf
unset -f rm
[[ "$rc" -ne 0 ]] || fail 'stuck marker reported success'
[[ "$output" == *'残留标记无法清除'* ]] || fail "stuck marker diagnostic missing: $output"
[[ -e "$marker" ]] || fail 'stuck marker fixture vanished unexpectedly'
env rm -f -- "$marker"
assert_no_locks
# 快捷命令清理必须允许缺失路径，并在注入删除失败时返回失败且不发出最终成功事件。
shortcut_section=$(declare -f do_uninstall | sed -n '/    _info "删除快捷命令\.\.\."/,/    _ok "卸载完成"/p')
[[ "$shortcut_section" == *'_info "删除快捷命令..."'* && "$shortcut_section" == *'_ok "卸载完成"'* ]] || fail 'shortcut cleanup section missing'
shortcut_section=$(sed "s#/usr/local/bin#$testdir/local#g; s#/usr/bin#$testdir/usr#g" <<<"$shortcut_section")
has_naive=false
_warn() { :; }
svc() { :; }
eval "shortcut_cleanup() {
$shortcut_section
}"
mkdir -p "$testdir/local" "$testdir/usr" || fail 'shortcut fixture directories failed'
: > "$testdir/ok.events" || fail 'reset shortcut OK events'
output=$(shortcut_cleanup 2>&1)
rc=$?
[[ "$rc" -eq 0 ]] || fail "absent shortcuts reported failure: $output"
grep -q '^OK:卸载完成$' "$testdir/ok.events" || fail 'absent shortcuts did not finish successfully'
: > "$testdir/ok.events" || fail 'reset shortcut failure events'
: > "$testdir/local/vless" || fail 'seed shortcut fixture'
rm() {
    local arg
    for arg in "$@"; do
        [[ "$arg" != "$testdir/local/vless" ]] || return 1
    done
    command rm "$@"
}
output=$(shortcut_cleanup 2>&1)
rc=$?
unset -f rm
[[ "$rc" -ne 0 ]] || fail 'injected shortcut removal failure succeeded'
[[ "$output" == *'快捷命令清理失败'* ]] || fail "shortcut failure diagnostic missing: $output"
! grep -q '^OK:卸载完成$' "$testdir/ok.events" || fail 'shortcut failure emitted final success'
[[ -e "$testdir/local/vless" ]] || fail 'injected shortcut failure unexpectedly removed fixture'
command rm -f "$testdir/local/vless" || fail 'shortcut fixture cleanup failed'

printf 'PASS: residue, marker-removal refusal, partial write, retries, certificate OK ordering, certificate-path residue refusal, cert-json retention, stuck-marker guidance, shortcut absence/failure handling, four flock inodes\n'
printf 'PASS\n'
