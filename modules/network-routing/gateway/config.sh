# Parse root-only configuration as data, without sourcing it.
ge_fail() { printf 'campus-egress: %s\n' "$*" >&2; exit 2; }
ge_private() {
    [ -f "$1" ] && [ ! -L "$1" ] &&
        [ "$(ls -ldn "$1" | awk '{print $1 ":" $3}')" = '-rw-------:0' ]
}
ge_private_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] &&
        [ "$(ls -ldn "$1" | awk '{print $1 ":" $3}')" = 'drwx------:0' ]
}
# Normalize the high 64 bits for scope checks and kernel route comparisons.
ge_prefix6() {
    printf '%s\n' "$1" | awk '
        {
            n=split(tolower($0),half,"::")
            l=half[1]!=""?split(half[1],left,":"):0
            r=n==2 && half[2]!=""?split(half[2],right,":"):0
            zeros=8-l-r
            if(n>2 || (n==1 && zeros!=0) || (n==2 && zeros<=0))exit 1
            for(i=1;i<=8;i++){
                v=i<=l?left[i]:(i<=l+zeros?"0":right[i-l-zeros])
                if(v!~/^[0-9a-f]+$/ || length(v)>4)exit 1
                sub(/^0+/,"",v); a[i]=v==""?"0":v
            }
            if(a[1]!~/^[23][0-9a-f][0-9a-f][0-9a-f]$/)exit 1
            if(network && (a[5]!="0" || a[6]!="0" || a[7]!="0" || a[8]!="0"))exit 1
            for(i=5;i<=8;i++)a[i]="0"
            for(i=1;i<=8;i++){
                count=a[i]=="0"?count+1:0
                if(count>best){best=count; end=i}
            }
            for(i=1;i<=8;i++){
                if(i==end-best+1){printf "::"; i=end; continue}
                printf "%s%s", (i>1 && i!=end+1?":":""), a[i]
            }
            print "/64"
        }
        END{if(NR!=1)exit 1}' network="${2:-0}"
}
ge_contains6() {
    ge_scope=$(ge_prefix6 "$2") && [ "$1" = "$ge_scope" ]
}
ge_value() {
    case "$1" in
        ip4) printf '%s\n' "$2" | awk -F. 'NF==4 { for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || $i>255 || length($i)>3 || ($i ~ /^0/ && length($i)>1))exit 1; ok=1 } END{if(!ok || NR!=1)exit 1}';;
        cidr4) [ "${2%/*}" != "$2" ] && ge_value ip4 "${2%/*}" && printf '%s\n' "${2##*/}" | grep -Eq '^([1-9]|[12][0-9]|3[0-2])$';;
        ip6) printf '%s\n' "$2" | awk '
            function fields(part, octets,n,i) {
                if(part=="")return 0
                n=split(part,octets,":")
                for(i=1;i<=n;i++)if(octets[i]!~/^[a-fA-F0-9]+$/ || length(octets[i])>4)return -20
                return n
            }
            {n=split($0,parts,"::"); l=fields(parts[1]); r=n==2?fields(parts[2]):0
             if(l>=0 && r>=0 && ((n==1 && l==8)||(n==2 && l+r<8)))ok=1}
            END{if(NR!=1 || !ok)exit 1}';;
        cidr6) [ "${2%/*}" != "$2" ] && ge_value ip6 "${2%/*}" &&
               printf '%s\n' "${2##*/}" | grep -Eq '^([1-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$';;
        network6) [ "${2##*/}" = 64 ] && ge_prefix6 "${2%/*}" 1 >/dev/null;;
        ula) printf '%s\n' "$2" | grep -Eq '^fd[a-fA-F0-9]{2}(:[a-fA-F0-9]{1,4}){3}::$';;
        targets6) (set -f; set -- $2; [ "$#" -gt 0 ] || exit 1
                   for ge_target do
                       case "$ge_target" in [23]*/128) ge_value cidr6 "$ge_target" || exit 1;; *) exit 1;; esac
                   done);;
        mac) printf '%s\n' "$2" | grep -Eq '^([a-fA-F0-9]{2}:){5}[a-fA-F0-9]{2}$';;
        hash) printf '%s\n' "$2" | grep -Eq '^[a-f0-9]{64}$';;
        label) printf '%s\n' "$2" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]{0,95}$';;
        iface) printf '%s\n' "$2" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$';;
        number) printf '%s\n' "$2" | grep -Eq '^[1-9][0-9]{0,8}$';;
        role) [ "$2" = A4 ] || [ "$2" = Beijing ];;
        *) return 1;;
    esac
}
ge_load() {
    [ "$(id -u)" = 0 ] || ge_fail 'root is required'
    ge_name=$1; shift
    ge_dir=${CAMPUS_EGRESS_CONFIG_DIR:-/etc/campus-egress}
    ge_path=$ge_dir/$ge_name.conf
    ge_private_dir "$ge_dir" && ge_private "$ge_path" ||
        ge_fail "missing or unprotected configuration for $ge_name"
    ge_seen=' '
    while IFS= read -r ge_line || [ -n "$ge_line" ]; do
        case "$ge_line" in ''|\#*) continue;; *=*) ;; *) ge_fail 'expected key=value';; esac
        ge_key=${ge_line%%=*}
        ge_kind=''
        for ge_entry do
            if [ "${ge_entry%%:*}" = "$ge_key" ]; then ge_kind=${ge_entry#*:}; break; fi
        done
        [ -n "$ge_kind" ] || ge_fail "unknown key in $ge_name"
        case "$ge_seen" in *" $ge_key "*) ge_fail "duplicate key in $ge_name";; esac
        ge_value "$ge_kind" "${ge_line#*=}" || ge_fail "invalid $ge_key in $ge_name"
        ge_data=${ge_line#*=}
        case "$ge_kind" in
            mac) ge_data=$(printf '%s' "$ge_data" | tr 'A-F' 'a-f');;
            network6) ge_data=$(ge_prefix6 "${ge_data%/*}" 1);;
        esac
        export "$ge_key=$ge_data"
        ge_seen="$ge_seen$ge_key "
    done < "$ge_path"
    for ge_entry do
        case "$ge_seen" in *" ${ge_entry%%:*} "*) ;; *) ge_fail "missing ${ge_entry%%:*} in $ge_name";; esac
    done
}
ge_marker() {
    ge_private "$1" && [ "$(cat "$1")" = "$2" ] || ge_fail 'deployment marker mismatch'
}
ge_has_lan() {
    ip -4 addr show dev "$1" | awk -v cidr="$2" '$1=="inet" && $2==cidr{ok=1} END{exit !ok}'
}

ge_contains4() {
    ge_value cidr4 "$1" && ge_value ip4 "$2" || return 1
    awk -v network="${1%/*}" -v bits="${1##*/}" -v address="$2" '
        function number(value, octet,i,n) {
            split(value,octet,"."); n=0
            for(i=1;i<=4;i++)n=n*256+octet[i]
            return n
        }
        BEGIN {size=2^(32-bits); exit (int(number(network)/size)!=int(number(address)/size))}'
}
