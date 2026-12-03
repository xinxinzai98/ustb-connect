#requires -Version 5.1
# Only the installed SYSTEM backend calls this helper. Input is JSON, never script text.
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
[Console]::OutputEncoding=New-Object Text.UTF8Encoding($false)
[Console]::InputEncoding=New-Object Text.UTF8Encoding($false)

function Global6([string]$ip){
    $parsed=$null
    return [Net.IPAddress]::TryParse($ip,[ref]$parsed) -and $parsed.AddressFamily -eq 'InterNetworkV6' -and $ip -notmatch '%' -and $ip -match '^[23][0-9a-fA-F]{3}:'
}
function Adapter([string]$guid){
    if($guid){
        $id=[Guid]::Parse($guid)
        $list=@(Get-NetAdapter -IncludeHidden | Where-Object {[Guid]$_.InterfaceGuid -eq $id})
    }else{
        $route=@(Find-NetRoute -RemoteIPAddress '202.204.48.66')
        $index=($route | Where-Object {$_.IPAddress} | Select-Object -First 1).InterfaceIndex
        $list=@(Get-NetAdapter -IncludeHidden | Where-Object {$_.ifIndex -eq $index})
    }
    if($list.Count -ne 1 -or !$list[0].HardwareInterface){throw 'NetworkChanged'}
    return $list[0]
}
function BestRoute([string]$remote){
    $items=@(Find-NetRoute -RemoteIPAddress $remote)
    $ip=@($items | Where-Object {$_.IPAddress})
    $route=@($items | Where-Object {$_.DestinationPrefix})
    if($ip.Count -ne 1 -or $route.Count -ne 1){throw 'NetworkChanged'}
    return @{interfaceIndex=[int]$ip[0].InterfaceIndex;source=[string]$ip[0].IPAddress;prefixLength=[int]$ip[0].PrefixLength;nextHop=[string]$route[0].NextHop}
}
function Addresses([int]$index,[string]$store){
    try{return @(Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv6 -PolicyStore $store -ErrorAction Stop)}
    catch{if($_.CategoryInfo.Category -ne 'ObjectNotFound'){throw};return @()}
}
function DefaultRoutes([int]$index,[string]$store){
    try{return @(Get-NetRoute -InterfaceIndex $index -AddressFamily IPv6 -DestinationPrefix '::/0' -PolicyStore $store -ErrorAction Stop)}
    catch{if($_.CategoryInfo.Category -ne 'ObjectNotFound'){throw};return @()}
}
function StableUnicast($u){
    # IsTransient means a cluster address, not an RFC4941 temporary address.
    return !$u.IsTransient -and ($u.SuffixOrigin -in @('Manual','LinkLayerAddress') -or ($u.SuffixOrigin -eq 'Random' -and $u.IsDnsEligible))
}
function UnicastFlags([string]$guid){
    $found=@([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object {[Guid]$_.Id -eq [Guid]$guid})
    if($found.Count -ne 1){throw 'NetworkChanged'}
    $flags=@{}
    foreach($u in $found[0].GetIPProperties().UnicastAddresses){$flags[$u.Address.ToString()]=(StableUnicast $u)}
    return $flags
}
function Context([string]$guid){
    if(!(Global6 $script:echoIpv6)){throw 'InputInvalid'}
    $a=Adapter $guid
    $four=BestRoute '202.204.48.66';$six=BestRoute $script:echoIpv6
    if([string]$a.Status -ne 'Up' -or $four.interfaceIndex -ne $a.ifIndex -or $six.interfaceIndex -ne $a.ifIndex){throw 'NetworkChanged'}
    $flags=UnicastFlags ([string]$a.InterfaceGuid)
    $addresses=@(Addresses $a.ifIndex 'ActiveStore' | ForEach-Object {
        $ip=[string]$_.IPAddress;$key=([Net.IPAddress]::Parse($ip)).ToString()
        @{ip=$ip;prefixLength=[int]$_.PrefixLength;preferred=([string]$_.AddressState -eq 'Preferred');skip=[bool]$_.SkipAsSource;
          stable=((Global6 $ip) -and $flags.ContainsKey($key) -and $flags[$key] -and $_.PrefixLength -le 64 -and [string]$_.SuffixOrigin -ne 'Dhcp');
          prefixOrigin=[string]$_.PrefixOrigin;suffixOrigin=[string]$_.SuffixOrigin}
    })
    return @{adapter=@{index=[int]$a.ifIndex;guid=([Guid]$a.InterfaceGuid).ToString();alias=[string]$a.Name;hardware=[bool]$a.HardwareInterface;up=([string]$a.Status -eq 'Up')};route4=$four;route6=$six;addresses=$addresses}
}
function ReceiptPath([string]$file){
    $expected=Join-Path (Join-Path (Join-Path $env:ProgramData 'BKQL Connect') 'mv6') 'original-network.json'
    if([IO.Path]::GetFullPath($file) -ine [IO.Path]::GetFullPath($expected)){throw 'ReceiptPathInvalid'}
    $walk=$file
    while($walk){
        if((Test-Path -LiteralPath $walk) -and ((Get-Item -LiteralPath $walk -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'ReceiptPathInvalid'}
        $parent=Split-Path -Parent $walk;if($parent -eq $walk){break};$walk=$parent
    }
    return $expected
}
function SaveReceipt([string]$file,$value){
    $tmp=$file+'.new'
    if((Test-Path -LiteralPath $tmp) -and ((Get-Item -LiteralPath $tmp -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'ReceiptPathInvalid'}
    $bytes=(New-Object Text.UTF8Encoding($false)).GetBytes(($value | ConvertTo-Json -Depth 12))
    $stream=New-Object IO.FileStream($tmp,[IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try{$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    if(Test-Path -LiteralPath $file){[IO.File]::Replace($tmp,$file,[NullString]::Value)}else{[IO.File]::Move($tmp,$file)}
}
function ReadReceipt([string]$file){
    if(!(Test-Path -LiteralPath $file) -or (Get-Item -LiteralPath $file).Length -gt 65536){throw 'ReceiptInvalid'}
    return [IO.File]::ReadAllText($file) | ConvertFrom-Json
}
function RestoreNetwork([string]$guid,[string]$file){
    $a=Adapter $guid;$r=ReadReceipt $file
    if(!$r.active -or [Guid]$r.guid -ne [Guid]$a.InterfaceGuid -or !(Global6 $r.address)){throw 'ReceiptInvalid'}
    # Remove only this transaction's manual address/route, including persistent entries.
    foreach($store in @('PersistentStore','ActiveStore')){
        $owned=@(Addresses $a.ifIndex $store | Where-Object {$_.IPAddress -eq $r.address})
        foreach($ip in $owned){
            if([string]$ip.PrefixOrigin -eq 'Manual'){
                if($ip.PrefixLength -ne $r.prefixLength){throw 'ManualReviewRequired'}
                Remove-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -IPAddress $r.address -PolicyStore $store -Confirm:$false | Out-Null
            }
        }
        $routes=@(DefaultRoutes $a.ifIndex $store | Where-Object {$_.NextHop -eq $r.gateway -and [string]$_.Protocol -eq 'NetMgmt'})
        foreach($route in $routes){
            if($route.RouteMetric -ne $r.metric){throw 'ManualReviewRequired'}
            Remove-NetRoute -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -DestinationPrefix '::/0' -NextHop $r.gateway -RouteMetric $r.metric -Protocol NetMgmt -PolicyStore $store -Confirm:$false | Out-Null
        }
    }
    foreach($ip in @($r.addresses)){
        if($ip.ip -eq $r.address){continue}
        $current=@(Addresses $a.ifIndex 'ActiveStore' | Where-Object {$_.IPAddress -eq $ip.ip -and [string]$_.PrefixOrigin -eq 'RouterAdvertisement'})
        if($current.Count){Set-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -IPAddress $ip.ip -PolicyStore ActiveStore -SkipAsSource ([bool]$ip.skip) | Out-Null}
    }
    Set-NetIPInterface -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -Dhcp $r.dhcp -RouterDiscovery $r.routerDiscovery | Out-Null
    # Preserve a pre-existing active-only route on the same IPv4 path; never make it persistent.
    if(@($r.originalRoutes | Where-Object {$_.protocol -eq 'NetMgmt'}).Count){
        $four=BestRoute '202.204.48.66'
        if($four.interfaceIndex -eq $a.ifIndex -and $four.source -eq $r.source4 -and $four.nextHop -eq $r.gateway4){
            foreach($route in @($r.originalRoutes | Where-Object {$_.protocol -eq 'NetMgmt'})){
                $exists=@(DefaultRoutes $a.ifIndex 'ActiveStore' | Where-Object {$_.NextHop -eq $route.nextHop})
                if(!$exists.Count){New-NetRoute -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -DestinationPrefix '::/0' -NextHop $route.nextHop -RouteMetric $route.metric -PolicyStore ActiveStore -ValidLifetime ([TimeSpan]::FromTicks([long]$route.validTicks)) -PreferredLifetime ([TimeSpan]::FromTicks([long]$route.preferredTicks)) | Out-Null}
            }
        }
    }
    $r.active=$false;SaveReceipt $file $r
    return @{restored=$true;waitingForRouterAdvertisement=$true}
}
function FixedNetwork([string]$guid,[string]$address,[string]$file){
    if(!(Global6 $address)){throw 'FixedAddressUnavailable'}
    if((Test-Path -LiteralPath $file) -and (ReadReceipt $file).active){throw 'RestoreOriginalFirst'}
    $c=Context $guid;$index=$c.adapter.index
    $chosen=@($c.addresses | Where-Object {$_.ip -eq $address -and $_.preferred -and $_.stable -and !$_.skip -and $_.prefixOrigin -eq 'RouterAdvertisement'})
    if($chosen.Count -ne 1){throw 'FixedAddressUnavailable'}
    $all=@(Addresses $index 'ActiveStore')
    if(@($all | Where-Object {(Global6 $_.IPAddress) -and [string]$_.PrefixOrigin -ne 'RouterAdvertisement'}).Count){throw 'ExistingManualOrDhcpIPv6'}
    if(@(Addresses $index 'PersistentStore' | Where-Object {Global6 $_.IPAddress}).Count){throw 'ExistingManualOrDhcpIPv6'}
    $routes=@(DefaultRoutes $index 'ActiveStore')
    $selected=@($routes | Where-Object {$_.NextHop -eq $c.route6.nextHop})
    if($selected.Count -ne 1 -or $routes.Count -ne 1 -or [string]$selected[0].Protocol -notin @('Icmp','NetMgmt')){throw 'ExistingManualIPv6Route'}
    if(@(DefaultRoutes $index 'PersistentStore').Count){throw 'ExistingManualIPv6Route'}
    $iface=Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv6 -PolicyStore ActiveStore
    if([string]$iface.RouterDiscovery -eq 'Disabled'){throw 'ExistingManualIPv6Route'}
    $originalRoutes=@($routes|ForEach-Object {@{nextHop=[string]$_.NextHop;metric=[int]$_.RouteMetric;protocol=[string]$_.Protocol;validTicks=[string]$_.ValidLifetime.Ticks;preferredTicks=[string]$_.PreferredLifetime.Ticks}})
    $r=@{active=$true;guid=$c.adapter.guid;address=$address;prefixLength=$chosen[0].prefixLength;gateway=$c.route6.nextHop;metric=[int]$selected[0].RouteMetric;routerDiscovery=[string]$iface.RouterDiscovery;dhcp=[string]$iface.Dhcp;addresses=$c.addresses;source4=$c.route4.source;gateway4=$c.route4.nextHop;originalRoutes=$originalRoutes}
    # The durable receipt exists BEFORE the first native mutation; interrupted runs can restore.
    SaveReceipt $file $r
    try{
        Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv6 -RouterDiscovery Disabled | Out-Null
        $remaining=@(Addresses $index 'ActiveStore')
        foreach($ip in $remaining){
            if($ip.IPAddress -eq $address){Remove-NetIPAddress -InterfaceIndex $index -AddressFamily IPv6 -IPAddress $address -PolicyStore ActiveStore -Confirm:$false | Out-Null}
            elseif((Global6 $ip.IPAddress) -and [string]$ip.PrefixOrigin -eq 'RouterAdvertisement'){Set-NetIPAddress -InterfaceIndex $index -AddressFamily IPv6 -IPAddress $ip.IPAddress -PolicyStore ActiveStore -SkipAsSource $true | Out-Null}
        }
        New-NetIPAddress -InterfaceIndex $index -AddressFamily IPv6 -IPAddress $address -PrefixLength $r.prefixLength -SkipAsSource $false | Out-Null
        foreach($route in @(DefaultRoutes $index 'ActiveStore')){
            if(@($originalRoutes | Where-Object {$_.nextHop -eq $route.NextHop -and $_.metric -eq $route.RouteMetric -and $_.protocol -eq [string]$route.Protocol}).Count -ne 1){throw 'NetworkChanged'}
            Remove-NetRoute -InterfaceIndex $index -AddressFamily IPv6 -DestinationPrefix '::/0' -NextHop $route.NextHop -RouteMetric $route.RouteMetric -Protocol ([string]$route.Protocol) -PolicyStore ActiveStore -Confirm:$false | Out-Null
        }
        New-NetRoute -InterfaceIndex $index -AddressFamily IPv6 -DestinationPrefix '::/0' -NextHop $r.gateway -RouteMetric $r.metric | Out-Null
        $ready=$false
        for($n=0;$n -lt 20;$n++){
            $ip=Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv6 -IPAddress $address -PolicyStore ActiveStore
            if([string]$ip.AddressState -eq 'Duplicate'){throw 'FixedAddressDuplicate'}
            if([string]$ip.AddressState -eq 'Preferred'){$ready=$true;break}
            Start-Sleep -Milliseconds 500
        }
        if(!$ready){throw 'FixedAddressUnavailable'}
        $check=Context $guid
        if($check.route6.source -ne $address){throw 'FixedSourcePending'}
        return @{source=$address}
    }catch{
        $reason=$_.Exception.Message
        try{$null=RestoreNetwork $guid $file}catch{throw 'AddressRollbackRequired'}
        throw $reason
    }
}

if($MyInvocation.InvocationName -ne '.'){
    try{
        $inputText=[Console]::In.ReadToEnd()
        if($inputText.Length -gt 16384){throw 'InputInvalid'}
        $body=$inputText | ConvertFrom-Json
        $script:echoIpv6=[string]$body.echoIpv6
        switch($body.action){
            'context' {$result=Context ([string]$body.guid)}
            'fixed' {$file=ReceiptPath ([string]$body.receipt);$result=FixedNetwork ([string]$body.guid) ([string]$body.address) $file}
            'restore' {$file=ReceiptPath ([string]$body.receipt);$result=RestoreNetwork ([string]$body.guid) $file}
            default {throw 'InputInvalid'}
        }
        @{ok=$true;result=$result} | ConvertTo-Json -Depth 12 -Compress
    }catch{
        $status=$_.Exception.Message
        if($status -notmatch '^(NetworkChanged|FixedAddressUnavailable|FixedSourcePending|FixedAddressDuplicate|ExistingManualOrDhcpIPv6|ExistingManualIPv6Route|RestoreOriginalFirst|ManualReviewRequired|AddressRollbackRequired|ReceiptInvalid|ReceiptPathInvalid|InputInvalid)$'){$status='ProbeUnknown'}
        @{ok=$false;status=$status} | ConvertTo-Json -Compress
    }
}
