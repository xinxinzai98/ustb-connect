#!/bin/sh
# Candidate boot wrapper; not deployed or enabled by the route-only approval.
set -eu
ge_helper=${CAMPUS_EGRESS_LIB_DIR:-/usr/libexec/campus-egress}/config.sh
if [ ! -r "$ge_helper" ]; then printf '%s\n' 'campus-egress: config helper missing' >&2; exit 2; fi
. "$ge_helper"
ge_load owner-nas6-link.sh device:label
program=/usr/local/lib/owner-nas6-link/owner_nas6_link.py
pidfile=/var/run/owner-nas6-link.pid
test "$(id -u)" = 0
test "$(hostname)" = "$device"
case "${1:-status}" in
    start)
        if [ -s "$pidfile" ]; then
            p=$(cat "$pidfile")
            case "$p" in ''|*[!0-9]*) exit 2;; esac
            if [ -r /proc/$p/cmdline ] && tr '\000' ' ' </proc/$p/cmdline | grep -Fq "$program run"; then exit 0; fi
        fi
        python3 "$program" check
        python3 -u "$program" run </dev/null >/dev/null 2>&1 &
        echo "$!" >"$pidfile"
        ;;
    stop)
        if [ -s "$pidfile" ]; then
            p=$(cat "$pidfile")
            case "$p" in ''|*[!0-9]*) exit 2;; esac
            if [ -r /proc/$p/cmdline ] && tr '\000' ' ' </proc/$p/cmdline | grep -Fq "$program run"; then kill "$p"; fi
            rm "$pidfile"
        fi
        ;;
    status) python3 "$program" probe-only;;
    *) echo 'usage: owner-nas6-link.sh start|stop|status' >&2; exit 2;;
esac
