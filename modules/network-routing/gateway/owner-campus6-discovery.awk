# Inputs: physical ports, bridge FDB, DHCP leases, LAN IPv6 neighbors,
# LAN routes, previous registry, initial devices, persistent excluded MACs.
# Pure inventory reconciliation; never sends packets or authentication requests.
function mac_ok(m, a,i,n) {
    n=split(m,a,":"); if(n!=6 || substr(a[1],2,1)!~/[02468ace]/)return 0
    for(i=1;i<=6;i++)if(a[i]!~/^[0-9a-f][0-9a-f]$/)return 0
    return 1
}
function protected(m,a) {
    return ((m in deny) && deny[m]) || a==own || a==denied_ip || a==denied_alias
}
function prefix64(value, half,left,right,n,l,r,zeros,i,v,result) {
    n=split(value,half,"::")
    l=half[1]!=""?split(half[1],left,":"):0
    r=n==2 && half[2]!=""?split(half[2],right,":"):0
    zeros=8-l-r
    if(n>2 || (n==1 && zeros!=0) || (n==2 && zeros<=0))return ""
    for(i=1;i<=8;i++){
        v=i<=l?left[i]:(i<=l+zeros?"0":right[i-l-zeros])
        if(v!~/^[0-9a-f]+$/ || length(v)>4)return ""
        if(i<=4){sub(/^0+/,"",v); result=result ":" (v==""?"0":v)}
    }
    return result
}
function valid_ip(a) {return scope64!="" && prefix64(a)==scope64}
function record(k,n,m,a,s,f,l,c) {
    names[k]=n; macs[k]=m; ips[k]=a; slots[k]=s; firsts[k]=f; lasts[k]=l; counts[k]=c
}
BEGIN {scope64=scope!=""?prefix64(scope ~ /::/ ? scope : scope "::"):""; if(mac_ok(denied_mac))deny[denied_mac]=1; max_slots=16; grace=1800}
FILENAME==ARGV[1] {if($1~/^[0-9]+$/ && $2~/^(eth0\.1|ra[0-9]+|rax[0-9]+)$/)ports[$1]=1; next}
FILENAME==ARGV[2] {
    m=tolower($2)
    if($3=="yes")localmac[m]=1
    if(ports[$1] && $3=="no" && $4+0<=300 && mac_ok(m))fdb[m]=1
    next
}
FILENAME==ARGV[3] {if((tolower($4)==denied_name || index(tolower($4),denied_name "-")==1 || index(tolower($4),denied_name "_")==1) && mac_ok(tolower($2)))deny[tolower($2)]=1; next}
FILENAME==ARGV[4] {
    a=tolower($1); m=tolower($3); st=$4
    if($2!="lladdr" || !mac_ok(m) || st!~/^(REACHABLE|STALE|DELAY|PROBE|PERMANENT)$/)next
    if(a~/^fe80:/)ll[m]=1
    if(!valid_ip(a))next
    if((a in owner) && owner[a]!=m)conflict[a]=1
    owner[a]=m; neighbor_state[a]=st
    next
}
FILENAME==ARGV[5] {a=tolower($1); sub(/\/128$/,"",a); if(valid_ip(a))route[a]=1; next}
FILENAME==ARGV[6] {
    if(!NF || $1~/^#/)next
    if(NF!=7 || !mac_ok($2) || !valid_ip($3) || $4!~/^-?[0-9]+$/ || $5!~/^[0-9]+$/ || $6!~/^[0-9]+$/ || $7!~/^[0-9]+$/ || $4 < -1 || $4>=max_slots){bad=1;next}
    k=$2 SUBSEP $3
    if(k in names){bad=1;next}
    if($4>=0 && (usedslot[$4]++ || usedname[$1]++)){bad=1;next}
    record(k,$1,$2,$3,$4,$5,$6,$7); registry_count++
    next
}
FILENAME==ARGV[7] {
    if(!NF || $1~/^#/)next
    if(NF==4 && mac_ok($2) && valid_ip($3) && $4~/^[0-9]+$/ && $4<max_slots){
        k=$2 SUBSEP $3; seedname[k]=$1; seedmac[k]=$2; seedip[k]=$3; seedslot[k]=$4
    }
    next
}
FILENAME==ARGV[8] {if(mac_ok(tolower($1)))deny[tolower($1)]=1;next}
FILENAME==ARGV[9] {if(mac_ok($1) && valid_ip($2))fresh[$1 SUBSEP $2]=1;next}
END {
    if(bad){print "InvalidDiscoveryRegistry" > "/dev/stderr";exit 2}
    for(a in owner){
        m=owner[a]
        if(protected(m,a)){excluded++;continue}
        if(conflict[a] || localmac[m] || !fdb[m] || !ll[m] || !route[a])continue
        if(mode=="candidates"){print m,a;continue}
        if(neighbor_state[a]!~/^(REACHABLE|PERMANENT)$/ && !fresh[m SUBSEP a])continue
        k=m SUBSEP a; eligible[k]=1; currentmac[k]=m; currentip[k]=a; observed++
    }
    if(mode=="candidates")exit
    # Bootstrap the existing NAS entry without interrupting its verified service.
    if(!registry_count)for(k in seedname)if(!protected(seedmac[k],seedip[k]))
        record(k,seedname[k],seedmac[k],seedip[k],seedslot[k],now-60,now,2)
    for(k in names){
        if(protected(macs[k],ips[k]) || now-lasts[k]>grace){
            delete names[k]; delete slots[k]; retired++;continue
        }
        if(now<lasts[k]){firsts[k]=now;lasts[k]=now;counts[k]=0}
    }
    for(k in eligible){
        if(!(k in names))record(k,"-",currentmac[k],currentip[k],-1,now,now,1)
        else {
            if(slots[k]<0 && now-lasts[k]>300){firsts[k]=now;counts[k]=0}
            if(now>lasts[k] && counts[k]<2)counts[k]++
            lasts[k]=now
        }
    }
    # Bounded insertion sort keeps slot allocation reproducible across awk versions.
    n=0
    for(k in names){keys[++n]=k;if(slots[k]>=0)busy[slots[k]]=1}
    for(i=2;i<=n;i++){k=keys[i];j=i-1;while(j>=1 && keys[j]>k){keys[j+1]=keys[j];j--}keys[j+1]=k}
    printf "" > registry_out;printf "" > devices_out;printf "" > active_out;printf "" > exclusions_out
    for(m in deny)if(deny[m])print m > exclusions_out
    for(i=1;i<=n;i++){
        k=keys[i]
        if(eligible[k])print macs[k],ips[k] > active_out
        mature=counts[k]>=2 && now-firsts[k]>=30
        if(slots[k]<0 && mature){
            s=0;while(s<max_slots && busy[s])s++
            if(s<max_slots){
                slots[k]=s;busy[s]=1;m=macs[k];gsub(/:/,"",m);names[k]="D" m "_" s
            } else capacity++
        }
        print names[k],macs[k],ips[k],slots[k],firsts[k],lasts[k],counts[k] > registry_out
        if(slots[k]>=0){by_slot[slots[k]]=k;registered++}else pending++
    }
    for(s=0;s<max_slots;s++)if(s in by_slot){k=by_slot[s];print names[k],macs[k],ips[k],s > devices_out}
    printf "{\"at\":%d,\"confirmed_addresses\":%d,\"managed_addresses\":%d,\"pending_addresses\":%d,\"excluded_protected_addresses\":%d,\"capacity_deferred\":%d,\"retired_addresses\":%d}\n",now,observed,registered,pending,excluded,capacity,retired
}
