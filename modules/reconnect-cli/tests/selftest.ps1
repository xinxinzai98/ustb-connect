#requires -Version 5.1
# Offline behavioral checks: never connect Wi-Fi or send a campus authentication request.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'BKQL-Reconnect.ps1')
$script:DataDir = Join-Path ([IO.Path]::GetTempPath()) ('bkql-selftest-' + [Guid]::NewGuid().ToString('N'))
New-Item $script:DataDir -ItemType Directory | Out-Null
Set-Content (Join-Path $script:DataDir 'credential.xml') 'NOT_A_REAL_CREDENTIAL'
$config = [pscustomobject]@{ Ssid = 'BKQL'; Profile = 'BKQL'; Interface = 'WLAN'; IntervalSeconds = 30; FailureThreshold = 2; LoginCooldownSeconds = 300 }
$script:TestsPassed = 0

function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw ($Label + ': expected [' + $Expected + '], got [' + $Actual + ']') }
    $script:TestsPassed++
}

$english = @'
    Name : Wi-Fi
    State : connected
    SSID : BKQL
    BSSID : 02:00:00:00:00:01
    Name : Wi-Fi 2
    State : disconnected
'@
$parsed = @(ConvertFrom-WlanText $english)
Assert-Equal $parsed.Count 2 'English interface count'
Assert-Equal $parsed[0].Ssid 'BKQL' 'SSID is not BSSID'
Assert-Equal $parsed[1].Ssid '' 'Disconnected interface'
$chinese = '    名称 : WLAN' + [Environment]::NewLine + '    状态 : 已连接' + [Environment]::NewLine + '    SSID : BKQL'
Assert-Equal (@(ConvertFrom-WlanText $chinese)[0].Name) 'WLAN' 'Chinese WLAN parser'
Assert-Equal (ConvertFrom-PortalResponse 'dr1002({"result":1,"uid":"sample"});').uid 'sample' 'JSONP status'
Assert-Equal (ConvertFrom-PortalResponse '{"result":0}').result 0 'Plain JSON status'
Assert-Equal ($null -eq (ConvertFrom-PortalResponse 'cb({"result":1}); do_something()')) $true 'Reject trailing code'
Assert-Equal ($null -eq (ConvertFrom-PortalResponse '<html>login</html>')) $true 'Reject captive HTML as JSON'
$realDirectHttp=${function:Invoke-DirectHttp}
function Invoke-DirectHttp { param($Uri,$Body='',$TimeoutSeconds=5); return $script:PortalReply }
foreach ($case in @(
    @(200,'dr1002({"result":1,"uid":"sample"});','Online'),
    @(200,'dr1002({"result":0});','Offline'),
    @(200,'{"result":1}','Unknown'),
    @(200,'<html>login page</html>','Unknown'),
    @(500,'{"result":0}','Unknown'),
    @(0,'','Unknown')
)) {
    $script:PortalReply=[pscustomobject]@{ Status=$case[0]; Text=$case[1]; Error='' }
    Assert-Equal (Get-PortalStatus) $case[2] 'Only a valid successful HTTP offline result proves campus logout'
}
Set-Item function:Invoke-DirectHttp $realDirectHttp

$cred = New-Object Management.Automation.PSCredential('user+&中文', (ConvertTo-SecureString 'FAKE +&=?密码' -AsPlainText -Force))
$form = ConvertTo-LoginForm $cred '2001:db8::1'
Assert-Equal ($form.Contains('DDDDD=user%2B%26%E4%B8%AD%E6%96%87')) $true 'Encode username'
Assert-Equal ($form.Contains('upass=FAKE%20%2B%26%3D%3F%E5%AF%86%E7%A0%81')) $true 'Encode password'
Assert-Equal ($form.Contains('v6ip=2001%3Adb8%3A%3A1')) $true 'Attach current IPv6'
Assert-Equal ($form.Contains('&R1=0&R2=&R3=0&')) $true 'Do not copy malformed legacy R1 field'

$realCurl = ${function:Invoke-CurlCommand}
function Invoke-CurlCommand { param($Arguments); return $script:CurlResults.Dequeue() }
$script:CurlResults = New-Object Collections.Queue
$nl = [Environment]::NewLine
$script:CurlResults.Enqueue([pscustomobject]@{ ExitCode=0; Output=('Microsoft Connect Test' + $nl + 'BKQL_PROBE:302|192.0.2.1|192.0.2.2' + $nl) })
$script:CurlResults.Enqueue([pscustomobject]@{ ExitCode=0; Output=('login page' + $nl + 'BKQL_PROBE:204|192.0.2.1|192.0.2.2' + $nl) })
Assert-Equal (Test-Canary) 'Unavailable' 'Do not accept redirects or captive content'
$script:CurlResults.Enqueue([pscustomobject]@{ ExitCode=0; Output=('Microsoft Connect Test' + $nl + 'BKQL_PROBE:200|192.0.2.1|192.0.2.2' + $nl) })
Assert-Equal (Test-Canary) 'Online' 'Exact external IPv4 success'
1..2 | ForEach-Object { $script:CurlResults.Enqueue([pscustomobject]@{ ExitCode=6; Output='' }) }
Assert-Equal (Test-Canary) 'DNS' 'Distinguish DNS from login state'
Set-Item function:Invoke-CurlCommand $realCurl

$originalEncoding=[Console]::OutputEncoding
$script:NetshThrows=$false; $script:SeenCodePage=0
function netsh.exe {
    $script:NativeArgs=@($args)
    $script:SeenCodePage=[Console]::OutputEncoding.CodePage
    if ($script:NetshThrows) { throw 'Fake native read failure' }
    $global:LASTEXITCODE=0
    return "Name : WLAN`nSSID : BKQL"
}
try {
    [Console]::OutputEncoding=[Text.Encoding]::GetEncoding(936)
    $native=Invoke-NetshText @('wlan','show','interfaces')
    Assert-Equal $script:SeenCodePage 65001 'Align native WLAN output and WinPS decoding'
    Assert-Equal $native.ExitCode 0 'Preserve native status'
    Assert-Equal (Get-Wifi 'WLAN').Ssid 'BKQL' 'WLAN reader uses the shared encoding path'
    Assert-Equal ([Console]::OutputEncoding.CodePage) 936 'Restore caller encoding after successful read'
    Assert-Equal (Connect-Bkql ([pscustomobject]@{Ssid='BKQL'; Profile='Example Profile'; Interface='WLAN'})) $true 'Use the saved BKQL network profile'
    Assert-Equal ($script:NativeArgs -contains 'ssid=BKQL') $true 'Reconnection targets only BKQL'
    $script:NetshThrows=$true; $failed=$false
    try { Invoke-NetshText @('wlan','show','interfaces') | Out-Null } catch { $failed=$true }
    Assert-Equal $failed $true 'Propagate native failure'
    Assert-Equal ([Console]::OutputEncoding.CodePage) 936 'Restore caller encoding even on failure'
} finally {
    [Console]::OutputEncoding=$originalEncoding
    Remove-Item function:netsh.exe
}

function Reset-Scenario {
    $script:WifiSequence=@('BKQL'); $script:WifiCalls=0; $script:RouteOkay=$true
    $script:InternetSequence=@('Online'); $script:InternetCalls=0; $script:PortalSequence=@('Online')
    $script:LoginResult='Accepted'; $script:LoginCalls=0; $script:ConnectCalls=0
    $script:SubmittedIPv6='not supplied'; $script:IPv6Calls=0; $script:PortalCalls=0
    $script:LastMessage=''; $script:LoginSourceState='Throws'; $script:LoginSourceCalls=0
}
function Get-Wifi($Interface) {
    $ssid=$script:WifiSequence[[Math]::Min($script:WifiCalls,$script:WifiSequence.Count-1)]
    $script:WifiCalls++
    if ($ssid -eq '<missing>') { return $null }
    return [pscustomobject]@{ Name='WLAN'; Ssid=$ssid }
}
function Test-PortalRoute($Interface) { return $script:RouteOkay }
function Connect-Bkql($Config) { $script:ConnectCalls++; return $true }
function Test-Internet {
    $value=$script:InternetSequence[[Math]::Min($script:InternetCalls,$script:InternetSequence.Count-1)]
    $script:InternetCalls++
    return $value
}
function Get-PortalStatus {
    $value=$script:PortalSequence[[Math]::Min($script:PortalCalls,$script:PortalSequence.Count-1)]
    $script:PortalCalls++
    return $value
}
function Test-IPv6Internet($Config) { $script:IPv6Calls++; throw 'IPv4 policy must not probe IPv6' }
function Get-IPv6Source($Config) { $script:LoginSourceCalls++; if($script:LoginSourceState -eq 'Throws'){throw 'Fake source lookup failure'}; return [pscustomobject]@{State=$script:LoginSourceState;Source='2001:db8::1234'} }
function Submit-CampusLogin([string]$Ipv6='') {
    $script:LoginCalls++; $script:SubmittedIPv6=$Ipv6
    if (-not $PSBoundParameters.ContainsKey('Ipv6')) { throw 'Must explicitly suppress implicit IPv6 discovery' }
    return $script:LoginResult
}
function Start-Sleep { param($Seconds) }

try {
    foreach($case in @(@('ConfirmingCampusOffline',5),@('ConfirmingIPv4Failure',30),@('Online',30),@('LoginCooldown',30),@('CycleError',30))) {
        Assert-Equal (Get-RecoveryWaitSeconds $case[0] 30) $case[1] 'Accelerate only explicit campus-offline confirmation'
    }
    Reset-Scenario; $script:PortalSequence=@('Offline')
    Assert-Equal (Invoke-RecoveryCycle $config (New-RecoveryState)) 'ConfirmingCampusOffline' 'Explicit logout enters confirmation'
    Assert-Equal $script:InternetCalls 0 'Explicit logout does not spend time on external timeouts'
    Assert-Equal $script:LastConnectivity.IPv4 'NotChecked' 'Skipped public probes are honestly classified'
    Reset-Scenario; $script:LoginSourceState='Ready'; $script:InternetSequence=@('Unavailable','Online')
    $newState=New-RecoveryState; $newState.Failures=1
    Assert-Equal (Invoke-RecoveryCycle $config $newState) 'Recovered' 'IPv4 recovery can register a valid local IPv6 source'
    Assert-Equal $script:SubmittedIPv6 '2001:db8::1234' 'Pass the route-selected IPv6 source to the existing POST'
    Assert-Equal $script:LoginSourceCalls 1 'Read the source once at login time'
    Assert-Equal $script:IPv6Calls 0 'Binding does not add IPv6 Internet probes or IPv6-only triggers'
    Reset-Scenario; $script:LoginSourceState='NoRoute'; $script:InternetSequence=@('Unavailable','Online')
    $newState=New-RecoveryState; $newState.Failures=1
    Assert-Equal (Invoke-RecoveryCycle $config $newState) 'Recovered' 'Missing IPv6 route cannot block IPv4 recovery'
    Assert-Equal $script:SubmittedIPv6 '' 'Missing IPv6 still yields a normal IPv4 POST'

    Reset-Scenario
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'Online' 'IPv4 working never submits login'
    Assert-Equal $script:LoginCalls 0 'No startup login on healthy IPv4'
    Assert-Equal $script:IPv6Calls 0 'IPv6 cannot delay or trigger recovery'
    Assert-Equal $script:PortalCalls 1 'Check campus authentication even when the IPv4 canary is reachable'
    Assert-Equal $script:ConnectCalls 0 'No Wi-Fi bounce on healthy network'

    Reset-Scenario; $script:WifiSequence=@('OtherNetwork')
    Assert-Equal (Invoke-RecoveryCycle $config (New-RecoveryState)) 'OtherWifi' 'Respect another Wi-Fi'
    Assert-Equal $script:ConnectCalls 0 'Do not steal another Wi-Fi'
    Assert-Equal $script:LoginCalls 0 'No credentials on another SSID'

    Reset-Scenario; $script:WifiSequence=@('Example-Alternate'); $script:InternetSequence=@('Unavailable')
    $otherConfig = $config.PSObject.Copy()
    $otherConfig.Ssid = 'Example-Alternate'
    $state = New-RecoveryState; $state.Failures = $config.FailureThreshold
    Assert-Equal (Invoke-RecoveryCycle $otherConfig $state) 'OtherWifi' 'Reject another SSID even when configuration matches it'
    Assert-Equal $script:WifiCalls 0 'An invalid configured SSID is rejected before querying WLAN'
    Assert-Equal $script:ConnectCalls 0 'An invalid configured SSID cannot trigger WLAN connection'
    Assert-Equal $script:LoginCalls 0 'A matching non-BKQL configuration cannot submit authentication'


    Reset-Scenario; $script:WifiSequence=@('')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state -ReadOnly) 'WifiDisconnected' 'Read-only check never reconnects'
    Assert-Equal $script:ConnectCalls 0 'No read-only Wi-Fi mutation'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'WifiConnectRequested' 'Reconnect saved BKQL profile'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'WifiWaiting' 'Wi-Fi reconnect cooldown'
    Assert-Equal $script:ConnectCalls 1 'One association request'
    Assert-Equal $script:LoginCalls 0 'Association request is not an immediate login'

    Reset-Scenario; $script:WifiSequence=@('<missing>')
    Assert-Equal (Invoke-RecoveryCycle $config (New-RecoveryState)) 'WifiUnavailable' 'Missing WLAN is classified'
    Assert-Equal $script:LoginCalls 0 'No credentials with unavailable WLAN'
    Reset-Scenario; $script:RouteOkay=$false
    Assert-Equal (Invoke-RecoveryCycle $config (New-RecoveryState)) 'WrongRoute' 'Check campus route before credentials'
    Assert-Equal $script:LoginCalls 0 'Do not send credentials via another interface'

    Reset-Scenario; $script:InternetSequence=@('Unavailable','Unavailable','Online')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingIPv4Failure' 'Require consecutive IPv4 failures'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'Recovered' 'Relogin for IPv4 failure and verify IPv4'
    Assert-Equal $script:LoginCalls 1 'Exactly one login'
    Assert-Equal $script:SubmittedIPv6 '' 'No implicit IPv6 dependency in login form'
    Assert-Equal $script:IPv6Calls 0 'Recovery does not wait for IPv6'
    Assert-Equal $script:PortalCalls 3 'Check authentication before and after IPv4 refresh'
    Assert-Equal $state.Failures 0 'Working IPv4 resets failure streak'
    Assert-Equal $script:ConnectCalls 0 'Keep an associated BKQL connection intact'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $script:DataDir 'reconnect.log')).Contains('LoginAttempt; IPv4=Unavailable')) $true 'Log an actual login attempt'

    Reset-Scenario; $script:InternetSequence=@('DNS','DNS','Online')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingIPv4Failure' 'DNS failures participate in IPv4-only policy'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'Recovered' 'Can refresh authentication when IPv4 DNS fails'
    Assert-Equal $script:LoginCalls 1 'One DNS-outage refresh attempt'

    Reset-Scenario; $script:InternetSequence=@('Unavailable')
    $state=New-RecoveryState; $state.Failures=1
    Assert-Equal (Invoke-RecoveryCycle $config $state -ReadOnly) 'IPv4Unavailable' 'Check is observation only'
    Assert-Equal $script:LoginCalls 0 'Read-only IPv4 failure never submits login'
    Assert-Equal $state.LastLogin '' 'Read-only check does not set a login time'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'IPv4StillUnavailable' 'Accepted login alone is not recovery'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'LoginCooldown' 'Shared cooldown applies even after failed recovery'
    Assert-Equal $script:LoginCalls 1 'No retry loop during cooldown'

    Reset-Scenario; $script:InternetSequence=@('Unavailable'); $script:LoginResult='CredentialRejected'
    $state=New-RecoveryState; $state.Failures=1
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'LoginRejected' 'Explicit rejection pauses retry'
    Save-State $state; $state=Read-State
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'LoginBlocked' 'Rejection block survives restart'
    Assert-Equal $script:LoginCalls 1 'No repeated rejected credentials'

    foreach ($failure in @('Unavailable','ProtocolChanged')) {
        Reset-Scenario; $script:InternetSequence=@('Unavailable'); $script:LoginResult=$failure
        $state=New-RecoveryState; $state.Failures=1
        Assert-Equal (Invoke-RecoveryCycle $config $state) ('Login'+$failure) 'Classify login transport/protocol failure'
        Assert-Equal (Invoke-RecoveryCycle $config $state) 'LoginCooldown' 'Failed submission still has cooldown'
    }

    Reset-Scenario; $script:InternetSequence=@('Unavailable','Online','Unavailable')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingIPv4Failure' 'First transient failure'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'Online' 'Successful IPv4 check resets streak'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingIPv4Failure' 'Later failure starts a fresh streak'
    Assert-Equal $script:LoginCalls 0 'Do not relogin for isolated failures'

    Reset-Scenario; $script:InternetSequence=@('ProbeError')
    $state=New-RecoveryState; $state.Failures=9
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'IPv4ProbeError' 'Missing tools are not a campus login problem'
    Assert-Equal $state.Failures 0 'Broken probe resets failure count'
    Assert-Equal $script:LoginCalls 0 'Tool errors do not expose credentials'

    Reset-Scenario; $script:InternetSequence=@('Unavailable'); $script:WifiSequence=@('BKQL','OtherNetwork')
    $state=New-RecoveryState; $state.Failures=1
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'NetworkChanged' 'Recheck SSID immediately before submission'
    Assert-Equal $script:LoginCalls 0 'SSID change blocks submission'

    Reset-Scenario; $script:InternetSequence=@('Unavailable','Unavailable','Unavailable','Online')
    $config.FailureThreshold=3
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingIPv4Failure' 'Default first failure'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingIPv4Failure' 'Default second failure'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'Recovered' 'Default third failure triggers refresh'
    Assert-Equal $script:LoginCalls 1 'Default policy submits once'
    # Regression: campus logout while a pre-authentication IPv4 canary remains reachable.
    Reset-Scenario; $script:PortalSequence=@('Offline','Offline','Offline','Online')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingCampusOffline' 'Do not accept a reachable canary as authenticated Internet'
    Assert-Equal $script:LoginCalls 0 'Wait for the configured failure threshold'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingCampusOffline' 'Require another explicit offline observation'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'Recovered' 'Third offline observation relogs and verifies authentication'
    Assert-Equal $script:LoginCalls 1 'Exactly one campus-logout recovery attempt'
    Assert-Equal $script:SubmittedIPv6 '' 'Campus logout recovery still supplies no IPv6 address'
    Assert-Equal $script:IPv6Calls 0 'Campus logout never probes IPv6'
    Assert-Equal $state.Failures 0 'Authentication recovery resets the failure streak'
    Assert-Equal (Format-ConnectivityStatus 'Recovered') 'Recovered; IPv4=Online; Campus=Online' 'Diagnostic status includes both checks'
    Save-State $state 'Recovered'
    $snapshot=Get-Content (Join-Path $script:DataDir 'state.json') -Raw | ConvertFrom-Json
    Assert-Equal $snapshot.Version '0.5.2' 'Persist the actual runtime version'
    Assert-Equal $snapshot.Status 'Recovered' 'Persist the latest cycle decision'
    Assert-Equal $snapshot.Campus 'Online' 'Persist the campus authentication reading'
    Assert-Equal $snapshot.IPv4 'Online' 'Persist the IPv4 probe reading'
    Assert-Equal ([string]::IsNullOrWhiteSpace([string]$snapshot.CheckedAtUtc)) $false 'Persist a completed-cycle timestamp'


    Reset-Scenario; $script:PortalSequence=@('Offline')
    $state=New-RecoveryState; $state.Failures=2
    Assert-Equal (Invoke-RecoveryCycle $config $state -ReadOnly) 'CampusOffline' 'Read-only check reports campus logout'
    Assert-Equal $script:LoginCalls 0 'Read-only campus status never submits credentials'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'CampusStillOffline' 'Accepted POST and reachable canary do not prove campus recovery'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'LoginCooldown' 'Campus retries share the existing cooldown'
    Assert-Equal $script:LoginCalls 1 'No repeated login during shared cooldown'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $script:DataDir 'reconnect.log')).Contains('LoginAttempt; IPv4=NotChecked; Campus=Offline')) $true 'Log the campus-offline reason for a real attempt'

    Reset-Scenario; $script:PortalSequence=@('Offline','Unknown')
    $state=New-RecoveryState; $state.Failures=2
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'CampusStatusUnknown' 'Cannot claim recovery from known logout without authentication confirmation'

    Reset-Scenario; $script:PortalSequence=@('Unknown')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'CampusStatusUnknown' 'Unknown authentication is visible and does not cause unnecessary login'
    Assert-Equal $script:LoginCalls 0 'Healthy IPv4 with unknown portal does not submit credentials'
    $script:InternetSequence=@('Unavailable','Online'); $script:InternetCalls=0; $state.Failures=2
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'CampusStatusUnknown' 'A successful IPv4 probe alone cannot prove authenticated recovery'

    Reset-Scenario; $script:PortalSequence=@('Offline','Online','Offline')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingCampusOffline' 'First transient campus-offline reading'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'Online' 'Authenticated IPv4 resets a transient offline reading'
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingCampusOffline' 'Later logout starts a fresh streak'
    Assert-Equal $script:LoginCalls 0 'A transient status does not trigger login'

    Reset-Scenario; $script:InternetSequence=@('TLS')
    $state=New-RecoveryState; $state.Failures=9
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'IPv4TlsError' 'Certificate problems do not cause unnecessary credential submissions'
    Assert-Equal $state.Failures 0 'A tool trust problem is not an authentication failure streak'
    Assert-Equal $script:LoginCalls 0 'Do not relog for a certificate-only failure'
    Reset-Scenario; $script:InternetSequence=@('TLS'); $script:PortalSequence=@('Offline')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state) 'ConfirmingCampusOffline' 'Explicit campus logout remains actionable despite a TLS fault'
    Reset-Scenario; $script:InternetSequence=@('CaptivePortal')
    $state=New-RecoveryState
    Assert-Equal (Invoke-RecoveryCycle $config $state -ReadOnly) 'CaptivePortal' 'A trusted campus redirect is not hidden by an online status API'
    Assert-Equal $script:LoginCalls 0 'Read-only redirect check never submits credentials'

    foreach($reply in @('RetryableRejected','DeviceLimit','AccountRestricted','RateLimited')) {
        Reset-Scenario; $script:PortalSequence=@('Offline'); $script:LoginResult=$reply
        $state=New-RecoveryState; $state.Failures=2
        Assert-Equal (Invoke-RecoveryCycle $config $state) ('Login'+$reply) 'Keep a distinct retryable server rejection'
        Assert-Equal $state.BlockedCredentialStamp '' 'Temporary or unknown rejection cannot permanently block credentials'
        Assert-Equal (Invoke-RecoveryCycle $config $state) 'LoginCooldown' 'Retryable rejection retains rate limiting'
    }

    Write-Host ('PASS: '+$script:TestsPassed+' offline assertions; no real Wi-Fi or campus login used.')
} finally { Remove-Item $script:DataDir -Recurse -Force }
