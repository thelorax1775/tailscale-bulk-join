#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
    awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
    exit "${1:-0}"
}

case "${1:-}" in
    -h|--help) usage 0 ;;
esac

LOG="${TS_BULK_LOG:-/root/tailscale-bulk-$(date +%F_%H-%M-%S).log}"
LXC_CONF_DIR="${TS_BULK_LXC_CONF_DIR:-/etc/pve/lxc}"
TUN_DEV="${TS_BULK_TUN_DEV:-/dev/net/tun}"
TUN_MODULES_CONF="${TS_BULK_TUN_MODULES_CONF:-/etc/modules-load.d/tun.conf}"
AUTH_KEY="${TS_AUTHKEY:-}"
NODE="${PVE_NODE:-$(hostname -s)}"
EXTRA_ARGS="${TS_EXTRA_ARGS:-}"
HOSTNAME_PREFIX="${TS_HOSTNAME_PREFIX:-}"

if [[ -n "${TS_LOGIN_SERVER:-}" ]]; then
    EXTRA_ARGS="--login-server=${TS_LOGIN_SERVER} ${EXTRA_ARGS}"
fi

SUCCESS=0
FAILED=0
SKIPPED=0

AUTH_KEY_BAD=0

exec > >(tee -a "$LOG") 2>&1

# shellcheck disable=SC2154  # $s is assigned within the trap body itself
trap 's=$?; echo "[X] Unexpected error near line $LINENO (exit $s)" >&2' ERR

echo "======================================="
echo " Proxmox Bulk Tailscale Deployment"
echo "======================================="
echo "Log:  $LOG"
echo "Node: $NODE"
echo

if [[ "${TS_BULK_TEST_ONLY_SKIP_ROOT_CHECK:-0}" != "1" && "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "[X] This script must be run as root on a Proxmox VE node."
    exit 1
fi

if ! command -v pvesh >/dev/null 2>&1; then
    echo "[X] pvesh not found. This does not look like a Proxmox VE node."
    exit 1
fi

if [[ -z "$AUTH_KEY" ]]; then
    echo "[X] TS_AUTHKEY is not set. Export a valid Tailscale auth key first:"
    echo "    export TS_AUTHKEY='tskey-auth-...'"
    exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
    echo "[*] jq not found, installing..."
    { apt update -y && apt install -y jq; } >/dev/null 2>&1 || true
fi

if ! command -v jq >/dev/null 2>&1; then
    echo "[X] jq is required and could not be installed. Aborting."
    exit 1
fi

if [[ ! -c "$TUN_DEV" ]]; then
    echo "[!] $TUN_DEV is missing on the host — loading the tun module"
    if ! modprobe tun; then
        echo "[X] Could not load the tun module (modprobe tun failed). Aborting."
        exit 1
    fi
    if ! echo tun > "$TUN_MODULES_CONF"; then
        echo "[!] Could not write $TUN_MODULES_CONF; tun may not load after a host reboot"
    fi
fi

inc() {
    local -n _v="$1"
    _v=$(( _v + 1 ))
}

is_authkey_error() {
    printf '%s' "$1" | grep -qiE \
        'invalid key|key (has )?expired|expired key|already been used|requested tags.*(invalid|not permitted)'
}

redact() {
    local text
    text=$(cat)
    if [[ -n "$AUTH_KEY" ]]; then
        text=${text//"$AUTH_KEY"/[redacted-key]}
    fi
    [[ -n "$text" ]] || return 0
    printf '%s\n' "$text" | sed -E 's/tskey-[A-Za-z0-9_-]+/[redacted-key]/g'
}

is_lxc_tailscale_active() {
    pct exec "$1" -- sh -c '
        command -v tailscale >/dev/null 2>&1 || exit 1
        tailscale status >/dev/null 2>&1 || exit 1
        tailscale status 2>/dev/null | grep -qE "(^|[^0-9.])100\.[0-9]+\.[0-9]+\.[0-9]+"
    ' >/dev/null 2>&1
}

lxc_is_privileged() {
    local conf="$LXC_CONF_DIR/$1.conf"
    ! lxc_live_config "$conf" | grep -q '^unprivileged:\s*1'
}

wait_for_lxc_ready() {
    local ct="$1" timeout="${2:-30}" elapsed=0
    while (( elapsed < timeout )); do
        if pct exec "$ct" -- true >/dev/null 2>&1; then
            return 0
        fi
        sleep 3
        elapsed=$(( elapsed + 3 ))
    done
    return 1
}

lxc_live_config() {
    awk '/^\[/ { exit } { print }' "$1" 2>/dev/null
}

enable_tun_lxc() {
    local ct="$1"
    local conf="$LXC_CONF_DIR/${ct}.conf"

    if lxc_live_config "$conf" | grep -qE '^lxc\.cgroup2\.devices\.allow: c 10:200 rwm$|^dev[0-9]+:[[:space:]]*(path=)?/dev/net/tun([,[:space:]]|$)'; then
        return 1
    fi

    echo "[*] Enabling /dev/net/tun for CT $ct"

    if ! lxc_is_privileged "$ct"; then
        echo "[!] CT $ct is UNPRIVILEGED. TUN bind-mounts often fail at"
        echo "    runtime for unprivileged containers without a matching"
        echo "    lxc.idmap entry. Proceeding, but verify manually afterward."
    fi

    if [[ ! -e "$conf.bak-tailscale-bulk" ]]; then
        cp -p "$conf" "$conf.bak-tailscale-bulk" ||
            echo "[!] Could not back up $conf to $conf.bak-tailscale-bulk"
    fi

    local tmp rc
    tmp=$(mktemp) || { echo "[X] Could not edit $conf"; return 3; }
    awk '
        function emit() {
            print "# Tailscale requirement"
            print "lxc.cgroup2.devices.allow: c 10:200 rwm"
            print "lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file"
        }
        /^\[/ && !done { emit(); print ""; done = 1 }
        { print }
        END { if (!done) { print ""; emit() } }
    ' "$conf" > "$tmp" && cat "$tmp" > "$conf"
    rc=$?
    rm -f "$tmp"
    if [[ $rc -ne 0 ]]; then
        echo "[X] Could not edit $conf"
        return 3
    fi
    return 0
}

install_tailscale_lxc() {
    local ct="$1"
    pct exec "$ct" -- sh -c '
        set -e
        if command -v tailscale >/dev/null 2>&1; then
            echo "[+] Tailscale already installed"
            exit 0
        fi
        echo "[*] Installing dependencies..."
        if command -v apt >/dev/null 2>&1; then
            apt update -y >/dev/null 2>&1
            apt install -y curl ca-certificates >/dev/null 2>&1
        elif command -v apk >/dev/null 2>&1; then
            apk add --no-cache curl ca-certificates >/dev/null 2>&1
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y curl ca-certificates >/dev/null 2>&1
        elif command -v yum >/dev/null 2>&1; then
            yum install -y curl ca-certificates >/dev/null 2>&1
        else
            echo "[X] No supported package manager found" >&2
            exit 1
        fi
        echo "[*] Installing Tailscale..."
        curl -fsSL https://tailscale.com/install.sh | sh
    '
}

join_tailnet_lxc() {
    local ct="$1"
    local hostname="${HOSTNAME_PREFIX:-ct-}$ct"

    if is_lxc_tailscale_active "$ct"; then
        echo "[SKIP] Already in tailnet"
        return 0
    fi

    pct exec "$ct" -- sh -c 'systemctl enable --now tailscaled >/dev/null 2>&1' || true

    echo "[*] Joining tailnet (fresh enroll) as '$hostname'"

    local out
    if out=$(printf '%s\n' "$AUTH_KEY" | pct exec "$ct" -- sh -c "
        IFS= read -r key
        tailscale up --reset --authkey \"\$key\" --hostname '$hostname' $EXTRA_ARGS
    " 2>&1); then
        [[ -n "$out" ]] && printf '%s\n' "$out" | redact
        echo "[+] Joined tailnet"
        return 0
    fi

    [[ -n "$out" ]] && printf '%s\n' "$out" | redact

    if is_authkey_error "$out"; then
        echo "[X] Tailnet join failed — control server rejected the auth key"
        return 2
    fi

    echo "[X] Tailnet join failed"
    echo "    --- tailscaled journal (last 15 lines) ---"
    pct exec "$ct" -- journalctl -u tailscaled -n 15 --no-pager 2>/dev/null | redact | sed 's/^/    /' || true
    echo "    -------------------------------------------"
    return 1
}

process_lxc() {
    local ct="$1" name="$2"

    echo "---------------------------------------"
    echo "LXC $ct | $name"
    echo "---------------------------------------"

    if is_lxc_tailscale_active "$ct"; then
        echo "[SKIP] Tailscale already active in tailnet"
        inc SKIPPED
        return
    fi

    if [[ "$AUTH_KEY_BAD" -eq 1 ]]; then
        echo "[X] Skipping enroll — auth key was already rejected earlier this run."
        echo "    Supply a valid, reusable TS_AUTHKEY and re-run."
        inc FAILED
        return
    fi

    local modified=0
    local trc=0
    enable_tun_lxc "$ct" || trc=$?
    if [[ $trc -eq 0 ]]; then
        modified=1
    elif [[ $trc -eq 3 ]]; then
        echo "[X] TUN setup failed for CT $ct"
        inc FAILED
        return
    fi

    if ! install_tailscale_lxc "$ct"; then
        echo "[X] Install failed"
        inc FAILED
        return
    fi

    if [[ $modified -eq 1 ]]; then
        echo "[*] Restarting CT $ct for TUN changes"
        if ! pct reboot "$ct"; then
            echo "[X] Restart failed for CT $ct"
            inc FAILED
            return
        fi
        wait_for_lxc_ready "$ct" 30 || true
        sleep 5
    fi

    local jrc=0
    join_tailnet_lxc "$ct" || jrc=$?
    if [[ $jrc -eq 0 ]]; then
        inc SUCCESS
        echo
        return
    fi

    if [[ $jrc -eq 2 ]]; then
        AUTH_KEY_BAD=1
        echo "[X] Auth key rejected — the key is invalid, expired, or single-use"
        echo "    and already consumed by an earlier guest. Not rebooting CT $ct."
        echo "    Generate a fresh REUSABLE key and re-run:"
        echo "    https://login.tailscale.com/admin/settings/keys"
        inc FAILED
        echo
        return
    fi

    echo "[*] Join failed — rebooting CT $ct and retrying once"
    if ! pct reboot "$ct"; then
        echo "[X] Reboot failed for CT $ct"
        inc FAILED
        return
    fi

    if ! wait_for_lxc_ready "$ct" 30; then
        echo "[X] CT $ct did not come back up in time after reboot"
        inc FAILED
        return
    fi
    sleep 5

    jrc=0
    join_tailnet_lxc "$ct" || jrc=$?
    if [[ $jrc -eq 0 ]]; then
        echo "[+] Joined tailnet after reboot"
        inc SUCCESS
    else
        [[ $jrc -eq 2 ]] && AUTH_KEY_BAD=1
        echo "[X] Still failed after reboot — needs manual investigation"
        inc FAILED
    fi
    echo
}

vm_agent_ready() {
    qm guest cmd "$1" ping >/dev/null 2>&1
}

wait_for_vm_agent() {
    local vmid="$1" timeout="${2:-90}" elapsed=0
    while (( elapsed < timeout )); do
        if vm_agent_ready "$vmid"; then
            return 0
        fi
        sleep 5
        elapsed=$(( elapsed + 5 ))
    done
    return 1
}

vm_guest_exec() {
    local vmid="$1" cmd="$2" print_output="${3:-}" pass_stdin="${4:-}"
    local json exitcode outdata
    local -a qm_opts=(--timeout 60)
    [[ "$pass_stdin" == "stdin" ]] && qm_opts+=(--pass-stdin 1)

    json=$(qm guest exec "$vmid" "${qm_opts[@]}" -- sh -c "$cmd" 2>/dev/null) || return 1
    exitcode=$(echo "$json" | jq -r '.exitcode // 1')

    if [[ "$print_output" == "print" ]]; then
        outdata=$(echo "$json" | jq -r '."out-data" // ""')
        [[ -n "$outdata" ]] && echo "$outdata"
    fi

    [[ "$exitcode" == "0" ]]
}

is_vm_tailscale_active() {
    vm_guest_exec "$1" '
        command -v tailscale >/dev/null 2>&1 || exit 1
        tailscale status >/dev/null 2>&1 || exit 1
        tailscale status 2>/dev/null | grep -qE "(^|[^0-9.])100\.[0-9]+\.[0-9]+\.[0-9]+"
    '
}

install_tailscale_vm() {
    local vmid="$1"
    vm_guest_exec "$vmid" '
        set -e
        command -v tailscale >/dev/null 2>&1 && exit 0
        if command -v apt >/dev/null 2>&1; then
            apt update -y >/dev/null 2>&1
            apt install -y curl ca-certificates >/dev/null 2>&1
        elif command -v apk >/dev/null 2>&1; then
            apk add --no-cache curl ca-certificates >/dev/null 2>&1
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y curl ca-certificates >/dev/null 2>&1
        elif command -v yum >/dev/null 2>&1; then
            yum install -y curl ca-certificates >/dev/null 2>&1
        fi
        curl -fsSL https://tailscale.com/install.sh | sh
    '
}

join_tailnet_vm() {
    local vmid="$1"
    local hostname="${HOSTNAME_PREFIX:-vm-}$vmid"

    if is_vm_tailscale_active "$vmid"; then
        echo "[SKIP] Already in tailnet"
        return 0
    fi

    vm_guest_exec "$vmid" 'systemctl enable --now tailscaled >/dev/null 2>&1' || true

    echo "[*] Joining tailnet (fresh enroll) as '$hostname'"

    local out
    if out=$(printf '%s\n' "$AUTH_KEY" | vm_guest_exec "$vmid" \
        "IFS= read -r key; tailscale up --reset --authkey \"\$key\" --hostname '$hostname' $EXTRA_ARGS 2>&1" print stdin); then
        [[ -n "$out" ]] && printf '%s\n' "$out" | redact
        echo "[+] Joined tailnet"
        return 0
    fi

    [[ -n "$out" ]] && printf '%s\n' "$out" | redact

    if is_authkey_error "$out"; then
        echo "[X] Tailnet join failed — control server rejected the auth key"
        return 2
    fi

    echo "[X] Tailnet join failed"
    echo "    --- tailscaled journal (last 15 lines) ---"
    vm_guest_exec "$vmid" 'journalctl -u tailscaled -n 15 --no-pager' print | redact | sed 's/^/    /' || true
    echo "    -------------------------------------------"
    return 1
}

process_vm() {
    local vmid="$1" name="$2"

    echo "---------------------------------------"
    echo "VM $vmid | $name"
    echo "---------------------------------------"

    if ! vm_agent_ready "$vmid"; then
        echo "[SKIP] QEMU guest agent not responding."
        echo "       Install/enable qemu-guest-agent inside this VM first"
        echo "       (console or SSH), then re-run this script."
        inc SKIPPED
        return
    fi

    if is_vm_tailscale_active "$vmid"; then
        echo "[SKIP] Tailscale already active in tailnet"
        inc SKIPPED
        return
    fi

    if [[ "$AUTH_KEY_BAD" -eq 1 ]]; then
        echo "[X] Skipping enroll — auth key was already rejected earlier this run."
        echo "    Supply a valid, reusable TS_AUTHKEY and re-run."
        inc FAILED
        return
    fi

    if ! install_tailscale_vm "$vmid"; then
        echo "[X] Install failed"
        inc FAILED
        return
    fi

    local jrc=0
    join_tailnet_vm "$vmid" || jrc=$?
    if [[ $jrc -eq 0 ]]; then
        inc SUCCESS
        echo
        return
    fi

    if [[ $jrc -eq 2 ]]; then
        AUTH_KEY_BAD=1
        echo "[X] Auth key rejected — the key is invalid, expired, or single-use"
        echo "    and already consumed by an earlier guest. Not rebooting VM $vmid."
        echo "    Generate a fresh REUSABLE key and re-run:"
        echo "    https://login.tailscale.com/admin/settings/keys"
        inc FAILED
        echo
        return
    fi

    echo "[*] Join failed — rebooting VM $vmid and retrying once"
    if ! qm reboot "$vmid"; then
        echo "[X] Reboot failed for VM $vmid"
        inc FAILED
        return
    fi

    if ! wait_for_vm_agent "$vmid" 90; then
        echo "[X] Guest agent did not come back after reboot for VM $vmid"
        inc FAILED
        return
    fi
    sleep 5

    jrc=0
    join_tailnet_vm "$vmid" || jrc=$?
    if [[ $jrc -eq 0 ]]; then
        echo "[+] Joined tailnet after reboot"
        inc SUCCESS
    else
        [[ $jrc -eq 2 ]] && AUTH_KEY_BAD=1
        echo "[X] Still failed after reboot — needs manual investigation"
        inc FAILED
    fi
    echo
}

echo "[*] Scanning LXC containers on node '$NODE'..."
if ! lxc_list=$(pvesh get "/nodes/$NODE/lxc" --output-format json); then
    echo "[X] Could not list containers on node '$NODE'. Is PVE_NODE right? (see the pvesh error above)"
    exit 1
fi
while IFS=$'\t' read -r CT STATUS NAME; do
    if [[ "$STATUS" != "running" ]]; then
        echo "[SKIP] CT $CT ($NAME) not running"
        inc SKIPPED
        continue
    fi
    process_lxc "$CT" "$NAME" </dev/null || echo "[X] Unexpected failure processing CT $CT — continuing with next container"
done < <(jq -r '.[] | [.vmid, .status, .name] | @tsv' <<<"$lxc_list")

echo
echo "[*] Scanning VMs on node '$NODE'..."
if ! vm_list=$(pvesh get "/nodes/$NODE/qemu" --output-format json); then
    echo "[X] Could not list VMs on node '$NODE'. Is PVE_NODE right? (see the pvesh error above)"
    exit 1
fi
while IFS=$'\t' read -r VMID STATUS NAME; do
    if [[ "$STATUS" != "running" ]]; then
        echo "[SKIP] VM $VMID ($NAME) not running"
        inc SKIPPED
        continue
    fi
    process_vm "$VMID" "$NAME" </dev/null || echo "[X] Unexpected failure processing VM $VMID — continuing with next VM"
done < <(jq -r '.[] | [.vmid, .status, .name] | @tsv' <<<"$vm_list")

echo
echo "======================================="
echo " DONE"
echo "======================================="
echo "Success : $SUCCESS"
echo "Skipped : $SKIPPED"
echo "Failed  : $FAILED"
echo "Log     : $LOG"

if [[ "$AUTH_KEY_BAD" -eq 1 ]]; then
    echo
    echo "[!] The control server rejected your auth key partway through this run."
    echo "    Guests that still needed enrolling were left unjoined. The usual"
    echo "    cause is a SINGLE-USE key: the first guest consumes it and every"
    echo "    later guest is rejected. Generate a REUSABLE, pre-authorized key"
    echo "    and re-run — already-joined guests will simply be skipped."
    echo "    https://login.tailscale.com/admin/settings/keys"
fi
