#!/bin/sh
set -eu
ge_helper=${CAMPUS_EGRESS_LIB_DIR:-/usr/libexec/campus-egress}/config.sh
[ -r "$ge_helper" ] || { echo 'campus-egress: config helper missing' >&2; exit 2; }
. "$ge_helper"
ge_load rollback-to-runtime lan_cidr:cidr4 next_hop:ip4 target_a:cidr4 target_b:cidr4 reject_a:ip6 reject_b:ip6 probe_a:ip4 probe_b:ip4
exec 8>/var/lock/a4-campus-control.lock
flock -w 10 8
ge_private /etc/a4-campus-egress/targets.json || ge_fail 'missing or unprotected target catalog'
test "${target_a##*/}" = 32 && test "${target_b##*/}" = 32 && test "$target_a" != "$target_b" || ge_fail 'rollback requires two distinct IPv4 host routes'
if ! jq -e '.version == 1 and (.sites | type == "array") and .relay_source == null and (.campus_dns // false) == false' /etc/a4-campus-egress/targets.json >/dev/null; then
    echo 'First restore the approved legacy target catalog with no relay source or campus DNS correction and apply it.' >&2
    exit 3
fi
read -r installed_hash < /etc/a4-campus-egress/backup/firewall-installed.sha256
ge_value hash "$installed_hash" || ge_fail 'invalid installed firewall digest'
test -f /etc/a4-campus-egress/backup/firewall.user || ge_fail 'missing saved firewall'
rollback_dir=$(mktemp -d /tmp/a4-campus-rollback.XXXXXX)
trap 'rm -rf "$rollback_dir"' EXIT
cp -p /etc/firewall.user "$rollback_dir/firewall.user"
firewall_next=$(mktemp /etc/firewall.user.a4-restore.XXXXXX)
was_enabled=0
/etc/init.d/a4-campus-egress enabled && was_enabled=1
was_disabled=0
[ ! -e /etc/a4-campus-egress/disabled ] || was_disabled=1
was_stopped=0
[ ! -e /var/run/a4-campus-egress.stopped ] || was_stopped=1
restore_legacy=0
rollback_failed() {
 code=$?
 trap - EXIT
 set +e
 if [ "$restore_legacy" = 1 ]; then cleanup_failed_start; fi
 if ! cp -p "$rollback_dir/firewall.user" "$firewall_next" ||
    ! mv "$firewall_next" /etc/firewall.user; then
     printf 'Could not restore previous firewall; backup retained in %s\n' "$rollback_dir" >&2
     rm -f "$firewall_next"
     exit "$code"
 fi
 if [ "$was_disabled" = 0 ]; then rm -f /etc/a4-campus-egress/disabled; fi
 if [ "$was_enabled" = 1 ]; then /etc/init.d/a4-campus-egress enable; fi
 if [ "$was_stopped" = 0 ]; then
     if [ "$was_disabled" = 0 ]; then
         /etc/init.d/a4-campus-egress start || echo 'Could not restart previous A4 service' >&2
     else
         rm -f /var/run/a4-campus-egress.stopped
     fi
 fi
 rm -rf "$rollback_dir"
 exit "$code"
}
trap rollback_failed EXIT
trap 'exit 1' HUP INT TERM
touch /etc/a4-campus-egress/disabled
/etc/init.d/a4-campus-egress disable
/etc/init.d/a4-campus-egress stop
if [ "$(sha256sum /etc/firewall.user | cut -d ' ' -f 1)" = "$installed_hash" ]; then
    cp -p /etc/a4-campus-egress/backup/firewall.user "$firewall_next"
else
    sed '/^# BEGIN A4_CAMPUS_EGRESS managed 20261021$/,/^# END A4_CAMPUS_EGRESS$/d' /etc/firewall.user >"$firewall_next"
    chmod 755 "$firewall_next"
fi
mv "$firewall_next" /etc/firewall.user
set -eu
test -z "$(ip -4 rule show | sed -n '/^90:/p; /^91:/p')"
test -z "$(ip -4 route show table 10421)"
if ip6tables -S AM_IP_TRIAL >/dev/null 2>&1; then exit 1; fi
cleanup_failed_start() {
 ip6tables -D FORWARD -i br-lan -j AM_IP_TRIAL 2>/dev/null || true
 ip6tables -F AM_IP_TRIAL 2>/dev/null || true
 ip6tables -X AM_IP_TRIAL 2>/dev/null || true
 ip -4 rule del priority 90 from "$lan_cidr" to "$target_a" lookup 10421 2>/dev/null || true
 ip -4 rule del priority 91 from "$lan_cidr" to "$target_b" lookup 10421 2>/dev/null || true
 ip -4 route del table 10421 "$target_a" via "$next_hop" dev br-lan 2>/dev/null || true
 ip -4 route del table 10421 "$target_b" via "$next_hop" dev br-lan 2>/dev/null || true
}
restore_legacy=1
ip -4 route add table 10421 "$target_a" via "$next_hop" dev br-lan
ip -4 route add table 10421 "$target_b" via "$next_hop" dev br-lan
ip -4 rule add priority 90 from "$lan_cidr" to "$target_a" lookup 10421
ip -4 rule add priority 91 from "$lan_cidr" to "$target_b" lookup 10421
ip6tables -N AM_IP_TRIAL
ip6tables -A AM_IP_TRIAL -d "$reject_a/128" -j REJECT --reject-with icmp6-adm-prohibited
ip6tables -A AM_IP_TRIAL -d "$reject_b/128" -j REJECT --reject-with icmp6-adm-prohibited
ip6tables -I FORWARD 1 -i br-lan -j AM_IP_TRIAL
ip -4 route get "${target_a%/*}" from "$probe_a" iif br-lan | grep -F "via $next_hop dev br-lan"
ip -4 route get "${target_b%/*}" from "$probe_a" iif br-lan | grep -F "via $next_hop dev br-lan"
ip -4 route get "${target_a%/*}" from "$probe_b" iif br-lan | grep -F "via $next_hop dev br-lan"
ip -4 route get 223.5.5.5 from "$probe_a" iif br-lan
ip6tables -S AM_IP_TRIAL
trap - EXIT HUP INT TERM
rm -rf "$rollback_dir"
rm -f /etc/hotplug.d/iface/99-a4-campus-egress /etc/init.d/a4-campus-egress /usr/sbin/a4-campus-egress
sync
echo 'Restored pre-persistence all-LAN runtime rules; PGY cloud rules retained; backups remain in /etc/a4-campus-egress/backup.'
