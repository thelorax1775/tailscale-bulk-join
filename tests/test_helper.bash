#!/usr/bin/env bash

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/tailscale-bulk-deploy.sh"
STUB_HOST_DIR="$REPO_ROOT/tests/stubs/host"
export STUB_GUEST_DIR="$REPO_ROOT/tests/stubs/guest"

FAKE_KEY="tskey-auth-FAKE"

TUN_ALLOW_LINE='lxc.cgroup2.devices.allow: c 10:200 rwm'
TUN_MOUNT_LINE='lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file'

setup_fake_node() {
    export FAKE_ROOT="$BATS_TEST_TMPDIR/fake"
    export FAKE_NODE="testnode"
    mkdir -p "$FAKE_ROOT/guests" "$FAKE_ROOT/lxc-conf" "$BATS_TEST_TMPDIR/home"
    echo '[]' > "$FAKE_ROOT/lxc.json"
    echo '[]' > "$FAKE_ROOT/qemu.json"
    : > "$FAKE_ROOT/calls.log"

    REAL_BASH="$(type -P bash)"
    REAL_GREP="$(type -P grep)"
    REAL_TRUE="$(type -P true)"
    STUB_LN="$(type -P ln)"
    export STUB_LN

    # shellcheck disable=SC2034  # used by tests that rebuild PATH
    ORIG_PATH="$PATH"
    export PATH="$STUB_HOST_DIR:$PATH"
    export HOME="$BATS_TEST_TMPDIR/home"

    export TS_BULK_LOG="$FAKE_ROOT/run.log"
    export TS_BULK_LXC_CONF_DIR="$FAKE_ROOT/lxc-conf"
    export TS_BULK_TUN_DEV="/dev/null"
    export TS_BULK_TUN_MODULES_CONF="$FAKE_ROOT/tun.conf"
    export TS_BULK_TEST_ONLY_SKIP_ROOT_CHECK=1
    export PVE_NODE="$FAKE_NODE"
    export TS_AUTHKEY="$FAKE_KEY"
    unset TS_EXTRA_ARGS TS_HOSTNAME_PREFIX TS_LOGIN_SERVER
}

_add_guest() {
    local kind="$1" id="$2" name="$3" status="$4" pkg="$5"
    local list="$FAKE_ROOT/$kind.json" bin="$FAKE_ROOT/guests/$id/bin" tool

    jq --argjson id "$id" --arg name "$name" --arg status "$status" \
        '. + [{vmid: $id, name: $name, status: $status}]' "$list" > "$list.new"
    mv "$list.new" "$list"

    mkdir -p "$bin"
    ln -s "$REAL_BASH" "$bin/bash"
    ln -s "$REAL_GREP" "$bin/grep"
    ln -s "$REAL_TRUE" "$bin/true"
    for tool in curl sh systemctl journalctl; do
        ln -s "$STUB_GUEST_DIR/$tool" "$bin/$tool"
    done
    if [[ "$pkg" != "none" ]]; then
        ln -s "$STUB_GUEST_DIR/pkgmgr" "$bin/$pkg"
    fi
}

add_lxc() {
    local id="$1" name="$2" status="${3:-running}" pkg="${4:-apt}"
    _add_guest lxc "$id" "$name" "$status" "$pkg"
    printf 'arch: amd64\nhostname: %s\nmemory: 512\n' "$name" > "$(lxc_conf "$id")"
}

add_vm() {
    local id="$1" name="$2" status="${3:-running}" pkg="${4:-apt}"
    _add_guest qemu "$id" "$name" "$status" "$pkg"
    : > "$FAKE_ROOT/guests/$id/agent"
}

lxc_conf() { echo "$FAKE_ROOT/lxc-conf/$1.conf"; }

lxc_has_tun() {
    printf '\n# Tailscale requirement\n%s\n%s\n' "$TUN_ALLOW_LINE" "$TUN_MOUNT_LINE" >> "$(lxc_conf "$1")"
}

lxc_unprivileged() { echo 'unprivileged: 1' >> "$(lxc_conf "$1")"; }

vm_agent_down() { rm -f "$FAKE_ROOT/guests/$1/agent"; }

guest_has_tailscale() {
    ln -sf "$STUB_GUEST_DIR/tailscale" "$FAKE_ROOT/guests/$1/bin/tailscale"
}

guest_joined() {
    guest_has_tailscale "$1"
    : > "$FAKE_ROOT/guests/$1/joined"
}

guest_up_plan() {
    local id="$1"
    shift
    printf '%s\n' "$@" > "$FAKE_ROOT/guests/$id/up_plan"
}

guest_flag() { : > "$FAKE_ROOT/guests/$1/$2"; }

guest_no_bash() { : > "$FAKE_ROOT/guests/$1/no_bash"; }

run_script() {
    run bash "$SCRIPT" "$@"
}

run_fn() {
    local FAKE_PVESH_EMPTY=1
    export FAKE_PVESH_EMPTY
    # shellcheck disable=SC2016  # expanded by the child shell, not here
    run bash -c 'source "$1" >/dev/null 2>&1; trap - ERR; set +e; shift; "$@"' _ "$SCRIPT" "$@"
}

calls() { cat "$FAKE_ROOT/calls.log"; }

count_calls() { grep -cF -- "$1" "$FAKE_ROOT/calls.log" || true; }

_fail() {
    {
        echo "FAILED: $1"
        echo "--- exit status: ${status:-?}"
        echo "--- output:"
        echo "${output:-}"
        echo "--- stub calls:"
        cat "$FAKE_ROOT/calls.log" 2>/dev/null
    } >&2
    return 1
}

assert_status() {
    [[ "$status" -eq "$1" ]] || _fail "expected exit status $1"
}

assert_output_has() {
    [[ "$output" == *"$1"* ]] || _fail "output should contain: $1"
}

refute_output_has() {
    [[ "$output" != *"$1"* ]] || _fail "output should NOT contain: $1"
}

assert_calls() {
    local n
    n="$(count_calls "$2")"
    [[ "$n" -eq "$1" ]] || _fail "expected $1 call(s) containing '$2', saw $n"
}

refute_lxc_tun() {
    if grep -qF -- "$TUN_ALLOW_LINE" "$(lxc_conf "$1")"; then
        _fail "CT $1 config should not have the TUN lines"
    fi
}

assert_summary() {
    assert_output_has "Success : $1"
    assert_output_has "Skipped : $2"
    assert_output_has "Failed  : $3"
}

guest_status_out() {
    guest_has_tailscale "$1"
    printf '%s\n' "$2" > "$FAKE_ROOT/guests/$1/status_out"
}

lxc_snapshot_with_tun() {
    printf '\n[snap]\narch: amd64\n%s\n%s\nsnaptime: 1700000000\n' \
        "$TUN_ALLOW_LINE" "$TUN_MOUNT_LINE" >> "$(lxc_conf "$1")"
}

pct_reads_stdin() { export FAKE_PCT_READS_STDIN=1; }
