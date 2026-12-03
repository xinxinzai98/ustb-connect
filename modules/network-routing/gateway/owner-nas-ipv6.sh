#!/bin/sh
# Candidate only: add one separately tagged NAS IPv6 default; no authentication.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
ge_helper=${CAMPUS_EGRESS_LIB_DIR:-/usr/libexec/campus-egress}/config.sh
if [ ! -r "$ge_helper" ]; then printf '%s\n' 'campus-egress: config helper missing' >&2; exit 2; fi
. "$ge_helper"
ge_load owner-nas-ipv6.sh iface:iface next:ip6 source:ip6 device:label mac:mac alternate_mac:mac physical_iface:iface echo_ip:ip6
pidfile=/var/run/owner-nas-ipv6.pid

identity() {
    test "$(id -u)" = 0 &&
    test "$(hostname)" = "$device" &&
    case "$(cat /sys/class/net/$iface/address)" in
        "$mac") return 0 ;;
        "$alternate_mac")
            test "$(cat /sys/class/net/"$physical_iface"/address)" = "$alternate_mac" ;;
        *) return 1 ;;
    esac
}

apply() {
    identity || return 1
    ip -o -6 addr show dev "$iface" | grep -Fq " $source/64 " || return 1
    if ip -6 route show default proto 186 | grep -Fq "via $next dev $iface"; then return; fi
    # This additional route is preferred over the observed old metric 1024.
    # Do not replace any route or alter IPv4, addresses, DNS, or DSM settings.
    ip -6 route add default via "$next" dev "$iface" proto 186 metric 1000
}

remove() {
    identity || return 1
    ip -6 route del default via "$next" dev "$iface" proto 186 metric 1000 2>/dev/null || true
}

case "${1:-status}" in
    start)
        identity
        if [ -s "$pidfile" ]; then
            old=$(cat "$pidfile")
            case "$old" in ''|*[!0-9]*) exit 2;; esac
            if [ -r "/proc/$old/cmdline" ] && tr '\000' ' ' <"/proc/$old/cmdline" | grep -Fq "$0 run"; then exit 0; fi
        fi
        "$0" run </dev/null >/dev/null 2>&1 &
        echo "$!" >"$pidfile"
        ;;
    run)
        identity
        trap 'remove; exit 0' TERM INT HUP
        while :; do
            apply || logger -t owner-nas-ipv6 'Owned IPv6 not ready; existing configuration retained'
            sleep 30 & wait "$!" || true
        done
        ;;
    stop)
        identity
        if [ -s "$pidfile" ]; then
            old=$(cat "$pidfile")
            case "$old" in ''|*[!0-9]*) exit 2;; esac
            if [ -r "/proc/$old/cmdline" ] && tr '\000' ' ' <"/proc/$old/cmdline" | grep -Fq "$0 run"; then kill "$old"; fi
            rm "$pidfile"
        fi
        remove
        ;;
    apply) apply;;
    status) identity; ip -6 route show default; ip -6 route get "$echo_ip" from "$source";;
    *) echo 'usage: owner-nas-ipv6.sh start|stop|apply|status' >&2; exit 2;;
esac
