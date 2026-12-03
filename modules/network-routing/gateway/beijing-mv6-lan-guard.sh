#!/bin/sh
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
ge_helper=${CAMPUS_EGRESS_LIB_DIR:-/usr/libexec/campus-egress}/config.sh
if [ ! -r "$ge_helper" ]; then printf '%s\n' 'campus-egress: config helper missing' >&2; exit 2; fi
. "$ge_helper"
ge_load beijing-mv6-lan-guard.sh marker:label

mode=${1:-status}
ge_marker /etc/owner-root/installed "$marker"

# Campus mv6 can arrive through either the redirect or the login portal.
# The router and its NAS keeper send their requests through OUTPUT.
for portal in 202.204.48.82 202.204.48.66; do
    set -- -i br-lan -d "$portal/32" -p tcp --dport 80 \
        -m comment --comment OWNER_MV6_LAN_GUARD -j REJECT --reject-with tcp-reset

    case "$mode" in
        check)
            printf '*filter\n-I FORWARD 1 %s\nCOMMIT\n' "$*" |
                iptables-restore --test --noflush -w 5
            ;;
        apply)
            if ! iptables -w 5 -C FORWARD "$@" 2>/dev/null; then
                iptables -w 5 -I FORWARD 1 "$@"
            fi
            iptables -w 5 -C FORWARD "$@"
            ;;
        remove)
            while iptables -w 5 -C FORWARD "$@" 2>/dev/null; do
                iptables -w 5 -D FORWARD "$@"
            done
            ;;
        status)
            iptables -w 5 -C FORWARD "$@"
            ;;
        *) echo 'usage: beijing-mv6-lan-guard.sh check|apply|remove|status' >&2; exit 2 ;;
    esac
done

if [ "$mode" = status ]; then
    iptables -w 5 -L FORWARD -nvx --line-numbers | grep -F OWNER_MV6_LAN_GUARD
fi
