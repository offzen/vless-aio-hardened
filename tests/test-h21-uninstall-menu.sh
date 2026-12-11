#!/usr/bin/env bash
# Offline regression; invoke with the product script as argument 1.
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
boot() {
    export VLESS_SOURCE_ONLY=1 VLESS_TEST_CFG="$STATE/cfg" VLESS_TEST_LOG_ROOT="$STATE/log"
    mkdir -p "$STATE" || fail 'mkdir state'
    source "$PRODUCT" || fail 'source failed'
    set +e
    set +u
    [[ "$CFG" == "$STATE/cfg" ]] || fail 'product ignored test configuration'
    local original prefix section name
    original=$(declare -f do_uninstall) || fail 'missing uninstall'
    prefix=$(sed '/^[[:space:]]*local installed_protocols/,$d' <<<"$original")
    section=$(sed -n '/_info "删除配置目录\.\.\."/,/    _ok "卸载完成"/p' <<<"$original")
    [[ "$original" == *'local installed_protocols'* && "$prefix" == *'check_installed'* && "$prefix" == *'_uninstall_pending'* && "$prefix" == *'read -rp'* ]] || fail 'uninstall prefix boundary changed'
    [[ "$section" == *'_info "删除配置目录..."'* && "$section" == *'_info "删除快捷命令..."'* && "$section" == *'_ok "卸载完成"'* ]] || fail 'cleanup boundaries changed'
    section=$(sed "s#/usr/local/bin#$STATE/local#g; s#/usr/bin#$STATE/usr#g" <<<"$section")
    section=$(sed '$d' <<<"$section")
    eval "$prefix
$section
}" || fail 'limited uninstall definition failed'
    eval "$(declare -f do_uninstall | sed '1s/do_uninstall/limited_uninstall/')" || fail 'save limited uninstall'
    eval "$(declare -f _pause | sed '1s/_pause/saved_pause/')" || fail 'save real pause'
    eval "$(declare -f _lockdir_acquire | sed '1s/_lockdir_acquire/saved_lock_acquire/')" || fail 'save real acquisition'
    eval "$(declare -f _lockdir_release | sed '1s/_lockdir_release/saved_lock_release/')" || fail 'save real release'
    for name in check_root init_log db_migrate_to_multiuser _auto_update_system_script _init_version_cache _update_all_versions_async _check_script_update_async _get_latest_script_hash _get_core_version_with_status _get_script_update_info _get_core_version _check_version_updates_async _line _dline _info _warn get_installed_protocols warp_status db_get_warp_mode; do
        eval "$name() { :; }"
    done
    _has_script_update() { return 1; }
    clear() { printf 'FRAME\n'; }
    _pause() {
        printf 'PAUSE-BEGIN\n'
        saved_pause
        local rc=$?
        [[ "$rc" -eq 0 && -z "$REPLY" ]] || fail 'pause must consume an actual empty-enter, not EOF or next choice'
        printf 'PAUSE\n'
    }
    _ok() {
        printf 'OK:%s\n' "$*" >> "$STATE/ok.events" || fail 'write OK event'
        if [[ -e "$CFG/.uninstall.pending" || -L "$CFG/.uninstall.pending" ]]; then
            printf 'premature OK\n' >> "$STATE/violation" || fail 'write success violation'
        fi
        printf 'OK:%s\n' "$*"
    }
    _lockdir_acquire() {
        [[ "$1" != "${FAIL_LOCK_PATH:-}" ]] || return 1
        saved_lock_acquire "$@"
    }
    _lockdir_release() {
        printf '%s\n' "$1" >> "$STATE/releases" || fail 'write release trace'
        saved_lock_release "$@"
    }
    do_uninstall() {
        : > "$STATE/ok.events" || fail 'reset OK events'
        if [[ -n "${RETRY_FAILURES:-}" ]]; then
            FAIL_FIND=0
            if (( RETRY_FAILURES > 0 )); then
                FAIL_FIND=1
                RETRY_FAILURES=$((RETRY_FAILURES - 1))
            fi
        fi
        limited_uninstall "$@"
        local rc=$?
        if [[ "$rc" -ne 0 && -s "$STATE/ok.events" ]]; then
            printf 'failed uninstall emitted OK\n' >> "$STATE/violation" || fail 'write failure violation'
        fi
        printf 'RESULT:%s\n' "$rc"
        return "$rc"
    }
    declare -gA flock_inodes=()
    mkdir -p "$CFG/cache" || fail 'mkdir flock fixtures'
    local path
    for path in "$CFG/.reload-apply.xray.lock.flock" "$CFG/.reload-apply.singbox.lock.flock" "$CFG/cache/traffic.lock.flock" "$CFG/db.json.lock.flock"; do
        : >> "$path" || fail 'seed flock'
        flock_inodes["$path"]=$(stat -c '%i' "$path") || fail 'stat flock'
    done
    _item() { printf 'ITEM:%s\n' "$1"; }
    _err() { printf '%s\n' "$*" >&2; }
    do_install_server() { fail 'unexpected installation'; }
    do_update() { fail 'unexpected update'; }
    WARP_CONF_FILE="$STATE/absent-warp.conf"
    [[ ! -e "$WARP_CONF_FILE" ]] || fail 'unexpected WARP configuration'
    FAIL_FIND=0
}
find() {
    local arg
    local -a args=()
    for arg in "$@"; do
        if [[ "$arg" == -delete && "$FAIL_FIND" == 1 ]]; then
            args+=('!' -path "$CFG/join.txt" '!' -path "$CFG/sub_uuid")
        fi
        args+=("$arg")
    done
    command find "${args[@]}"
}
assert_no_locks() {
    local remaining path
    [[ ! -s "$STATE/violation" ]] || fail "success event violation: $(cat "$STATE/violation")"
    for path in "${!flock_inodes[@]}"; do
        [[ -f "$path" && ! -L "$path" ]] || fail "missing/unsafe flock: $path"
        [[ "$(stat -c '%i' "$path")" == "${flock_inodes[$path]}" ]] || fail "changed flock inode: $path"
    done
    remaining=$(command find "$CFG" -type d -name '*.lock' -print) || fail 'lock scan failed'
    [[ -z "$remaining" ]] || fail "directory locks remain: $remaining"
    [[ ! -d "$CFG/.reload-apply.xray.lock" && ! -d "$CFG/.reload-apply.singbox.lock" && ! -d "$(_traffic_lock_dir)" ]] || fail 'publication/traffic lock remains'
}
seed() {
    init_db || fail 'init_db failed'
    mkdir -p "$CFG/cache" || fail 'mkdir cache'
    printf '{}\n' > "$CFG/config.json" || fail 'seed config'
    printf 'credential\n' > "$CFG/join.txt" || fail 'seed join'
    printf 'token\n' > "$CFG/sub_uuid" || fail 'seed token'
    check_installed || fail 'seed not installed'
}
assert_pending() {
    [[ -f "$CFG/.uninstall.pending" && ! -L "$CFG/.uninstall.pending" ]] || fail 'unsafe/missing marker'
    [[ "$(cat "$CFG/.uninstall.pending")" == vless-uninstall-pending-v1 ]] || fail 'marker content'
    [[ "$(stat -c '%a' "$CFG/.uninstall.pending")" == 600 ]] || fail 'marker permissions'
    _uninstall_pending || fail 'pending predicate rejected marker'
}
fault() {
    seed
    FAIL_FIND=1
    do_uninstall <<<y > "$STATE/fault.out" 2>&1
    local rc=$?
    [[ "$rc" -ne 0 ]] || fail 'faulted uninstall succeeded'
    grep -q '配置残留清理失败' "$STATE/fault.out" || fail 'missing residue diagnostic'
    [[ ! -e "$CFG/config.json" && ! -e "$CFG/db.json" ]] || fail 'config/database remain'
    [[ -f "$CFG/join.txt" && -f "$CFG/sub_uuid" ]] || fail 'credentials not preserved'
    assert_pending
    assert_no_locks
    FAIL_FIND=0
}
run_menu() {
    local tail
    exec 9<&0 || fail 'open menu input'
    (main_menu <&9) > "$STATE/menu.out" 2>&1 || {
        cat "$STATE/menu.out" >&2
        fail 'menu failed'
    }
    IFS= read -r tail <&9 || fail 'menu consumed terminal sentinel or reached EOF'
    [[ "$tail" == END ]] || fail "menu exited before explicit zero: $tail"
    exec 9<&-
    [[ ! -s "$STATE/violation" ]] || fail 'menu success event violation'
}
menu() {
    printf '%s\n' "$@" END > "$STATE/input" || fail 'write input'
    run_menu < "$STATE/input"
}
assert_pause_order() {
    local expected=$1 cancelled=${2:-0}
    awk -v expected="$expected" -v cancelled="$cancelled" '
        /^FRAME$/ { if (phase != 0) exit 1; frames++; next }
        /配置残留清理失败/ { diagnostic=1 }
        /^RESULT:/ {
            if (phase != 0) exit 1
            if (cancelled) {
                if ($0 != "RESULT:0" || diagnostic) exit 1
            } else if ($0 == "RESULT:0") {
                if (diagnostic) exit 1
            } else if (!diagnostic) exit 1
            diagnostic=0; phase=1; results++; next
        }
        /^PAUSE-BEGIN$/ { if (phase != 1 || diagnostic) exit 1; phase=2; next }
        /^PAUSE$/ { if (phase != 2 || diagnostic) exit 1; phase=0; pauses++; next }
        END { if (phase != 0 || results != expected || pauses != expected || frames != expected+1) exit 1 }
    ' "$STATE/menu.out" || fail 'pending retry skipped pause or redrew before result and real empty-enter pause'
}
assert_retry() {
    local initial
    initial=$(awk '/^ITEM:/ {print; if ($0 == "ITEM:0") exit}' "$STATE/menu.out")
    [[ "$initial" == $'ITEM:13\nITEM:0' ]] || fail "unexpected initial menu: $initial"
    ! grep -q '无效选择' "$STATE/menu.out" || fail 'retry rejected'
    [[ ! -e "$CFG/.uninstall.pending" && ! -L "$CFG/.uninstall.pending" ]] || fail 'marker remains'
    [[ ! -e "$CFG/join.txt" && ! -e "$CFG/sub_uuid" ]] || fail 'credentials remain'
    [[ ! -e "$CFG/config.json" ]] || fail 'core config remains after successful retry'
    [[ ! -e "$CFG/db.json" ]] || fail 'database remains after successful retry'
    assert_no_locks
}
if [[ "$1" == --worker ]]; then
    PRODUCT=$2 STATE=$3
    [[ "$STATE" == /* && -f "$PRODUCT" ]] || fail 'invalid worker arguments'
    boot
    assert_pending
    run_menu || fail 'worker menu failed'
    assert_retry
    assert_pause_order 1
    printf 'PASS: freshly sourced worker, real status/init_db/pause\n'
    exit 0
fi
PRODUCT=${1:-$ROOT/vless-server.sh}
[[ -f "$PRODUCT" ]] || fail 'usage: test-h21-uninstall-menu.sh [PRODUCT]'
PRODUCT=$(realpath -- "$PRODUCT") || fail 'resolve product'
SELF=$(realpath -- "$0") || fail 'resolve test'
ROOT=$(mktemp -d) || fail 'mktemp failed'
ROOT=$(realpath -- "$ROOT") || fail 'resolve root'
[[ -n "$ROOT" && -d "$ROOT" && "$ROOT" != / ]] || fail 'unsafe root'
trap 'command rm -rf -- "$ROOT"' EXIT
(
    STATE="$ROOT/same"; boot; fault
    RETRY_FAILURES=2
    menu 13 y '' 13 y '' 13 y '' 0
    assert_pause_order 3
    assert_retry
    [[ "$(grep -c '^RESULT:1$' "$STATE/menu.out")" == 2 ]] || fail 'expected two failed menu retries'
    [[ "$(grep -c '^RESULT:0$' "$STATE/menu.out")" == 1 ]] || fail 'expected successful menu retry'
    printf 'PASS: same-source repeated failure then success, real status/init_db/pause\n'
) || fail 'same-process retry'
(
    STATE="$ROOT/fresh"; boot; fault
    printf '13\ny\n\n0\nEND\n' > "$STATE/worker.input" || fail 'worker input'
    bash "$SELF" --worker "$PRODUCT" "$STATE" < "$STATE/worker.input" || fail 'fresh worker'
) || fail 'fresh-process retry'
for kind in absent wrong newline nul directory symlink; do
    (
        STATE="$ROOT/$kind"; boot
        mkdir -p "$CFG" || fail 'mkdir config'
        case "$kind" in
            wrong) printf 'wrong\n' > "$CFG/.uninstall.pending" || fail 'wrong marker' ;;
            newline) printf 'vless-uninstall-pending-v1\n\n' > "$CFG/.uninstall.pending" || fail 'extra-newline marker' ;;
            nul) printf 'vless-uninstall-pending-v1\n\0' > "$CFG/.uninstall.pending" || fail 'nul marker' ;;
            directory) mkdir "$CFG/.uninstall.pending" || fail 'directory marker' ;;
            symlink) printf 'vless-uninstall-pending-v1\n' > "$STATE/target"; ln -s "$STATE/target" "$CFG/.uninstall.pending" || fail 'symlink marker' ;;
        esac
        menu 13 0
        ! grep -q '^ITEM:13$' "$STATE/menu.out" || fail 'invalid marker exposed retry'
        grep -q '无效选择' "$STATE/menu.out" || fail 'invalid choice accepted'
        [[ -f "$CFG/db.json" ]] || fail 'real init_db did not create database'
        ! _uninstall_pending || fail 'invalid marker accepted'
        [[ "$kind" != absent || ! -e "$CFG/.uninstall.pending" ]] || fail 'init_db created marker'
        printf 'PASS: real empty-db menu rejects %s marker\n' "$kind"
    ) || fail "negative marker: $kind"
done
(
    STATE="$ROOT/cancel"; boot; fault; menu 13 n '' 0
    assert_pause_order 1 1
    [[ ! -s "$STATE/ok.events" ]] || fail 'cancellation emitted OK'
    assert_pending
    [[ -f "$CFG/join.txt" && -f "$CFG/sub_uuid" ]] || fail 'cancellation removed credentials'
    ! grep -q '无效选择' "$STATE/menu.out" || fail 'cancellation rejected'
    assert_no_locks
) || fail 'cancellation'
(
    STATE="$ROOT/cert"; boot; fault
    mkdir -p "$CFG/certs" "$CFG/cache" || fail 'mkdir retained directories'
    touch "$CFG/certs/test.pem" "$CFG/cache/retained" "$CFG/paused" || fail 'seed retained files'
    do_uninstall <<<y > "$STATE/cert.out" 2>&1 || fail 'certificate uninstall failed'
    for file in join.txt sub_uuid cache/retained paused certs/test.pem; do
        [[ -f "$CFG/$file" ]] || fail "certificate cleanup removed $file"
    done
    [[ ! -e "$CFG/.uninstall.pending" && ! -L "$CFG/.uninstall.pending" ]] || fail 'certificate marker remains'
    grep -q '^OK:证书已保留' "$STATE/ok.events" || fail 'certificate OK event missing'
    assert_no_locks
    printf 'PASS: certificate retention and OK after marker removal\n'
) || fail 'certificate retention'
(
    STATE="$ROOT/shortcut"; boot; seed
    mkdir -p "$STATE/local" "$STATE/usr" || fail 'mkdir shortcut fixtures'
    : > "$STATE/local/vless" || fail 'seed shortcut fixture'
    rm() {
        local arg
        for arg in "$@"; do
            [[ "$arg" != "$STATE/local/vless" ]] || return 1
        done
        command rm "$@"
    }
    do_uninstall <<<y > "$STATE/shortcut-fail.out" 2>&1
    rc=$?
    [[ "$rc" -ne 0 ]] || fail 'shortcut failure succeeded'
    grep -q '快捷命令清理失败' "$STATE/shortcut-fail.out" || fail 'shortcut failure diagnostic missing'
    [[ ! -s "$STATE/ok.events" ]] || fail 'shortcut failure emitted config success'
    assert_pending
    [[ ! -e "$CFG/config.json" && ! -e "$CFG/db.json" ]] || fail 'shortcut failure left core files'
    unset -f rm
    do_uninstall <<<y > "$STATE/shortcut-retry.out" 2>&1 || fail 'shortcut retry failed'
    [[ ! -e "$CFG/.uninstall.pending" && ! -L "$CFG/.uninstall.pending" ]] || fail 'shortcut retry left marker'
    grep -q '^OK:配置文件已清理$' "$STATE/ok.events" || fail 'shortcut retry did not finish cleanup successfully'
    assert_no_locks
    printf 'PASS: shortcut failure retains marker and fresh direct retry succeeds\n'
) || fail 'shortcut failure retry'
assert_releases() {
    local expected=$1
    [[ "$(cat "$STATE/releases")" == "$expected" ]] || fail "incorrect reverse release trace: $(cat "$STATE/releases")"
    assert_no_locks
}
for kind in wrong directory symlink; do
    (
        STATE="$ROOT/direct-$kind"; boot; seed
        marker="$CFG/.uninstall.pending"
        case "$kind" in
            wrong) printf 'wrong\n' > "$marker" || fail 'direct wrong marker' ;;
            directory) mkdir "$marker" || fail 'direct directory marker'; printf 'child\n' > "$marker/child" || fail 'directory child' ;;
            symlink) printf 'vless-uninstall-pending-v1\n' > "$STATE/target" || fail 'direct target'; ln -s "$STATE/target" "$marker" || fail 'direct symlink' ;;
        esac
        cp "$CFG/config.json" "$STATE/config.before" || fail 'snapshot config'
        cp "$CFG/db.json" "$STATE/db.before" || fail 'snapshot database'
        before=$(stat -c '%i:%a:%F' "$marker") || fail 'snapshot marker'
        : > "$STATE/releases" || fail 'reset releases'
        do_uninstall <<<y > "$STATE/direct.out" 2>&1
        rc=$?
        [[ "$rc" -ne 0 ]] || fail "$kind unsafe uninstall succeeded"
        grep -q '卸载待处理标记路径不安全' "$STATE/direct.out" || fail "$kind unsafe diagnostic missing"
        [[ ! -s "$STATE/ok.events" ]] || fail "$kind unsafe uninstall emitted OK"
        cmp -s "$CFG/config.json" "$STATE/config.before" || fail "$kind changed config"
        cmp -s "$CFG/db.json" "$STATE/db.before" || fail "$kind changed database"
        [[ "$(cat "$CFG/join.txt")" == credential && "$(cat "$CFG/sub_uuid")" == token ]] || fail "$kind changed credentials"
        [[ "$(stat -c '%i:%a:%F' "$marker")" == "$before" ]] || fail "$kind replaced marker"
        case "$kind" in
            wrong) [[ "$(cat "$marker")" == wrong ]] || fail 'wrong marker changed' ;;
            directory) [[ -d "$marker" && "$(cat "$marker/child")" == child ]] || fail 'directory marker changed' ;;
            symlink) [[ -L "$marker" && "$(readlink "$marker")" == "$STATE/target" && "$(cat "$STATE/target")" == vless-uninstall-pending-v1 ]] || fail 'symlink or target changed' ;;
        esac
        expected=$(printf '%s\n' "$CFG/db.json.lock" "$(_traffic_lock_dir)" "$CFG/.reload-apply.singbox.lock" "$CFG/.reload-apply.xray.lock")
        assert_releases "$expected"
        printf 'PASS: direct installed %s marker, preserved state, four reverse releases\n' "$kind"
    ) || fail "direct unsafe marker: $kind"
done
for position in 1 2 3 4; do
    (
        STATE="$ROOT/lock-$position"; boot; fault
        paths=("$CFG/.reload-apply.xray.lock" "$CFG/.reload-apply.singbox.lock" "$(_traffic_lock_dir)" "$CFG/db.json.lock")
        FAIL_LOCK_PATH=${paths[$((position - 1))]}
        : > "$STATE/releases" || fail 'reset lock releases'
        do_uninstall <<<y > "$STATE/lock.out" 2>&1
        rc=$?
        [[ "$rc" -ne 0 ]] || fail "lock $position failure succeeded"
        grep -q '配置发布/流量/数据库锁未全部获取' "$STATE/lock.out" || fail "lock $position diagnostic missing"
        [[ ! -s "$STATE/ok.events" ]] || fail "lock $position emitted OK"
        assert_pending
        [[ ! -e "$CFG/config.json" && ! -e "$CFG/db.json" ]] || fail "lock $position recreated core files"
        [[ "$(cat "$CFG/join.txt")" == credential && "$(cat "$CFG/sub_uuid")" == token ]] || fail "lock $position changed credentials"
        expected=''
        for ((i=position-2; i>=0; i--)); do
            [[ -z "$expected" ]] || expected+=$'\n'
            expected+=${paths[$i]}
        done
        assert_releases "$expected"
        unset FAIL_LOCK_PATH
        : > "$STATE/releases" || fail 'reset retry releases'
        do_uninstall <<<y > "$STATE/retry.out" 2>&1 || fail "lock $position retry failed"
        [[ ! -e "$CFG/.uninstall.pending" && ! -L "$CFG/.uninstall.pending" ]] || fail "lock $position retry left marker"
        [[ ! -e "$CFG/join.txt" && ! -e "$CFG/sub_uuid" && ! -e "$CFG/config.json" && ! -e "$CFG/db.json" ]] || fail "lock $position retry left files"
        expected=$(printf '%s\n' "${paths[3]}" "${paths[2]}" "${paths[1]}" "${paths[0]}")
        assert_releases "$expected"
        printf 'PASS: acquisition position %s refused promptly, reverse release, successful retry\n' "$position"
    ) || fail "lock acquisition position: $position"
done
printf 'PASS\n'
