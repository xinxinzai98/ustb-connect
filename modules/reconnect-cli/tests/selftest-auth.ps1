#requires -Version 5.1
# Protocol and observability checks: all campus/native operations are replaced; no real credentials.
$ErrorActionPreference='Stop'
Set-StrictMode -Version 2.0
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'BKQL-Boot.ps1')
$script:DataDir=Join-Path ([IO.Path]::GetTempPath()) ('bkql-auth-test-'+[Guid]::NewGuid().ToString('N'))
$export=Join-Path $script:DataDir 'export'
New-Item $script:DataDir -ItemType Directory | Out-Null
New-Item $export -ItemType Directory | Out-Null
$n=0
function Assert-Equal($Actual,$Expected,$Label) {
    if($Actual -cne $Expected){ throw ($Label+': expected ['+$Expected+'], got ['+$Actual+']') }
    $script:n++
}
try {
    Assert-Equal (Get-LoginFailureClass '账号或密码错误') 'CredentialRejected' 'Explicit credential failure'
    Assert-Equal (Get-LoginFailureClass '账号不存在') 'CredentialRejected' 'Explicit nonexistent account'
    Assert-Equal (Get-LoginFailureClass '密码不正确') 'CredentialRejected' 'Explicit wrong password'
    Assert-Equal (Get-LoginFailureClass 'IP already online') 'AlreadyOnline' 'Duplicate login is not a password failure'
    Assert-Equal (Get-LoginFailureClass '超过终端数量上限') 'DeviceLimit' 'Terminal limit is retryable'
    Assert-Equal (Get-LoginFailureClass '本账号暂停使用') 'AccountRestricted' 'Account restriction has its own classification'
    Assert-Equal (Get-LoginFailureClass '余额不足') 'AccountRestricted' 'Balance restriction'
    Assert-Equal (Get-LoginFailureClass '登录太频繁，请稍后重试') 'RateLimited' 'Rate limit has its own classification'
    Assert-Equal (Get-LoginFailureClass 'unrecognized server response') 'RetryableRejected' 'Unknown rejection never becomes invalid credentials'
    Assert-Equal (Get-LoginFailureClass '') 'RetryableRejected' 'Unavailable translator never becomes invalid credentials'
    Assert-Equal (ConvertFrom-PortalResponse ("dr1002({`n" + '"result":1,"uid":"fake"' + "`n});")).result 1 'Multiline JSONP is valid protocol data'
    $gb=[Text.Encoding]::GetEncoding('GB18030')
    Assert-Equal (ConvertFrom-PortalBytes ($gb.GetBytes('密码错误')) 'gb2312').Text '密码错误' 'Declared legacy Chinese encoding'
    Assert-Equal (ConvertFrom-PortalBytes ($gb.GetBytes('密码错误'))).Text '密码错误' 'Strict UTF8 failure falls back to GB18030'
    Assert-Equal (ConvertFrom-PortalBytes ([Text.Encoding]::UTF8.GetBytes('密码错误'))).Encoding 'utf-8' 'Valid UTF8 is preserved'

    $realCurl=(Get-Item function:Invoke-CurlCommand).ScriptBlock
    $crlf=[string][char]13+[char]10
    $script:WebReply=[pscustomobject]@{ ExitCode=0; Output=('HTTP/1.1 200 OK'+$crlf+'Content-Length: 0'+$crlf+$crlf+'BKQL_WEB:200|192.0.2.80|192.0.2.2'+$crlf) }
    $script:WebArguments=@()
    function Invoke-CurlCommand([string[]]$Arguments) { $script:WebArguments=$Arguments; return $script:WebReply }
    Assert-Equal (Invoke-IPv4WebProbe 'https://public.example/' '192.0.2.2') 'Online' 'Validated HTTPS success can prove IPv4 egress'
    Assert-Equal ($script:WebArguments -contains '--ipv4') $true 'HTTPS check explicitly selects IPv4'
    Assert-Equal ($script:WebArguments -contains '--insecure') $false 'Never bypass certificate verification'
    Assert-Equal ($script:WebArguments -contains '--location') $false 'Never follow the portal redirect'
    Assert-Equal $script:WebArguments[[Array]::IndexOf($script:WebArguments,'--interface')+1] '192.0.2.2' 'Bind HTTPS to the selected Wi-Fi address'
    $script:WebReply.Output='HTTP/1.1 200 OK'+$crlf+$crlf+'BKQL_WEB:200|192.0.2.60|192.0.2.2'+$crlf
    Assert-Equal (Invoke-IPv4WebProbe 'http://www.msftconnecttest.com/connecttest.txt' '192.0.2.2') 'HttpReachable' 'Campus-served NCSI HTTP response never proves public egress'
    $script:WebReply.Output='HTTP/1.1 302 Found'+$crlf+'Location: http://202.204.48.82/chkuser?url=PRIVATE_VALUE'+$crlf+$crlf+'BKQL_WEB:302|192.0.2.80|192.0.2.2'+$crlf
    Assert-Equal (Invoke-IPv4WebProbe 'http://public.example/' '192.0.2.2') 'CaptivePortal' 'Recognize a fresh known-campus portal redirect'
    $last=$script:ProbeDiagnostics[-1]
    Assert-Equal $last.GatewayHost '202.204.48.82' 'Record the actual redirecting campus node'
    Assert-Equal (($last | ConvertTo-Json -Compress).Contains('PRIVATE_VALUE')) $false 'Do not log redirected query strings'
    $script:WebReply.ExitCode=60
    Assert-Equal (Invoke-IPv4WebProbe 'https://public.example/' '192.0.2.2') 'TLS' 'Distinguish certificate failure from authentication'
    $script:WebReply.ExitCode=6
    Assert-Equal (Invoke-IPv4WebProbe 'https://public.example/') 'DNS' 'Retain DNS failure classification'
    $script:WebReply.ExitCode=0
    $script:WebReply.Output='HTTP/1.1 200 OK'+$crlf+$crlf+'BKQL_WEB:200|192.0.2.80|192.0.2.9'+$crlf
    Assert-Equal (Invoke-IPv4WebProbe 'https://public.example/' '192.0.2.2') 'ProbeError' 'A different source address cannot validate BKQL egress'
    Set-Item function:Invoke-CurlCommand $realCurl

    $realWeb=(Get-Item function:Invoke-IPv4WebProbe).ScriptBlock
    function Invoke-IPv4WebProbe { param($Uri,$Source=''); return $script:WebSequence.Dequeue() }
    foreach($case in @(
        @('HttpReachable','Online','Online'),
        @('HttpReachable','Unavailable','Online','Online'),
        @('CaptivePortal','CaptivePortal'),
        @('HttpReachable','TLS','TLS','TLS'),
        @('HttpReachable','DNS','DNS','DNS')
    )) {
        $script:WebSequence=New-Object Collections.Queue
        for($i=0;$i -lt $case.Count-1;$i++) { $script:WebSequence.Enqueue($case[$i]) }
        Assert-Equal (Test-Internet '192.0.2.2') $case[-1] 'Aggregate public HTTPS and independent portal evidence'
    }
    Set-Item function:Invoke-IPv4WebProbe $realWeb

    $script:ReplyMode='rejected'; $script:Calls=@()
    function Invoke-DirectHttp($Uri,$Body='',$TimeoutSeconds=5) {
        $script:Calls += [pscustomobject]@{ Uri=$Uri; HasBody=([bool]$Body) }
        if($Uri -match 'loadErrorPrompt') { return [pscustomobject]@{ Status=200; Text='dr1005({"result":1,"error_prompt_zh":"密码错误"});'; Error='' } }
        if($script:ReplyMode -eq 'no-code') { return [pscustomobject]@{ Status=200; Text='dr1004({"result":0,"msg":4});'; Error='' } }
        if($script:ReplyMode -eq 'echo-secret') { return [pscustomobject]@{ Status=200; Text='dr1004({"result":0,"msga":"FAKESECRET123"});'; Error='' } }
        return [pscustomobject]@{ Status=200; Text='dr1004({"result":0,"msg":4,"msga":"userid error1"});'; Error='' }
    }
    function Read-CampusCredential { return (New-Object Management.Automation.PSCredential('sample-user',(ConvertTo-SecureString 'FAKESECRET123' -AsPlainText -Force))) }
    Assert-Equal (Submit-CampusLogin '') 'CredentialRejected' 'Resolve msga via the error-prompt endpoint'
    Assert-Equal $script:LoginDiagnostics.ErrorCode 'userid error1' 'Persist public protocol code only'
    Assert-Equal $script:LoginDiagnostics.MsgCode '4' 'Preserve numeric protocol message code'
    Assert-Equal $script:Calls.Count 2 'Exactly one POST and one read-only error translation'
    Assert-Equal $script:Calls[0].HasBody $true 'Credentials remain in POST body'
    Assert-Equal ($script:Calls[0].Uri.Contains('upass')) $false 'Never move credentials to query string'
    $script:ReplyMode='no-code'; $script:Calls=@()
    Assert-Equal (Submit-CampusLogin '') 'RetryableRejected' 'A plain result zero does not permanently block credentials'
    Assert-Equal $script:Calls.Count 1 'Do not query translator without a public error code'
    $script:ReplyMode='echo-secret'; $script:Calls=@()
    Assert-Equal (Submit-CampusLogin '') 'RetryableRejected' 'A secret echo is not an error identifier'
    Assert-Equal $script:LoginDiagnostics.ErrorCode '' 'Do not persist echoed password'
    Assert-Equal $script:Calls.Count 1 'Do not copy an echoed secret to translator URL'

    Reset-CycleDiagnostics
    $script:WifiDiagnostic=[pscustomobject]@{ Name='WLAN'; Ssid='Example-Campus' }
    $script:RouteDiagnostic=[pscustomobject]@{ InterfaceIndex=5; SourceIP='192.0.2.2' }
    $script:LastConnectivity=[pscustomobject]@{ IPv4='Online'; Campus='Online' }
    $state=New-RecoveryState
    Write-DiagnosticRecord (Get-DiagnosticRecord $state 'Online')
    Write-DiagnosticRecord (Get-DiagnosticRecord $state 'Online')
    $records=@(Get-Content (Join-Path $script:DataDir 'diagnostics.jsonl'))
    Assert-Equal $records.Count 2 'Identical healthy rounds still produce diagnostic evidence'
    $record=$records[0] | ConvertFrom-Json
    Assert-Equal $record.Version '0.5.2' 'Record actual monitor version'
    Assert-Equal $record.Wifi.Ssid 'Example-Campus' 'Record observed SSID'
    Assert-Equal $record.Route.SourceIP '192.0.2.2' 'Record selected IPv4 path'
    Assert-Equal ($records[0].Contains('FAKESECRET123')) $false 'No test secret in diagnostic record'
    $script:LastMessage='Online'; $script:LastMessageAtUtc=[DateTime]::UtcNow.AddMinutes(-6)
    Write-Event 'Online'
    Assert-Equal @(Get-Content (Join-Path $script:DataDir 'reconnect.log')).Count 1 'Unchanged summary emits a bounded heartbeat'
    Write-Event 'Online'
    Assert-Equal @(Get-Content (Join-Path $script:DataDir 'reconnect.log')).Count 1 'Do not spam identical summaries inside heartbeat interval'

    # Export uses an explicit file allowlist, and does not call login/reconnect/save-state.
    Set-Content (Join-Path $script:DataDir 'account.json') '{"password":"NEVER_EXPORT_THIS"}'
    Set-Content (Join-Path $script:DataDir 'credential.machine') 'NEVER_EXPORT_THIS'
    Set-Content (Join-Path $script:DataDir 'BKQL-Reconnect.ps1') 'FAKE RUNTIME'
    Set-Content (Join-Path $script:DataDir 'state.json') '{"Version":"0.4.1","password":"NEVER_EXPORT_THIS","Failures":0}'
    function Assert-Administrator {}
    function Assert-MachineStore {}
    function Read-Settings { return [pscustomobject]@{ Ssid='Example-Campus'; Interface='WLAN'; Profile='Example-Campus'; IntervalSeconds=30; FailureThreshold=3; LoginCooldownSeconds=300 } }
    function Invoke-RecoveryCycle { param($Config,$State,[switch]$ReadOnly); if(-not $ReadOnly){throw 'diagnostic mutated network'}; return 'Online' }
    function Submit-CampusLogin { throw 'diagnostic submitted login' }
    function Connect-Bkql { throw 'diagnostic changed Wi-Fi' }
    function Test-Canary { param($Source); return 'Online' }
    function Get-PortalStatus { return 'Online' }
    function Save-State { throw 'diagnostic modified runtime state' }
    function Get-ScheduledTask { param($TaskName,$ErrorAction); return [pscustomobject]@{ TaskName=$TaskName; State='Running' } }
    function Get-ScheduledTaskInfo { param($TaskName,$ErrorAction); return [pscustomobject]@{ LastRunTime=[DateTime]::Now; LastTaskResult=267009 } }
    function Get-NetIPConfiguration { param($InterfaceAlias,$ErrorAction); return [pscustomobject]@{ InterfaceAlias=$InterfaceAlias; IPv4Address=@([pscustomobject]@{IPAddress='192.0.2.2'}); IPv4DefaultGateway=@([pscustomobject]@{NextHop='192.0.2.1'}) } }
    function Get-DnsClientServerAddress { param($InterfaceAlias,$AddressFamily,$ErrorAction); return [pscustomobject]@{ServerAddresses=@('192.0.2.1')} }
    $archive=Export-BootDiagnostics $export
    Assert-Equal (Test-Path $archive) $true 'Diagnostic archive is created'
    $unpack=Join-Path $export 'unpack'
    Expand-Archive $archive -DestinationPath $unpack
    $names=@(Get-ChildItem $unpack -File | Select-Object -ExpandProperty Name)
    Assert-Equal ($names -contains 'credential.machine') $false 'Encrypted credential excluded from export'
    Assert-Equal ($names -contains 'account.json') $false 'Plain credential excluded from export'
    Assert-Equal ($names -contains 'report.json') $true 'Include read-only report'
    $json=Get-Content (Join-Path $unpack 'report.json') -Raw
    Assert-Equal ($json.Contains('NEVER_EXPORT_THIS')) $false 'Unrecognized state/config fields cannot leak into report'
    Assert-Equal ($json.Contains('FAKESECRET123')) $false 'No decrypted test password in report'
    Assert-Equal (($json | ConvertFrom-Json).NoLoginSubmitted) $true 'Export reports its non-mutating boundary'
    Write-Host ('PASS: '+$script:n+' protocol/diagnostic assertions; no real campus requests or credentials.')
} finally { Remove-Item $script:DataDir -Recurse -Force }
