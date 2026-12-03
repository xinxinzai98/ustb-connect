# No Windows cmdlets are invoked: this harness substitutes an in-memory network.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../service/mv6-windows.ps1')
$script:guid='00000000-0000-4000-8000-000000000012'
$script:ip='2001:db8:42::12'
$folder=Join-Path ([IO.Path]::GetTempPath()) ('ustb-mv6-native-'+[Guid]::NewGuid().ToString())
$null=New-Item -ItemType Directory -Path $folder
$file=Join-Path $folder 'original-network.json'
function Assert($condition,[string]$label){if(!$condition){throw ('FAILED: '+$label)}}
function ResetFixture {
    $script:ips=@([pscustomobject]@{IPAddress=$script:ip;PrefixLength=64;PrefixOrigin='RouterAdvertisement';SuffixOrigin='Random';AddressState='Preferred';SkipAsSource=$false})
    $script:persistent=@();$script:routes=@([pscustomobject]@{NextHop='fe80::1';Protocol='Icmp';RouteMetric=256;ValidLifetime=[TimeSpan]::FromDays(14);PreferredLifetime=[TimeSpan]::FromDays(7)});$script:persistentRoutes=@()
    $script:router='Enabled';$script:dhcp='Enabled';$script:failRoute=$false;$script:mutations=@();$script:temporary=$false;$script:emptyAsError=$false;$script:denyStore=$false
    Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
}
function Adapter($guid){return [pscustomobject]@{InterfaceGuid=$script:guid;ifIndex=12;HardwareInterface=$true;Status='Up';Name='WLAN'}}
function BestRoute($remote){return @{interfaceIndex=12;source='192.0.2.25';nextHop='192.0.2.1'}}
function Context($guid){
    return @{adapter=@{index=12;guid=$script:guid;alias='WLAN';hardware=$true;up=$true};route4=@{source='192.0.2.25';prefixLength=24;nextHop='192.0.2.1';interfaceIndex=12};route6=@{source=$script:ip;prefixLength=64;nextHop='fe80::1';interfaceIndex=12};addresses=@($script:ips|ForEach-Object {@{ip=$_.IPAddress;prefixLength=$_.PrefixLength;preferred=$true;skip=$_.SkipAsSource;stable=(!$script:temporary);prefixOrigin=$_.PrefixOrigin}})}
}
function Get-NetIPAddress($InterfaceIndex,$AddressFamily,$PolicyStore,$IPAddress){
    if($PolicyStore -eq 'PersistentStore' -and $script:denyStore){throw [Management.Automation.ErrorRecord]::new([UnauthorizedAccessException]::new('fixture denied'),'fixture',[Management.Automation.ErrorCategory]::PermissionDenied,$null)}
    if($PolicyStore -eq 'PersistentStore' -and $script:emptyAsError -and !$script:persistent.Count){throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('fixture empty'),'CmdletizationQuery_NotFound',[Management.Automation.ErrorCategory]::ObjectNotFound,$null)}
    $items=if($PolicyStore -eq 'PersistentStore'){$script:persistent}else{$script:ips}
    if($IPAddress){return @($items|Where-Object {$_.IPAddress -eq $IPAddress})};return $items
}
function Get-NetRoute($InterfaceIndex,$AddressFamily,$DestinationPrefix,$PolicyStore,$ErrorAction){
    if($PolicyStore -eq 'PersistentStore' -and $script:emptyAsError -and !$script:persistentRoutes.Count){throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new('fixture empty'),'CmdletizationQuery_NotFound',[Management.Automation.ErrorCategory]::ObjectNotFound,$null)}
    if($PolicyStore -eq 'PersistentStore'){return $script:persistentRoutes};return $script:routes
}
function Get-NetIPInterface($InterfaceIndex,$AddressFamily,$PolicyStore){return @{RouterDiscovery=$script:router;Dhcp=$script:dhcp}}
function Mutation($index,$family,[string]$action){
    Assert ($index -eq 12 -and $family -eq 'IPv6') 'all mutations must target this adapter and IPv6 only'
    Assert ((Test-Path $file) -and (ReadReceipt $file).active) 'durable receipt precedes every mutation'
    $script:mutations+=$action
}
function Set-NetIPInterface($InterfaceIndex,$AddressFamily,$RouterDiscovery,$Dhcp){Mutation $InterfaceIndex $AddressFamily 'interface';if($RouterDiscovery){$script:router=$RouterDiscovery};if($Dhcp){$script:dhcp=$Dhcp}}
function Remove-NetIPAddress($InterfaceIndex,$AddressFamily,$IPAddress,$PolicyStore,$Confirm){
    Mutation $InterfaceIndex $AddressFamily 'remove-address'
    if($PolicyStore -eq 'PersistentStore'){$script:persistent=@($script:persistent|Where-Object {$_.IPAddress -ne $IPAddress})}else{$script:ips=@($script:ips|Where-Object {$_.IPAddress -ne $IPAddress})}
}
function New-NetIPAddress($InterfaceIndex,$AddressFamily,$IPAddress,$PrefixLength,$SkipAsSource){
    Mutation $InterfaceIndex $AddressFamily 'add-address'
    $new=[pscustomobject]@{IPAddress=$IPAddress;PrefixLength=$PrefixLength;PrefixOrigin='Manual';SuffixOrigin='Manual';AddressState='Preferred';SkipAsSource=$SkipAsSource}
    $script:ips+= $new;$script:persistent+= $new;$script:dhcp='Disabled'
}
function Set-NetIPAddress($InterfaceIndex,$AddressFamily,$IPAddress,$PolicyStore,$SkipAsSource){Mutation $InterfaceIndex $AddressFamily 'source-flag';foreach($item in $script:ips){if($item.IPAddress -eq $IPAddress){$item.SkipAsSource=$SkipAsSource}}}
function Remove-NetRoute($InterfaceIndex,$AddressFamily,$DestinationPrefix,$NextHop,$RouteMetric,$Protocol,$PolicyStore,$Confirm){
    Mutation $InterfaceIndex $AddressFamily 'remove-route'
    Assert ($DestinationPrefix -eq '::/0' -and $NextHop -eq 'fe80::1') 'only the owned default route is touched'
    if($PolicyStore -eq 'PersistentStore'){$script:persistentRoutes=@()}else{$script:routes=@()}
}
function New-NetRoute($InterfaceIndex,$AddressFamily,$DestinationPrefix,$NextHop,$RouteMetric,$PolicyStore,$ValidLifetime,$PreferredLifetime){
    Mutation $InterfaceIndex $AddressFamily 'add-route';if($script:failRoute -and $PolicyStore -ne 'ActiveStore'){throw 'fixture failure after address mutation'}
    $new=[pscustomobject]@{NextHop=$NextHop;Protocol='NetMgmt';RouteMetric=$RouteMetric;ValidLifetime=$ValidLifetime;PreferredLifetime=$PreferredLifetime};$script:routes+= $new;if($PolicyStore -ne 'ActiveStore'){$script:persistentRoutes+= $new}
}
try{
    Assert (!(StableUnicast ([pscustomobject]@{SuffixOrigin='Random';IsTransient=$false;IsDnsEligible=$false}))) 'real Windows temporary address is not a fixed candidate'
    Assert (StableUnicast ([pscustomobject]@{SuffixOrigin='LinkLayerAddress';IsTransient=$false;IsDnsEligible=$true})) 'real Windows public address remains eligible'
    Assert (!(StableUnicast ([pscustomobject]@{SuffixOrigin='Random';IsTransient=$true;IsDnsEligible=$true}))) 'cluster address excluded'
    'PASS real Windows temporary address classification'
    ResetFixture
    $result=FixedNetwork $script:guid $script:ip $file
    Assert ($result.source -eq $script:ip -and $script:router -eq 'Disabled') 'fixed source committed'
    Assert ($script:persistent.Count -eq 1 -and $script:persistentRoutes.Count -eq 1) 'fixed configuration survives restart'
    $null=RestoreNetwork $script:guid $file
    Assert ($script:router -eq 'Enabled' -and $script:dhcp -eq 'Enabled') 'original discovery and DHCP restored'
    Assert ($script:persistent.Count -eq 0 -and $script:persistentRoutes.Count -eq 0 -and !(ReadReceipt $file).active) 'owned static configuration removed'
    'PASS fixed source, persistence, receipt and restore'
    ResetFixture;$script:failRoute=$true
    $failed=$false;try{$null=FixedNetwork $script:guid $script:ip $file}catch{$failed=$true}
    Assert ($failed -and $script:router -eq 'Enabled' -and $script:dhcp -eq 'Enabled' -and $script:persistent.Count -eq 0 -and !(ReadReceipt $file).active) 'partial native failure rolls back'
    'PASS failure after address creation rolls back'
    foreach($case in @('temporary','manual','dhcp','route')){
        ResetFixture
        switch($case){'temporary' {$script:temporary=$true};'manual' {$script:ips[0].PrefixOrigin='Manual'};'dhcp' {$script:ips[0].PrefixOrigin='Dhcp'};'route' {$script:persistentRoutes=@($script:routes[0])}}
        $failed=$false;try{$null=FixedNetwork $script:guid $script:ip $file}catch{$failed=$true}
        Assert ($failed -and $script:mutations.Count -eq 0) ('existing '+$case+' configuration protected')
    }
    'PASS temporary addresses and existing manual/DHCP/route configurations rejected'
    ResetFixture;$null=FixedNetwork $script:guid $script:ip $file
    $script:persistent[0].PrefixLength=80
    $failed=$false;try{$null=RestoreNetwork $script:guid $file}catch{$failed=$true}
    Assert ($failed -and (ReadReceipt $file).active) 'changed manual configuration requires review'
    'PASS conflicting subsequent changes are not overwritten'
    ResetFixture;$script:emptyAsError=$true;$script:routes[0].Protocol='NetMgmt';$script:routes[0].ValidLifetime=[TimeSpan]::MaxValue
    $null=FixedNetwork $script:guid $script:ip $file
    $null=RestoreNetwork $script:guid $file
    Assert ($script:routes.Count -eq 1 -and $script:routes[0].Protocol -eq 'NetMgmt' -and $script:persistentRoutes.Count -eq 0 -and $script:router -eq 'Enabled') 'active-only original route restored without making it persistent'
    Assert ($script:routes[0].ValidLifetime -eq [TimeSpan]::MaxValue) 'infinite route lifetime round trips exactly'
    'PASS real Windows empty store and original active-only route restoration'
    ResetFixture;$script:denyStore=$true;$failed=$false
    try{$null=FixedNetwork $script:guid $script:ip $file}catch{$failed=$true}
    Assert ($failed -and $script:mutations.Count -eq 0) 'permission failures must not be mistaken for an empty store'
    'PASS access denied remains a hard stop'
}finally{[IO.Directory]::Delete($folder,$true)}
