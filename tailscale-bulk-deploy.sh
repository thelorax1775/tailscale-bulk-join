#!/usr/bin/env bash
#
# Proxmox Bulk Tailscale Deployment
# Scans all LXC containers and VMs, installs Tailscale where missing,
# and joins them to the tailnet if they aren't already connected.
#
# REQUIREMENTS:
#   - Run as root on a Proxmox VE node.
#   - jq must be installed on the host (used to parse pvesh/qm JSON output).
#     The script will attempt to install it automatically on Debian-based hosts.
#   - TS_AUTHKEY env var must be set to a valid Tailscale auth key.
#   - For VMs: qemu-guest-agent must already be installed and running
#     *inside* the VM. There is no way to run commands inside a VM's OS
#     from the Proxmox host otherwise — this script can't bootstrap the
#     agent remotely. VMs without a responding agent are skipped with a
#     message telling you to install it manually (console/SSH) once;
#     after that this script will pick them up on future runs.
#
# USAGE:
#   export TS_AUTHKEY='tskey-auth-xxxxxxxxxxxx'
#   ./tailscale-bulk-deploy.sh
#
# OPTIONS:
#   -h, --help           Show this help and exit.
#   -V, --version        Print "tailscale-bulk-join <version>" and exit. The
#                        version is read from the VERSION file next to this
#                        script ("unknown" if it is missing).
#
# OPTIONAL ENVIRONMENT VARIABLES:
#   TS_EXTRA_ARGS        Extra flags appended to every `tailscale up` call,
#                        e.g. "--ssh --accept-routes --advertise-tags=tag:prox".
#   TS_HOSTNAME_PREFIX   Override the hostname prefix used when enrolling.
#                        Defaults to "ct-" for containers and "vm-" for VMs;
#                        set this to use a single custom prefix for both.
#   TS_LOGIN_SERVER      Point at a custom control server (Headscale, etc).
#                        Appended as `--login-server=<url>`.
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
    # Print the leading comment block (everything between the shebang and the
    # first blank/`set` line), stripping the leading "# ".
    awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
    exit "${1:-0}"
}

# Print the version from the VERSION file next to this script (symlinks
# resolved). Prints "unknown" if the file is missing or empty.
print_version() {
    local self dir ver=""
    self="$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
    dir="$(dirname -- "$self")"
    if [[ -r "$dir/VERSION" ]]; then
        IFS= read -r ver < "$dir/VERSION" || true
        ver="${ver//[[:space:]]/}"
    fi
    echo "tailscale-bulk-join ${ver:-unknown}"
    exit 0
}

case "${1:-}" in
    -h|--help) usage 0 ;;
    -V|--version) print_version ;;
esac

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
# The paths below can be overridden from the environment. The defaults
# are what every real run uses; the overrides exist so the test suite
# (tests/*.bats) can run the script against a temp dir instead of the host.
#   TS_BULK_LOG                 Log file path.
#   TS_BULK_LXC_CONF_DIR        Directory holding the <vmid>.conf container configs.
#   TS_BULK_TUN_DEV             Host TUN device to check (default /dev/net/tun).
#   TS_BULK_TUN_MODULES_CONF    Where to persist the tun module (default /etc/modules-load.d/tun.conf).
LOG="${TS_BULK_LOG:-/root/tailscale-bulk-$(date +%F_%H-%M-%S).log}"
LXC_CONF_DIR="${TS_BULK_LXC_CONF_DIR:-/etc/pve/lxc}"
TUN_DEV="${TS_BULK_TUN_DEV:-/dev/net/tun}"
TUN_MODULES_CONF="${TS_BULK_TUN_MODULES_CONF:-/etc/modules-load.d/tun.conf}"
AUTH_KEY="${TS_AUTHKEY:-}"
NODE="${PVE_NODE:-$(hostname -s)}"
EXTRA_ARGS="${TS_EXTRA_ARGS:-}"
HOSTNAME_PREFIX="${TS_HOSTNAME_PREFIX:-}"

# Assemble any always-on extra flags (login server, user-supplied extras).
if [[ -n "${TS_LOGIN_SERVER:-}" ]]; then
    EXTRA_ARGS="--login-server=${TS_LOGIN_SERVER} ${EXTRA_ARGS}"
fi

SUCCESS=0
FAILED=0
SKIPPED=0

# Set to 1 the moment the control server rejects our auth key. Once that
# happens no other guest can possibly enroll with the same key, so the rest
# of the run stops attempting fresh joins instead of needlessly rebooting
# every remaining guest to retry against a key we already know is dead.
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

# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------
# TEST-ONLY: TS_BULK_TEST_ONLY_SKIP_ROOT_CHECK=1 lets the test suite run this
# script unprivileged against stubbed pct/qm/pvesh. Never set it on a real
# node: without root nothing below can work.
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

# The most common cause of "tailscaled running but socket missing" is that
# the tun kernel module was never loaded on the Proxmox HOST, so there's
# nothing valid for any container's bind mount to point at, no matter how
# many times the container itself is restarted. On Proxmox VE the kernel
# normally has tun built in, so /dev/net/tun already exists. We only load
# and persist the module when the device is missing.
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

# Safe counter increment. `((x++))` returns a *false* exit status when x is
# currently 0 (post-increment evaluates to the old value), which trips
# `set -e` the first time any counter goes from 0 to 1. This avoids that.
inc() {
    local -n _v="$1"
    _v=$(( _v + 1 ))
}

# Detects whether a failed `tailscale up` failed specifically because the
# control server rejected the auth key (invalid, expired, or a single-use
# key that a previous guest already consumed). These are NOT fixable by
# rebooting and retrying — every subsequent guest will hit the same wall —
# so callers use this to fail fast and short-circuit the rest of the run.
is_authkey_error() {
    printf '%s' "$1" | grep -qiE \
        'invalid key|key (has )?expired|expired key|already been used|requested tags.*(invalid|not permitted)'
}

# Filter: copies stdin to stdout with every auth key hidden. Guest output is
# only ever printed through this, because `tailscale up` can echo its whole
# command line (including --auth-key=tskey-...) in an error, and everything we
# print is also written to the run log. Hides the literal key we were given
# and anything shaped like a Tailscale key.
redact() {
    local text
    text=$(cat)
    if [[ -n "$AUTH_KEY" ]]; then
        text=${text//"$AUTH_KEY"/[redacted-key]}
    fi
    [[ -n "$text" ]] || return 0
    printf '%s\n' "$text" | sed -E 's/tskey-[A-Za-z0-9_-]+/[redacted-key]/g'
}

# ---------------------------------------------------------------------------
# LXC helpers
# ---------------------------------------------------------------------------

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

# Polls until a container responds to pct exec, up to timeout seconds.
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

# Prints the live part of a container config: the lines before the first
# "[name]" snapshot header.
lxc_live_config() {
    awk '/^\[/ { exit } { print }' "$1" 2>/dev/null
}

enable_tun_lxc() {
    local ct="$1"
    local conf="$LXC_CONF_DIR/${ct}.conf"

    # Only the live part of the config counts: from the first "[name]" header
    # on, everything belongs to a snapshot and is neither read nor changed.
    # "Already configured" is either the legacy cgroup2 allow line or a Proxmox
    # device passthrough line "devN: [path=]/dev/net/tun[,options...]" (Proxmox
    # 8.1+, Datacenter -> Container -> Options -> Device Passthrough): both
    # give the container /dev/net/tun without the bind mount being added here.
    # Returns:
    #   0 = TUN lines added (config changed)
    #   1 = already configured (TUN lines already present in live config)
    #   3 = could not edit config (mktemp or write failure)
    if lxc_live_config "$conf" | grep -qE '^lxc\.cgroup2\.devices\.allow: c 10:200 rwm$|^dev[0-9]+:[[:space:]]*(path=)?/dev/net/tun([,[:space:]]|$)'; then
        return 1   # already configured, nothing changed
    fi

    echo "[*] Enabling /dev/net/tun for CT $ct"

    if ! lxc_is_privileged "$ct"; then
        echo "[!] CT $ct is UNPRIVILEGED. TUN bind-mounts often fail at"
        echo "    runtime for unprivileged containers without a matching"
        echo "    lxc.idmap entry. Proceeding, but verify manually afterward."
    fi

    # One backup, taken before the first edit and never overwritten.
    if [[ ! -e "$conf.bak-tailscale-bulk" ]]; then
        cp -p "$conf" "$conf.bak-tailscale-bulk" ||
            echo "[!] Could not back up $conf to $conf.bak-tailscale-bulk"
    fi

    # The new lines go in front of the first snapshot header, or at the end
    # when the config has no snapshots.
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

    # tailscale can be installed but tailscaled not actually running
    # (seen on CTs where it was installed in an earlier pass and the
    # service never came up). Make sure it's running before trying to join.
    pct exec "$ct" -- sh -c 'systemctl enable --now tailscaled >/dev/null 2>&1' || true

    echo "[*] Joining tailnet (fresh enroll) as '$hostname'"

    # Capture combined output (still echoed below) so we can tell an auth-key
    # rejection apart from the racey tailscaled-startup failure. Return code 2
    # signals "auth key rejected — retrying/rebooting is pointless".
    local out
    # The key goes in on stdin, never in the pct/bash command line (which any
    # user on the host can read with ps). It is only an argument of the
    # `tailscale up` process inside the guest.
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

    # If a previous guest already proved the auth key is dead, don't bother
    # installing/rebooting this one just to hit the same rejection.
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
    # trc == 1 means already configured; carry on as today.

    if ! install_tailscale_lxc "$ct"; then
        echo "[X] Install failed"
        inc FAILED
        return
    fi

    if [[ $modified -eq 1 ]]; then
        echo "[*] Restarting CT $ct for TUN changes"
        # NOTE: `pct restart` does not exist — pct's subcommands are
        # reboot/stop/start/shutdown, not restart. Using the wrong one
        # here previously crashed the whole script under set -e and
        # silently skipped every container after the failure point.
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

    # Return 2 means the control server rejected the auth key. A reboot can
    # never fix that, and every remaining guest would fail identically, so
    # flag the key as dead and bail out of this guest without rebooting it.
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

    # First join attempt failed. This is the same symptom seen with
    # sonarr/radarr: tailscaled reports "not running", or shows a live pid
    # with no control socket. A full container reboot reliably clears it,
    # so retry once automatically before giving up.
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
    sleep 5   # give tailscaled a moment to fully start after boot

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

# ---------------------------------------------------------------------------
# VM helpers (require qemu-guest-agent already installed in the guest)
# ---------------------------------------------------------------------------

vm_agent_ready() {
    qm guest cmd "$1" ping >/dev/null 2>&1
}

# Polls until the guest agent responds again, up to timeout seconds.
# VMs take longer to boot than LXCs, so this defaults to a longer window.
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

# Runs a sh command inside the VM guest via the QEMU agent.
# Returns success/failure based on the guest's exit code. If print_output
# is "print", also echoes the guest's stdout (used for diagnostics).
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

    # Make sure tailscaled is actually running before trying to join —
    # same failure mode as LXCs where the service never came up after install.
    vm_guest_exec "$vmid" 'systemctl enable --now tailscaled >/dev/null 2>&1' || true

    echo "[*] Joining tailnet (fresh enroll) as '$hostname'"

    # Capture the guest's stdout so we can distinguish an auth-key rejection
    # (return 2, not fixable by a reboot) from the racey startup failure.
    # `2>&1` folds tailscaled's error into the guest's stdout (out-data),
    # which is the only stream vm_guest_exec surfaces — without it an auth-key
    # rejection message would be invisible to is_authkey_error below.
    local out
    # The key is passed on stdin (qm guest exec --pass-stdin), not in the qm
    # command line.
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

    # Don't reinstall/reboot a VM to chase an auth key already proven dead.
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

    # Return 2 == control server rejected the auth key: unfixable by reboot,
    # and fatal for every remaining guest. Flag it and stop without rebooting.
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

    # First join attempt failed — reboot the VM and retry once, same as
    # the LXC path. Requires waiting for the guest agent to come back up
    # before anything can be run inside the guest again.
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
    sleep 5   # give tailscaled a moment to fully start after boot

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

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

echo "[*] Scanning LXC containers on node '$NODE'..."
if ! lxc_list=$(pvesh get "/nodes/$NODE/lxc" --output-format json); then
    echo "[X] Could not list containers on node '$NODE'. Is PVE_NODE right? (see the pvesh error above)"
    exit 1
fi
# pvesh can exit 0 while printing something that is not a JSON array (a proxy
# error page, an empty body, an error object). The loops below parse the list
# inside a process substitution, where a jq failure does not trip `set -e`,
# so the scan would silently finish with 0 handled. Refuse to continue instead.
if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$lxc_list"; then
    echo "[X] Could not read the container list (unexpected pvesh output) on node '$NODE'"
    exit 1
fi
while IFS=$'\t' read -r CT STATUS NAME; do
    if [[ "$STATUS" != "running" ]]; then
        echo "[SKIP] CT $CT ($NAME) not running"
        inc SKIPPED
        continue
    fi
    # `|| true` here is deliberate: a bug or unexpected failure inside
    # process_lxc should never be allowed to kill the whole scan again
    # (a single bad container previously aborted the entire run under set -e).
    # </dev/null: nothing run for a guest may read the guest list this loop is
    # reading, or the scan would silently stop after the first guest.
    process_lxc "$CT" "$NAME" </dev/null || echo "[X] Unexpected failure processing CT $CT — continuing with next container"
done < <(jq -r '.[] | [.vmid, .status, .name] | @tsv' <<<"$lxc_list")

echo
echo "[*] Scanning VMs on node '$NODE'..."
if ! vm_list=$(pvesh get "/nodes/$NODE/qemu" --output-format json); then
    echo "[X] Could not list VMs on node '$NODE'. Is PVE_NODE right? (see the pvesh error above)"
    exit 1
fi
# Same guard as the container list above: a non-array answer must stop the run
# instead of letting the VM loop run zero times and print a clean summary.
if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$vm_list"; then
    echo "[X] Could not read the VM list (unexpected pvesh output) on node '$NODE'"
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
