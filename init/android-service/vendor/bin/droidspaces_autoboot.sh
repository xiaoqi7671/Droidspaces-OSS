#!/vendor/bin/sh

# Droidspaces Container Auto-Boot script
#
# Two callers, one file. Under the native init path it is a oneshot service
# triggered on sys.boot_completed=1 and on droidspacesd restart, running the
# /vendor/bin binary with the system's own tools. The Magisk module's
# service.sh sources it instead, with BUSYBOX_BINARY set, so its counters land
# in the module's boot summary. Strict POSIX sh, no bashisms.
#
# Copyright (C) 2026 ravindu644 <droidcasts@protonmail.com>
# SPDX-License-Identifier: GPL-3.0-or-later

DROIDSPACE_DIR=/data/local/Droidspaces
LOGS_DIR=${DROIDSPACE_DIR}/Logs
LOGS_FILE=${LOGS_DIR}/boot-module.log
CONTAINERS_DIR=${DROIDSPACE_DIR}/Containers
# service.sh sets the binary, the busybox prefix and log() before sourcing
# this; under init none of them is set. BUSYBOX_BINARY is the one marker: a
# PATH probe for log would find toybox's /system/bin/log instead.
: "${DROIDSPACE_BINARY:=/vendor/bin/droidspaces}"
BB=${BUSYBOX_BINARY:-}

mkdir -p "${LOGS_DIR}" 2>/dev/null
exec >> "${LOGS_FILE}" 2>&1

[ -n "${BUSYBOX_BINARY:-}" ] || log() {
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$(date +%s)")
    echo "[${timestamp}] [autoboot] $*"
}

strip_colors() {
    $BB sed "s/$($BB printf '\033')\[[0-9;]*[mK]//g"
}

# One function, so a missing binary can return early whether this file runs on
# its own or is sourced. The counters are globals for service.sh's summary.
autoboot() {
log "Droidspaces autoboot started"
AUTOBOOT_CONF="${DROIDSPACE_DIR}/autoboot.conf"
SETTLE_MARKER="${DROIDSPACE_DIR}/.autoboot_settled"

if [ ! -x "${DROIDSPACE_BINARY}" ]; then
    log "ERROR: Binary not found or not executable at ${DROIDSPACE_BINARY}, aborting"
    return 1
fi

# Scan and boot containers in priority order
#
# Containers boot from the smallest run_at_boot_priority to the largest; missing
# or invalid priorities sort last (best-effort), then alphabetically. A gateway
# client boots whether or not its gateway is up: the gateway wires every client
# it finds when it comes up itself. A single failure never blocks the rest.
TAB=$($BB printf '\t')
BOOT_TABLE="${DROIDSPACE_DIR}/.autoboot_table"
SORTED_FILE="${DROIDSPACE_DIR}/.autoboot_sorted"
: > "${BOOT_TABLE}"

# Read a single key=value from a config file
get_cfg_val() {
    $BB grep "^$1=" "$2" 2>/dev/null | $BB head -1 | $BB sed 's/^[^=]*=//' | $BB tr -d '\r\n'
}

# Read a non-negative integer from autoboot.conf, or return the default.
get_int_val() {
    local val
    val=$(get_cfg_val "$1" "${AUTOBOOT_CONF}")
    case "${val}" in
        ''|*[!0-9]*) printf '%s' "$2" ;;
        *) printf '%s' "${val}" ;;
    esac
}

mount_fingerprint() {
    $BB cksum /proc/1/mountinfo 2>/dev/null | $BB cut -d' ' -f1-2
}

# Wait until Android's init mount table stops changing after boot_completed.
# Starting containers earlier lets systemd's shared mounts take global peer
# group IDs while Android's late storage mounts are still being created, which
# leaves gaps in the app-visible master IDs. Waiting here avoids that without
# changing container mount propagation.
wait_for_system_settle() {
    local boot_delay settle_seconds settle_timeout boot_id last now stable start cur
    boot_delay=$(get_int_val boot_delay 15)
    settle_seconds=$(get_int_val mount_settle_seconds 10)
    settle_timeout=$(get_int_val mount_settle_timeout 120)
    boot_id=$($BB cat /proc/sys/kernel/random/boot_id 2>/dev/null)

    # A daemon restart later in the same boot does not need the boot-time wait.
    if [ -n "${boot_id}" ] && [ "$($BB cat "${SETTLE_MARKER}" 2>/dev/null)" = "${boot_id}" ]; then
        log "Mount table already settled for this boot"
        return 0
    fi

    if [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; then
        log "Waiting for sys.boot_completed=1..."
        while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; do
            sleep 1
        done
    fi

    if [ "${boot_delay}" -gt 0 ]; then
        log "Waiting ${boot_delay}s for Android system services..."
        sleep "${boot_delay}"
    fi

    if [ "${settle_seconds}" -gt 0 ]; then
        log "Waiting for /proc/1/mountinfo to settle (quiet ${settle_seconds}s, timeout ${settle_timeout}s)..."
        start=$(date +%s)
        last=$(mount_fingerprint)
        stable=0
        while :; do
            sleep 1
            cur=$(mount_fingerprint)
            now=$(date +%s)
            if [ "${cur}" != "${last}" ]; then
                last="${cur}"
                stable=0
            else
                stable=$((stable + 1))
            fi
            if [ "${stable}" -ge "${settle_seconds}" ]; then
                log "Mount table settled after $((now - start))s"
                break
            fi
            if [ $((now - start)) -ge "${settle_timeout}" ]; then
                log "WARN: mount table still changing after ${settle_timeout}s, continuing"
                break
            fi
        done
    fi

    if [ -n "${boot_id}" ]; then
        $BB printf '%s\n' "${boot_id}" > "${SETTLE_MARKER}" 2>/dev/null || true
    fi
}

wait_for_system_settle

log "Scanning for containers with run_at_boot=1..."
success=0
failed=0

# Start one container; returns 0 if it ends up with a live PID
boot_container() {
    "${DROIDSPACE_BINARY}" --config "$1" start 2>&1 | strip_colors
    bpid=$("${DROIDSPACE_BINARY}" --config "$1" pid 2>/dev/null)
    [ "${bpid}" != "NONE" ] && [ -n "${bpid}" ]
}

# Build the boot table: PRIORITY \t NAME \t CFG
for cfg in $($BB find "${CONTAINERS_DIR}" -name "container.config" 2>/dev/null); do
    [ -f "${cfg}" ] || continue
    [ "$(get_cfg_val run_at_boot "${cfg}")" = "1" ] || continue

    name=$(get_cfg_val name "${cfg}")
    [ -n "${name}" ] || name=$($BB basename "$($BB dirname "${cfg}")")

    prio=$(get_cfg_val run_at_boot_priority "${cfg}")
    case "${prio}" in
        ''|*[!0-9]*) prio=99999999 ;;
    esac

    $BB printf '%s\t%s\t%s\n' "${prio}" "${name}" "${cfg}" >> "${BOOT_TABLE}"
done

# Smallest priority first, then name. Gaps/holes and large sentinels sort cleanly.
$BB sort -t"${TAB}" -k1,1n -k2,2 "${BOOT_TABLE}" > "${SORTED_FILE}"

# Reading from a file (not a pipe) keeps the loop in this shell so the counters
# survive each iteration.
while IFS="${TAB}" read -r prio name cfg; do
    [ -n "${cfg}" ] || continue

    log "Starting container: ${name}"
    if boot_container "${cfg}"; then
        PID=$("${DROIDSPACE_BINARY}" --config "${cfg}" pid 2>/dev/null)
        log "SUCCESS: ${name} (PID: ${PID})"
        success=$((success + 1))
    else
        log "FAILED: ${name}"
        failed=$((failed + 1))
    fi
done < "${SORTED_FILE}"

$BB rm -f "${BOOT_TABLE}" "${SORTED_FILE}" 2>/dev/null

log "Autoboot complete: ${success} started | ${failed} failed"
}

autoboot
