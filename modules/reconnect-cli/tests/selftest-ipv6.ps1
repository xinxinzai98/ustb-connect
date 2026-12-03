#requires -Version 5.1
# Offline probes and routing tests. No real DNS, HTTP, credentials or Windows network changes.
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'BKQL-Reconnect.ps1')
$script:DataDir = Join-Path ([IO.Path]::GetTempPath()) ('bkql-ipv6-test-' + [Guid]::NewGuid().ToString('N'))
New-Item $script:DataDir -ItemType Directory | Out-Null
$script:Tests = 0
function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw ($Label + ': expected [' + $Expected + '], got [' + $Actual + ']') }
    $script:Tests++
}
function Assert-Throws([scriptblock]$Code, [string]$Label) {
    $threw = $false
    try { & $Code | Out-Null } catch { $threw = $true }
    Assert-Equal $threw $true $Label
}

try {
    # Inspect curl arguments and verify actual local/remote families, status and body.
    $script:CurlArguments = @()
    $script:CurlReply = [pscustomobject]@{ ExitCode=0; Output="Microsoft Connect Test`nBKQL_PROBE:200|2001:db8::80|2001:db8::1234`n" }
    function Invoke-CurlCommand([string[]]$Arguments) { $script:CurlArguments=$Arguments; return $script:CurlReply }
    $textProbe = [pscustomobject]@{ Uri='http://probe.invalid/connecttest.txt'; Status=200; Kind='Text' }
    Assert-Equal (Invoke-FamilyProbe $textProbe IPv6 '2001:db8::1234' '2001:db8::80') 'Online' 'IPv6 probe passes valid content and family'
    Assert-Equal $script:CurlArguments[0] '--disable' 'Ignore user curlrc before all other options'
    Assert-Equal ($script:CurlArguments -contains '--ipv6') $true 'Explicit IPv6, no automatic IPv4 fallback'
    Assert-Equal ($script:CurlArguments -contains '--ipv4') $false 'No mixed family request'
    Assert-Equal ($script:CurlArguments -contains '--location') $false 'Do not follow captive redirects'
    Assert-Equal $script:CurlArguments[[Array]::IndexOf($script:CurlArguments,'--interface') + 1] '2001:db8::1234' 'Bind literal Windows source IP'
    Assert-Equal $script:CurlArguments[[Array]::IndexOf($script:CurlArguments,'--resolve') + 1] 'probe.invalid:80:[2001:db8::80]' 'Per-request AAAA override'
    Assert-Equal $script:CurlArguments[[Array]::IndexOf($script:CurlArguments,'--noproxy') + 1] '*' 'Bypass configured proxies'

    $script:CurlReply.Output="Microsoft Connect Test`nBKQL_PROBE:200|192.0.2.80|192.0.2.10`n"
    Assert-Equal (Invoke-FamilyProbe $textProbe IPv6) 'ProbeError' 'An IPv4 connection never proves IPv6 works'
    $script:CurlReply.Output="Microsoft Connect Test`nBKQL_PROBE:200|::ffff:192.0.2.80|::ffff:192.0.2.10`n"
    Assert-Equal (Invoke-FamilyProbe $textProbe IPv6) 'ProbeError' 'Mapped IPv4 is not a genuine IPv6 path'
    $script:CurlReply.Output="Microsoft Connect Test`nBKQL_PROBE:200|2001:db8::80|2001:db8::9999`n"
    Assert-Equal (Invoke-FamilyProbe $textProbe IPv6 '2001:db8::1234') 'ProbeError' 'Wrong local source cannot validate this machine address'
    $script:CurlReply.Output="Microsoft Connect Test`nBKQL_PROBE:302|2001:db8::80|2001:db8::1234`n"
    Assert-Equal (Invoke-FamilyProbe $textProbe IPv6) 'Unavailable' 'Redirect status is not online'
    $script:CurlReply.Output="Campus login page`nBKQL_PROBE:200|2001:db8::80|2001:db8::1234`n"
    Assert-Equal (Invoke-FamilyProbe $textProbe IPv6) 'Unavailable' 'HTTP 200 with portal content is not online'
    $script:CurlReply.Output='Microsoft Connect Test'
    Assert-Equal (Invoke-FamilyProbe $textProbe IPv6) 'ProbeError' 'Require real socket metadata'
    foreach ($case in @(@(6,'DNS'), @(-1,'ProbeError'), @(45,'ProbeError'), @(28,'Unavailable'))) {
        $script:CurlReply.ExitCode=$case[0]
        Assert-Equal (Invoke-FamilyProbe $textProbe IPv6) $case[1] 'Differentiate DNS, tools, binding and transport failure'
    }
    $script:CurlReply.ExitCode=0
    $script:CurlReply.Output="192.0.2.10`nBKQL_PROBE:200|2001:db8::80|2001:db8::1234`n"
    $echoProbe = [pscustomobject]@{ Uri='http://probe.invalid/'; Status=200; Kind='Address' }
    Assert-Equal (Invoke-FamilyProbe $echoProbe IPv6) 'Unavailable' 'IPv4 echo body does not prove IPv6'
    $script:CurlReply.Output="2001:db8::1234`nBKQL_PROBE:200|2001:db8::80|2001:db8::1234`n"
    Assert-Equal (Invoke-FamilyProbe $echoProbe IPv6) 'Online' 'Validate IPv6 address echo'
    $script:CurlReply.Output="`nBKQL_PROBE:204|192.0.2.80|192.0.2.10`n"
    Assert-Equal (Invoke-FamilyProbe ([pscustomobject]@{ Uri='http://probe.invalid/'; Status=204; Kind='Empty' }) IPv4) 'Online' 'IPv4 remains independently checked'
    Assert-Equal ($script:CurlArguments -contains '--ipv4') $true 'Explicit IPv4 flag'

    # Actual Windows Find-NetRoute returns a local-address object followed by a route object.
    $config = [pscustomobject]@{ Interface='WLAN'; IPv6ProbeTimeoutSeconds=5 }
    $script:Addresses = @([pscustomobject]@{ IPAddress='2001:db8::1234'; AddressState='Preferred'; SkipAsSource=$false })
    $script:Routes = @([pscustomobject]@{ InterfaceIndex=5; IPAddress='2001:db8::1234' }, [pscustomobject]@{ InterfaceIndex=5; DestinationPrefix='::/0' })
    $script:RouteThrows=$false
    function Get-NetAdapter { param($Name,$ErrorAction); return [pscustomobject]@{ ifIndex=5 } }
    function Get-NetIPAddress { param($InterfaceIndex,$AddressFamily,$ErrorAction); return $script:Addresses }
    function Find-NetRoute { param($RemoteIPAddress,$ErrorAction); if ($script:RouteThrows) { throw 'Fake no route' }; return $script:Routes }
    Assert-Equal (Get-IPv6Source $config).State 'Ready' 'Resolve a preferred source on configured WLAN'
    Assert-Equal (Get-IPv6Source $config).Source '2001:db8::1234' 'Use route-selected source, not an arbitrary NIC address'
    $script:Routes[0].InterfaceIndex=99
    Assert-Equal (Get-IPv6Source $config).State 'WrongRoute' 'Reject VPN or other adapter source'
    $script:Routes[0].InterfaceIndex=5
    $script:RouteThrows=$true
    Assert-Equal (Get-IPv6Source $config).State 'NoRoute' 'No IPv6 route is distinct from failed authentication'
    $script:RouteThrows=$false
    $script:Addresses[0].SkipAsSource=$true
    Assert-Equal (Get-IPv6Source $config).State 'NoAddress' 'Do not bind skipped sources'
    $script:Addresses[0].SkipAsSource=$false
    $script:Addresses[0].AddressState='Deprecated'
    Assert-Equal (Get-IPv6Source $config).State 'NoAddress' 'Do not register deprecated sources'
    $script:Addresses[0].AddressState='Preferred'
    foreach ($ip in @('fe80::1', 'fd00::1')) {
        $script:Addresses[0].IPAddress=$ip
        Assert-Equal (Get-IPv6Source $config).State 'NoAddress' 'Link local and ULA do not establish public IPv6'
    }

    $script:ResolverServer=''
    function Resolve-DnsName {
        param($Name,$Type,$Server,[switch]$DnsOnly,[switch]$NoHostsFile,[switch]$QuickTimeout,$ErrorAction)
        $script:ResolverServer=$Server
        return @([pscustomobject]@{ NameHost='alias.invalid' }, [pscustomobject]@{ IPAddress='192.0.2.1' }, [pscustomobject]@{ IPAddress='2001:db8::80' })
    }
    Assert-Equal (Resolve-PublicIPv6 'probe.invalid') '2001:db8::80' 'Skip CNAME and IPv4 records in AAAA response'
    Assert-Equal $script:ResolverServer '223.5.5.5' 'Use explicit fallback resolver without changing NIC DNS'

    # A successful independent IPv6 endpoint is enough; only transport failures on both qualify.
    $script:SourceState='Ready'; $script:ProbeCalls=@(); $script:ProbeResults=@(); $script:PublicAnswer='2001:db8::80'; $script:ResolveCalls=0
    function Get-IPv6Source($Config) { return [pscustomobject]@{ State=$script:SourceState; Source='2001:db8::1234' } }
    function Invoke-FamilyProbe($Probe,$Family,$Source='',$Resolved='',$TimeoutSeconds=6) {
        $script:ProbeCalls += [pscustomobject]@{ Uri=$Probe.Uri; Family=$Family; Source=$Source; Resolved=$Resolved; Timeout=$TimeoutSeconds }
        $result=$script:ProbeResults[0]
        $script:ProbeResults=@($script:ProbeResults | Select-Object -Skip 1)
        return $result
    }
    function Resolve-PublicIPv6([string]$Name) { $script:ResolveCalls++; return $script:PublicAnswer }
    $script:ProbeResults=@('DNS','Online')
    $result=Test-IPv6Internet $config
    Assert-Equal $result.State 'Online' 'AAAA-only router DNS fault can be bypassed for measurement'
    Assert-Equal $result.DnsFallback $true 'Report fallback; browser DNS is not silently claimed repaired'
    Assert-Equal $script:ProbeCalls.Count 2 'Retry only affected request with resolved AAAA'
    Assert-Equal $script:ProbeCalls[1].Family 'IPv6' 'DNS fallback cannot become IPv4 transport'
    Assert-Equal $script:ProbeCalls[1].Source '2001:db8::1234' 'Fallback retains tested source'
    Assert-Equal $script:ProbeCalls[1].Resolved '2001:db8::80' 'Fallback override is confined to request'
    Assert-Equal $script:ProbeCalls[1].Timeout 5 'Apply configured IPv6 timeout'
    $script:ProbeResults=@('Unavailable','Online'); $script:ProbeCalls=@()
    Assert-Equal (Test-IPv6Internet $config).State 'Online' 'Single endpoint failure is not whole IPv6 outage'
    Assert-Equal $script:ProbeCalls.Count 2 'Use second independent endpoint'
    $script:ProbeResults=@('Unavailable','Unavailable')
    Assert-Equal (Test-IPv6Internet $config).State 'Unavailable' 'Both external IPv6 transports failed'
    $script:PublicAnswer=''; $script:ProbeResults=@('DNS','Unavailable')
    Assert-Equal (Test-IPv6Internet $config).State 'DNS' 'Unresolved DNS fault cannot provoke reauthentication'
    $script:ProbeResults=@('ProbeError','Unavailable')
    Assert-Equal (Test-IPv6Internet $config).State 'ProbeError' 'Tool or source binding fault is not auth expiry'
    foreach ($state in @('NoAddress','NoRoute','WrongRoute')) {
        $script:SourceState=$state; $script:ProbeCalls=@()
        Assert-Equal (Test-IPv6Internet $config).State $state 'Preserve missing prerequisite classification'
        Assert-Equal $script:ProbeCalls.Count 0 'No external request without a valid WLAN IPv6 source'
    }

    # Register the source measured by the monitor; never discover a different VPN source on explicit empty input.
    $script:HttpCalls=@()
    function Read-CampusCredential { return (New-Object Management.Automation.PSCredential('FAKE_USER',(ConvertTo-SecureString 'FAKE_ONLY' -AsPlainText -Force))) }
    function Invoke-DirectHttp($Uri,$Body='',$TimeoutSeconds=5) {
        $script:HttpCalls += [pscustomobject]@{ Uri=$Uri; Body=$Body }
        return [pscustomobject]@{ Status=200; Text='dr1004({"result":1});'; Error='' }
    }
    Assert-Equal (Submit-CampusLogin '2001:db8::1234') 'Accepted' 'Submit measured source with existing external credential loader'
    Assert-Equal $script:HttpCalls.Count 1 'No implicit address lookup when source is known'
    Assert-Equal $script:HttpCalls[0].Body.Contains('v6ip=2001%3Adb8%3A%3A1234') $true 'Encode current source in POST body'
    Assert-Equal $script:HttpCalls[0].Uri.Contains('FAKE_ONLY') $false 'Never put credential in URL'
    $script:HttpCalls=@()
    Assert-Equal (Submit-CampusLogin '') 'Accepted' 'Explicit absent source still supports IPv4 auth recovery'
    Assert-Equal $script:HttpCalls.Count 1 'Do not discover an unrelated IPv6 source when caller supplied empty'
    Assert-Equal $script:HttpCalls[0].Body.Contains('v6ip=&') $true 'Explicit empty IPv6 remains empty in form'

    $oldConfig = @{ Ssid='Example-Campus'; Interface='WLAN'; Profile='Example-Campus'; IntervalSeconds=30; FailureThreshold=3; LoginCooldownSeconds=300 }
    $oldConfig | ConvertTo-Json | Set-Content (Join-Path $script:DataDir 'config.json') -Encoding UTF8
    $loaded=Read-Settings
    Assert-Equal $loaded.FailureThreshold 3 'Load IPv4 threshold without IPv6 settings'
    Assert-Equal $loaded.Interface 'WLAN' 'Preserve selected WLAN interface'
    $loaded | Add-Member NoteProperty IPv6FailureThreshold 1
    $loaded | ConvertTo-Json | Set-Content (Join-Path $script:DataDir 'config.json') -Encoding UTF8
    Assert-Equal (Read-Settings).FailureThreshold 3 'Retired IPv6 settings cannot prevent IPv4 monitoring'
    @{ Failures=2; LastWifi=''; LastLogin=''; BlockedCredentialStamp='retained' } | ConvertTo-Json | Set-Content (Join-Path $script:DataDir 'state.json') -Encoding UTF8
    $loadedState=Read-State
    Assert-Equal $loadedState.Failures 2 'Preserve IPv4 failure state'
    Assert-Equal $loadedState.BlockedCredentialStamp 'retained' 'Retain existing credential rejection block'
    $oldConfig.Ssid='Example-Alternate'
    $oldConfig | ConvertTo-Json | Set-Content (Join-Path $script:DataDir 'config.json') -Encoding UTF8
    Assert-Equal (Read-Settings).Ssid 'Example-Alternate' 'Use the explicitly configured SSID'
    Assert-Equal (Test-ConfiguredSsid ('x' * 33)) $false 'Reject an oversized SSID'
    Assert-Equal (Test-ConfiguredSsid "example`nnetwork") $false 'Reject control characters in SSID'
    $oldConfig.Ssid=''
    $oldConfig | ConvertTo-Json | Set-Content (Join-Path $script:DataDir 'config.json') -Encoding UTF8
    Assert-Throws { Read-Settings } 'Missing SSID cannot enable automatic recovery'
    Write-Host ('PASS: ' + $script:Tests + ' IPv6 probe/source/config assertions; all external operations simulated.')
} finally { Remove-Item $script:DataDir -Recurse -Force }
