#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Menu', 'Setup', 'Check', 'Once', 'Run', 'Install', 'Uninstall')]
    [string]$Mode = 'Menu',
    [string]$CredentialFile = '',
    [switch]$Machine
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$script:MachineScope = [bool]$Machine
$folderKind = if ($script:MachineScope) { 'CommonApplicationData' } else { 'LocalApplicationData' }
$script:DataDir = Join-Path ([Environment]::GetFolderPath($folderKind)) 'BKQL-Reconnect'
$script:RuntimeSource = $PSCommandPath
$script:Portal = 'http://202.204.48.66'
$script:Version = '0.5.2'
$script:LastMessage = ''
$script:LastMessageAtUtc = [DateTime]::MinValue
$script:ErrorPortal = 'http://202.204.48.66:801'
$script:HttpDiagnostics = @()
$script:ProbeDiagnostics = @()
$script:AuthDiagnostics = $null
$script:LoginDiagnostics = $null
$script:VerificationDiagnostics = @()
$script:DiagnosticStage = 'Idle'
$script:WifiDiagnostic = $null
$script:RouteDiagnostic = $null
$script:PolicyDiagnostic = $null
$script:LastConnectivity = [pscustomobject]@{ IPv4 = 'NotChecked'; Campus = 'NotChecked' }

function Test-ConfiguredSsid([string]$Ssid) {
    return ($Ssid -ceq 'BKQL')
}

function Read-Settings {
    $path = Join-Path $script:DataDir 'config.json'
    if (-not (Test-Path $path)) { throw '请先执行 Setup，在本机配置校园账号和目标 Wi-Fi。' }
    $c = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not (Test-ConfiguredSsid $c.Ssid) -or [string]::IsNullOrWhiteSpace($c.Profile) -or
        $c.Profile -match '["\r\n]' -or [string]::IsNullOrWhiteSpace($c.Interface)) {
        throw '配置无效：SSID 必须精确为 BKQL，并指定实际 Wi-Fi 接口及已保存的配置名称。'
    }
    if ($c.IntervalSeconds -lt 15 -or $c.IntervalSeconds -gt 300 -or
        $c.FailureThreshold -lt 2 -or $c.FailureThreshold -gt 10 -or
        $c.LoginCooldownSeconds -lt 120 -or $c.LoginCooldownSeconds -gt 1800) {
        throw '检测间隔、连续失败次数或登录冷却时间不在允许范围。'
    }
    return $c
}

function Write-Event([string]$Message) {
    $now = [DateTime]::UtcNow
    if ($Message -eq $script:LastMessage -and ($now - $script:LastMessageAtUtc).TotalSeconds -lt 300) { return }
    $script:LastMessage = $Message
    $script:LastMessageAtUtc = $now
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    if (-not (Test-Path $script:DataDir)) { return }
    $path = Join-Path $script:DataDir 'reconnect.log'
    if ((Test-Path $path) -and (Get-Item $path).Length -gt 1MB) { Move-Item $path ($path + '.1') -Force }
    Add-Content $path $line -Encoding UTF8
}

function Reset-CycleDiagnostics {
    $script:HttpDiagnostics = @()
    $script:ProbeDiagnostics = @()
    $script:AuthDiagnostics = $null
    $script:LoginDiagnostics = $null
    $script:VerificationDiagnostics = @()
    $script:DiagnosticStage = 'Wifi'
    $script:PolicyDiagnostic=$null
    $script:WifiDiagnostic=$null; $script:RouteDiagnostic=$null
}

function Write-DiagnosticRecord($Record) {
    if (-not (Test-Path $script:DataDir)) { return }
    $path = Join-Path $script:DataDir 'diagnostics.jsonl'
    if ((Test-Path $path) -and (Get-Item $path).Length -ge 10MB) {
        for ($i=3; $i -ge 1; $i--) {
            if (Test-Path ($path + '.' + $i)) { Move-Item ($path + '.' + $i) ($path + '.' + ($i+1)) -Force }
        }
        Move-Item $path ($path + '.1') -Force
    }
    $Record | ConvertTo-Json -Depth 9 -Compress | Add-Content $path -Encoding UTF8
}

function Get-DiagnosticRecord($State, [string]$Status, [string]$ErrorType = '') {
    return [ordered]@{
        Time=(Get-Date).ToString('o'); Version=$script:Version; ProcessId=$PID
        Status=$Status; Stage=$script:DiagnosticStage; ErrorType=$ErrorType
        Wifi=$script:WifiDiagnostic; Route=$script:RouteDiagnostic; Policy=$script:PolicyDiagnostic
        IPv4=$script:LastConnectivity.IPv4; Campus=$script:LastConnectivity.Campus
        Failures=$State.Failures; LastLogin=$State.LastLogin
        CredentialBlocked=([bool]$State.BlockedCredentialStamp)
        Http=@($script:HttpDiagnostics); Probes=@($script:ProbeDiagnostics)
        Authentication=$script:AuthDiagnostics; Login=$script:LoginDiagnostics
        Verification=@($script:VerificationDiagnostics)
    }
}

function ConvertFrom-PortalBytes([byte[]]$Bytes, [string]$Charset = '') {
    if ($Charset) {
        try {
            $encoding=[Text.Encoding]::GetEncoding($Charset.Trim('"',"'"))
            return [pscustomobject]@{ Text=$encoding.GetString($Bytes); Encoding=$encoding.WebName }
        } catch { }
    }
    try {
        $utf8=New-Object Text.UTF8Encoding($false,$true)
        return [pscustomobject]@{ Text=$utf8.GetString($Bytes); Encoding='utf-8' }
    } catch {
        $gb=[Text.Encoding]::GetEncoding('GB18030')
        return [pscustomobject]@{ Text=$gb.GetString($Bytes); Encoding=$gb.WebName }
    }
}

function ConvertFrom-WlanText([string]$Text) {
    # Target PCs use Chinese or English Windows; SSID is read from the actual WLAN state, not NLA network names.
    $items = @()
    $current = $null
    foreach ($line in ($Text -split '\r?\n')) {
        if ($line -match '^\s*(?:Name|名称)\s*:\s*(.+?)\s*$') {
            if ($null -ne $current) { $items += [pscustomobject]$current }
            $current = @{ Name = $Matches[1]; Ssid = '' }
        } elseif ($null -ne $current -and $line -match '^\s*SSID\s*:\s*(.*?)\s*$') {
            $current.Ssid = $Matches[1]
        }
    }
    if ($null -ne $current) { $items += [pscustomobject]$current }
    return $items
}

function Invoke-NetshText([string[]]$Arguments) {
    # WinPS 5.1 can inherit a stale GBK decoder in UTF-8 remote terminals. Keep native output and decoding aligned.
    $encoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
        $text = (& netsh.exe @Arguments 2>&1 | Out-String)
        return [pscustomobject]@{ ExitCode=$LASTEXITCODE; Text=$text }
    } finally { [Console]::OutputEncoding = $encoding }
}

function Get-Wifi([string]$Interface) {
    $r = Invoke-NetshText @('wlan','show','interfaces')
    if ($r.ExitCode -ne 0) { throw '无法读取 WLAN 状态，请检查 Wi-Fi 无线电和 WLAN AutoConfig 服务。' }
    return @(ConvertFrom-WlanText $r.Text | Where-Object { $_.Name -eq $Interface }) | Select-Object -First 1
}

function Connect-Bkql($Config) {
    if (-not (Test-ConfiguredSsid $Config.Ssid)) { return $false }
    $null = & netsh.exe wlan connect ('name=' + $Config.Profile) 'ssid=BKQL' ('interface=' + $Config.Interface) 2>&1
    return ($LASTEXITCODE -eq 0)
}

function Test-PortalRoute([string]$Interface) {
    $adapter = Get-NetAdapter -Name $Interface -ErrorAction Stop
    $routes = @(Find-NetRoute -RemoteIPAddress '202.204.48.66' -ErrorAction Stop)
    $route = $routes | Select-Object -First 1
    $sourceIP=''; $nextHop=''
    foreach($entry in $routes) {
        if($entry.PSObject.Properties.Name -contains 'IPAddress') { $sourceIP=[string]$entry.IPAddress }
        if($entry.PSObject.Properties.Name -contains 'NextHop') { $nextHop=[string]$entry.NextHop }
    }
    $script:RouteDiagnostic=[pscustomobject]@{ Interface=$Interface; InterfaceIndex=$adapter.ifIndex; SelectedInterfaceIndex=$(if($null -ne $route){$route.InterfaceIndex}else{0}); SourceIP=$sourceIP; NextHop=$nextHop }
    return ($null -ne $route -and $route.InterfaceIndex -eq $adapter.ifIndex)
}

function Invoke-DirectHttp([string]$Uri, [string]$Body = '', [int]$TimeoutSeconds = 5) {
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $handler.UseCookies = $false
    $handler.AllowAutoRedirect = $false
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $client.MaxResponseContentBufferSize = 262144
    $client.DefaultRequestHeaders.CacheControl = New-Object Net.Http.Headers.CacheControlHeaderValue
    $client.DefaultRequestHeaders.CacheControl.NoCache = $true
    $client.DefaultRequestHeaders.CacheControl.NoStore = $true
    $response = $null; $content = $null
    $watch=[Diagnostics.Stopwatch]::StartNew()
    # Deliberately exclude query strings, request bodies, cookies and response bodies.
    $info=[ordered]@{ Host=([Uri]$Uri).Host; Port=([Uri]$Uri).Port; Path=([Uri]$Uri).AbsolutePath; Method=$(if($Body){'POST'}else{'GET'}); Status=0; Error=''; Milliseconds=0; Bytes=0; Encoding=''; ContentType=''; Redirect=$false }
    try {
        if ($Body) {
            $content = New-Object System.Net.Http.StringContent($Body, [Text.Encoding]::UTF8, 'application/x-www-form-urlencoded')
            $response = $client.PostAsync($Uri, $content).GetAwaiter().GetResult()
        } else { $response = $client.GetAsync($Uri).GetAwaiter().GetResult() }
        $info.Status=[int]$response.StatusCode
        $info.Redirect=($info.Status -ge 300 -and $info.Status -lt 400)
        $bytes=$response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $charset=''
        if ($null -ne $response.Content.Headers.ContentType) { $charset=[string]$response.Content.Headers.ContentType.CharSet; $info.ContentType=[string]$response.Content.Headers.ContentType.MediaType }
        $decoded=ConvertFrom-PortalBytes $bytes $charset
        $info.Bytes=$bytes.Length; $info.Encoding=$decoded.Encoding
        return [pscustomobject]@{ Status=$info.Status; Text=$decoded.Text; Error='' }
    } catch {
        $kind='Network'; $exception=$_.Exception
        while ($null -ne $exception) {
            if ($exception -is [Net.Sockets.SocketException] -and $exception.SocketErrorCode -in @('HostNotFound','NoData','TryAgain')) { $kind='DNS' }
            if ($exception -is [Security.Authentication.AuthenticationException]) { $kind='TLS' }
            if ($exception -is [Threading.Tasks.TaskCanceledException]) { $kind='Timeout' }
            $exception=$exception.InnerException
        }
        $info.Error=$kind
        return [pscustomobject]@{ Status=0; Text=''; Error=$kind }
    } finally {
        $watch.Stop(); $info.Milliseconds=$watch.ElapsedMilliseconds
        $script:HttpDiagnostics += [pscustomobject]$info
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $content) { $content.Dispose() }
        $client.Dispose()
    }
}

function ConvertFrom-PortalResponse([string]$Text) {
    $body = $Text.Trim()
    if ($body -match '(?s)^\w+\s*\(\s*(\{.*\})\s*\)\s*;?\s*$') { $body = $Matches[1] }
    try {
        $value = $body | ConvertFrom-Json
        if ($null -eq $value -or -not ($value.PSObject.Properties.Name -contains 'result')) { return $null }
        return $value
    } catch { return $null }
}

function Get-PortalStatus {
    $nonce=([DateTime]::UtcNow.Ticks % 9000 + 1000).ToString()
    $r=Invoke-DirectHttp ($script:Portal + '/drcom/chkstatus?callback=dr1002&jsVersion=4.1&v=' + $nonce + '&lang=zh')
    $state='Unknown'; $result=''; $uidPresent=$false; $fields=@()
    if ($r.Status -eq 200) {
        $v=ConvertFrom-PortalResponse $r.Text
        if ($null -ne $v) {
            $result=$(if([string]$v.result -in @('0','1','ok')){[string]$v.result}else{'Unrecognized'})
            $names=@($v.PSObject.Properties.Name)
            $fields=@($names | Where-Object { $_ -in @('result','uid','msg','msga','timeonline','flow','fee','v4ip','v6ip') })
            $uidPresent=($names -contains 'uid' -and -not [string]::IsNullOrWhiteSpace([string]$v.uid))
            if ($result -in @('1','ok') -and $uidPresent) { $state='Online' }
            elseif ($result -eq '0') { $state='Offline' }
        }
    }
    $script:AuthDiagnostics=[pscustomobject]@{ State=$state; HttpStatus=$r.Status; Result=$result; UidPresent=$uidPresent; Fields=$fields }
    return $state
}

function Get-PortalErrorPrompt([string]$Code) {
    # Error codes are public protocol identifiers, never account data.
    if ($Code -notmatch '^[A-Za-z0-9 _./:-]{1,80}$') { return '' }
    $r=Invoke-DirectHttp ($script:ErrorPortal + '/eportal/portal/err_code/loadErrorPrompt?callback=dr1005&error_code=' + [Uri]::EscapeDataString($Code) + '&jsVersion=4.1&v=' + ([DateTime]::UtcNow.Ticks % 9000 + 1000) + '&lang=zh')
    if ($r.Status -ne 200) { return '' }
    $v=ConvertFrom-PortalResponse $r.Text
    if ($null -eq $v -or [string]$v.result -notin @('1','ok')) { return '' }
    foreach ($name in @('error_prompt_zh','error_prompt_en')) {
        if ($v.PSObject.Properties.Name -contains $name -and $v.$name -is [string] -and $v.$name.Length -le 512 -and $v.$name) { return $v.$name }
    }
    return ''
}

function Get-LoginFailureClass([string]$Message) {
    if ($Message -match '(?i)already.{0,24}(online|login)|已经?登录|已经?在线|重复登录') { return 'AlreadyOnline' }
    if ($Message -match '(?i)(密码|口令).{0,16}(错误|不正确|无效)|(错误|无效).{0,12}(密码|口令)|password.{0,20}(wrong|error|invalid|incorrect)|(wrong|invalid|incorrect).{0,12}password|用户.{0,8}不存在|账号.{0,8}不存在|user.{0,12}not exist') { return 'CredentialRejected' }
    if ($Message -match '(?i)(终端|设备|连接|用户).{0,16}(上限|超限|过多)|超过.{0,12}(终端|设备|连接|用户)|max.{0,15}(session|device)|too many.{0,12}(session|device)') { return 'DeviceLimit' }
    if ($Message -match '(?i)余额|欠费|停用|暂停使用|到期|过期|expired|disabled|insufficient|suspended') { return 'AccountRestricted' }
    if ($Message -match '(?i)频繁|稍后|繁忙|too many|rate.limit|busy|try again') { return 'RateLimited' }
    return 'RetryableRejected'
}

function Get-PortalPageEvidence {
    $r=Invoke-DirectHttp ($script:Portal + '/')
    # The legacy page exposes uid, but never export it or treat a page alone as proof of successful login.
    return [pscustomobject]@{
        HttpStatus=$r.Status
        UidPresent=($r.Status -eq 200 -and $r.Text -match ";\s*uid\s*=\s*'[^']+'")
        LoginFormPresent=($r.Status -eq 200 -and $r.Text -match 'DDDDD' -and $r.Text -match 'upass')
        DrcomMarker=($r.Text -match 'drcom|Dr\.COM')
    }
}

function Get-CurlExecutable { return (Join-Path ([Environment]::SystemDirectory) 'curl.exe') }

function Invoke-CurlCommand([string[]]$Arguments) {
    $tool = Get-CurlExecutable
    if (-not (Test-Path -LiteralPath $tool)) { return [pscustomobject]@{ ExitCode = -1; Output = '' } }
    try {
        $text = & $tool @Arguments 2>$null | Out-String
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $text }
    } catch { return [pscustomobject]@{ ExitCode = -1; Output = '' } }
}

function Invoke-FamilyProbe($Probe, [ValidateSet('IPv4','IPv6')][string]$Family, [string]$Source = '', [string]$Resolved = '', [int]$TimeoutSeconds = 6) {
    $probeState='ProbeError'; $probeStatus=0; $remote=$null; $local=$null; $r=$null
    $watch=[Diagnostics.Stopwatch]::StartNew()
    try {
    $familyFlag = if ($Family -eq 'IPv6') { '--ipv6' } else { '--ipv4' }
    $arguments = @('--disable', '--silent', '--noproxy', '*', $familyFlag,
        '--connect-timeout', '4', '--max-time', [string]$TimeoutSeconds, '--max-filesize', '4096',
        '--write-out', '\nBKQL_PROBE:%{http_code}|%{remote_ip}|%{local_ip}\n')
    if ($Source) { $arguments += @('--interface', $Source) }
    if ($Resolved) {
        $uri = [Uri]$Probe.Uri
        $address = if ($Resolved.Contains(':')) { '[' + $Resolved + ']' } else { $Resolved }
        $arguments += @('--resolve', ('{0}:{1}:{2}' -f $uri.DnsSafeHost, $uri.Port, $address))
    }
    $arguments += @('--url', $Probe.Uri)
    $r = Invoke-CurlCommand $arguments
    if ($r.ExitCode -eq 6) { $probeState='DNS'; return $probeState }
    if ($r.ExitCode -in @(-1, 1, 2, 3, 4, 45)) { $probeState='ProbeError'; return $probeState }
    if ($r.ExitCode -ne 0) { $probeState='Unavailable'; return $probeState }
    if ($r.Output -notmatch '(?s)^(.*)\r?\nBKQL_PROBE:(\d{3})\|([^|\r\n]+)\|([^|\r\n]+)\s*$') { $probeState='ProbeError'; return $probeState }
    $body = $Matches[1].Trim(); $status = [int]$Matches[2]; $probeStatus=$status
    $remote = $null; $local = $null
    if (-not [Net.IPAddress]::TryParse($Matches[3], [ref]$remote) -or -not [Net.IPAddress]::TryParse($Matches[4], [ref]$local)) { $probeState='ProbeError'; return $probeState }
    $af = if ($Family -eq 'IPv6') { [Net.Sockets.AddressFamily]::InterNetworkV6 } else { [Net.Sockets.AddressFamily]::InterNetwork }
    if ($remote.AddressFamily -ne $af -or $local.AddressFamily -ne $af -or $remote.IsIPv4MappedToIPv6 -or $local.IsIPv4MappedToIPv6) { $probeState='ProbeError'; return $probeState }
    if ($Source -and -not $local.Equals([Net.IPAddress]::Parse($Source))) { $probeState='ProbeError'; return $probeState }
    if ($status -ne $Probe.Status) { $probeState='Unavailable'; return $probeState }
    if ($Probe.Kind -eq 'Text' -and $body -ceq 'Microsoft Connect Test') { $probeState='Online'; return $probeState }
    if ($Probe.Kind -eq 'Empty' -and -not $body) { $probeState='Online'; return $probeState }
    if ($Probe.Kind -eq 'Address') {
        $echo = $null
        if ([Net.IPAddress]::TryParse($body, [ref]$echo) -and $echo.AddressFamily -eq $af -and -not $echo.IsIPv4MappedToIPv6) { $probeState='Online'; return $probeState }
    }
    $probeState='Unavailable'; return $probeState
    } finally {
        $watch.Stop()
        $script:ProbeDiagnostics += [pscustomobject]@{
            Uri=$Probe.Uri; Family=$Family; Source=$Source; State=$probeState
            ExitCode=$(if($null -ne $r){$r.ExitCode}else{-1})
            HttpStatus=$probeStatus; Milliseconds=$watch.ElapsedMilliseconds
            LocalIP=$(if($null -ne $local){$local.ToString()}else{''})
            RemoteIP=$(if($null -ne $remote){$remote.ToString()}else{''})
        }
    }

}

function Test-Canary([string]$Source = '') {
    # Explicit IPv4: a working IPv6 path must not conceal a failed IPv4 check, or vice versa.
    $a = Invoke-FamilyProbe ([pscustomobject]@{ Uri='http://www.msftconnecttest.com/connecttest.txt'; Status=200; Kind='Text' }) 'IPv4' $Source
    if ($a -eq 'Online') { return 'Online' }
    $b = Invoke-FamilyProbe ([pscustomobject]@{ Uri='http://connectivitycheck.gstatic.com/generate_204'; Status=204; Kind='Empty' }) 'IPv4' $Source
    if ($b -eq 'Online') { return 'Online' }
    if ($a -eq 'ProbeError' -or $b -eq 'ProbeError') { return 'ProbeError' }
    if ($a -eq 'DNS' -and $b -eq 'DNS') { return 'DNS' }
    return 'Unavailable'
}

function Invoke-IPv4WebProbe([string]$Uri, [string]$Source = '') {
    $state='ProbeError'; $status=0; $remote=$null; $local=$null; $r=$null; $gateway=''
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $url=[Uri]$Uri
    try {
        if($url.Scheme -notin @('http','https') -or $url.UserInfo) { return $state }
        $arguments=@('--disable','--silent','--noproxy','*','--ipv4','--head',
            '--connect-timeout','4','--max-time','6',
            '--write-out','\nBKQL_WEB:%{http_code}|%{remote_ip}|%{local_ip}\n')
        if($Source) { $arguments+=@('--interface',$Source) }
        $arguments+=@('--url',$Uri)
        $r=Invoke-CurlCommand $arguments
        if($r.ExitCode -eq 6) { $state='DNS'; return $state }
        if($r.ExitCode -eq 60) { $state='TLS'; return $state }
        if($r.ExitCode -in @(-1,1,2,3,4,45,58,77)) { return $state }
        if($r.ExitCode -ne 0) { $state='Unavailable'; return $state }
        if($r.Output -notmatch '(?s)^(.*)\r?\nBKQL_WEB:(\d{3})\|([^|\r\n]+)\|([^|\r\n]+)\s*$') { return $state }
        $headers=$Matches[1]; $status=[int]$Matches[2]
        if(-not [Net.IPAddress]::TryParse($Matches[3],[ref]$remote) -or -not [Net.IPAddress]::TryParse($Matches[4],[ref]$local)) { return $state }
        if($remote.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or $local.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { return $state }
        if($Source -and -not $local.Equals([Net.IPAddress]::Parse($Source))) { return $state }
        if($status -in @(301,302,303,307,308) -and $headers -match '(?im)^Location:\s*(.+?)\s*$') {
            $location=$null
            if([Uri]::TryCreate($url,$Matches[1],[ref]$location) -and $location.Host -in @('202.204.48.66','202.204.48.82','222.199.222.14','login.ustb.edu.cn')) {
                $gateway=$location.Host
                $state='CaptivePortal'; return $state
            }
        }
        if($status -ge 200 -and $status -lt 400) {
            # Only a validated HTTPS connection counts as public connectivity.
            # Plain HTTP and NCSI replies can be served by the campus network.
            $state=if($url.Scheme -eq 'https'){'Online'}else{'HttpReachable'}
            return $state
        }
        $state='Unavailable'; return $state
    } finally {
        $watch.Stop()
        $script:ProbeDiagnostics += [pscustomobject]@{
            Uri=$url.GetLeftPart([UriPartial]::Path); Role=$(if($url.Scheme -eq 'https'){'PublicHttps'}else{'PortalRedirectCheck'})
            Family='IPv4'; Source=$Source; State=$state; HttpStatus=$status
            ExitCode=$(if($null -ne $r){$r.ExitCode}else{-1}); Milliseconds=$watch.ElapsedMilliseconds
            LocalIP=$(if($null -ne $local){$local.ToString()}else{''})
            RemoteIP=$(if($null -ne $remote){$remote.ToString()}else{''})
            GatewayHost=$gateway; CertificateValidated=($url.Scheme -eq 'https' -and $state -eq 'Online')
        }
    }
}

function Test-Internet([string]$Source = '') {
    $redirect=Invoke-IPv4WebProbe 'http://www.baidu.com/' $Source
    if($redirect -eq 'CaptivePortal') { return 'CaptivePortal' }
    $a=Invoke-IPv4WebProbe 'https://www.baidu.com/' $Source
    if($a -eq 'Online' -or $a -eq 'CaptivePortal') { return $a }
    $b=Invoke-IPv4WebProbe 'https://www.qq.com/' $Source
    if($b -eq 'Online' -or $b -eq 'CaptivePortal') { return $b }
    if($a -eq 'ProbeError' -or $b -eq 'ProbeError') { return 'ProbeError' }
    if($a -eq 'TLS' -or $b -eq 'TLS') { return 'TLS' }
    if($a -eq 'DNS' -and $b -eq 'DNS') { return 'DNS' }
    return 'Unavailable'
}

function Get-IPv6Source($Config) {
    $adapter = Get-NetAdapter -Name $Config.Interface -ErrorAction Stop
    $addresses = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue | Where-Object {
        $_.AddressState -eq 'Preferred' -and -not $_.SkipAsSource -and
        (([Net.IPAddress]::Parse($_.IPAddress).GetAddressBytes()[0] -band 224) -eq 32)
    })
    if ($addresses.Count -eq 0) { return [pscustomobject]@{ State='NoAddress'; Source='' } }
    try {
        $route = @(Find-NetRoute -RemoteIPAddress '2400:3200::1' -ErrorAction Stop)
        $selected = $route | Where-Object { $_.PSObject.Properties.Name -contains 'IPAddress' } | Select-Object -First 1
        if ($null -eq $selected) { return [pscustomobject]@{ State='NoRoute'; Source='' } }
        if ($selected.InterfaceIndex -ne $adapter.ifIndex) { return [pscustomobject]@{ State='WrongRoute'; Source='' } }
        $match = $addresses | Where-Object { ([Net.IPAddress]::Parse($_.IPAddress)).Equals([Net.IPAddress]::Parse($selected.IPAddress)) } | Select-Object -First 1
        if ($null -eq $match) { return [pscustomobject]@{ State='NoAddress'; Source='' } }
        return [pscustomobject]@{ State='Ready'; Source=$match.IPAddress }
    } catch { return [pscustomobject]@{ State='NoRoute'; Source='' } }
}

function Resolve-PublicIPv6([string]$Name) {
    try {
        $records = Resolve-DnsName -Name $Name -Type AAAA -Server '223.5.5.5' -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop
        foreach ($record in $records) {
            if ($record.PSObject.Properties.Name -contains 'IPAddress') {
                $ip = $null
                if ([Net.IPAddress]::TryParse($record.IPAddress, [ref]$ip) -and
                    $ip.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6 -and
                    (($ip.GetAddressBytes()[0] -band 224) -eq 32)) { return $ip.ToString() }
            }
        }
    } catch { }
    return ''
}

function Test-IPv6Internet($Config) {
    $source = Get-IPv6Source $Config
    if ($source.State -ne 'Ready') { return [pscustomobject]@{ State=$source.State; Source=''; DnsFallback=$false } }
    $timeout = 6
    if ($Config.PSObject.Properties.Name -contains 'IPv6ProbeTimeoutSeconds') { $timeout = $Config.IPv6ProbeTimeoutSeconds }
    $results = @(); $usedFallback = $false
    $probes = @(
        [pscustomobject]@{ Uri='http://ipv6.icanhazip.com/'; Status=200; Kind='Address' },
        [pscustomobject]@{ Uri='http://ipv6.msftconnecttest.com/connecttest.txt'; Status=200; Kind='Text' }
    )
    foreach ($probe in $probes) {
        $result = Invoke-FamilyProbe $probe 'IPv6' $source.Source '' $timeout
        if ($result -eq 'DNS') {
            $resolved = Resolve-PublicIPv6 ([Uri]$probe.Uri).DnsSafeHost
            if ($resolved) { $usedFallback = $true; $result = Invoke-FamilyProbe $probe 'IPv6' $source.Source $resolved $timeout }
        }
        if ($result -eq 'Online') { return [pscustomobject]@{ State='Online'; Source=$source.Source; DnsFallback=$usedFallback } }
        $results += $result
    }
    $state = 'Unavailable'
    if ($results -contains 'ProbeError') { $state = 'ProbeError' }
    elseif ($results -contains 'DNS') { $state = 'DNS' }
    return [pscustomobject]@{ State=$state; Source=$source.Source; DnsFallback=$usedFallback }
}

function ConvertTo-LoginForm($Credential, [string]$Ipv6) {
    $fields = [ordered]@{
        callback = 'dr1004'; DDDDD = $Credential.UserName
        upass = $Credential.GetNetworkCredential().Password
        '0MKKey' = '123456'; R1 = '0'; R2 = ''; R3 = '0'; R6 = '0'; para = '00'
        v6ip = $Ipv6; terminal_type = '1'; lang = 'zh-cn'; jsVersion = '4.1'; v = '9517'
    }
    return (($fields.GetEnumerator() | ForEach-Object {
        [Uri]::EscapeDataString([string]$_.Key) + '=' + [Uri]::EscapeDataString([string]$_.Value)
    }) -join '&')
}

function Get-CredentialPath {
    $file = if ($script:MachineScope) { 'credential.machine' } else { 'credential.xml' }
    return (Join-Path $script:DataDir $file)
}

function Read-ExternalCredential([string]$Path) {
    if ($Path.StartsWith('\\')) { throw '请使用本地 JSON 文件，不使用网络共享路径。' }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($item.PSIsContainer -or $item.Extension -ine '.json' -or $item.Length -gt 16KB) { throw '账号文件必须为不超过 16 KiB 的本地 JSON 文件。' }
    try { $data = Get-Content -LiteralPath $item.FullName -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { throw '账号 JSON 无法解析，请检查格式；文件内容不会写入日志。' }
    if ($null -eq $data -or -not ($data.PSObject.Properties.Name -contains 'username') -or
        -not ($data.PSObject.Properties.Name -contains 'password') -or
        $data.username -isnot [string] -or $data.password -isnot [string] -or
        [string]::IsNullOrWhiteSpace($data.username) -or [string]::IsNullOrEmpty($data.password) -or
        $data.username -match '[\r\n]' -or $data.username -eq 'YOUR_USTB_ACCOUNT' -or $data.password -eq 'YOUR_USTB_PASSWORD') {
        throw '账号文件需要非空字符串 username 和 password；请先替换模板占位值。'
    }
    return (New-Object Management.Automation.PSCredential($data.username.Trim(), (ConvertTo-SecureString $data.password -AsPlainText -Force)))
}

function Assert-MachineStore {
    $root = Get-Item -LiteralPath $script:DataDir -ErrorAction Stop
    if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '开机运行目录不是受支持的本地普通目录。' }
    $acl = Get-Acl -LiteralPath $script:DataDir
    $allowed = @('S-1-5-18', 'S-1-5-32-544')
    if (-not $acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $allowed) { throw '开机运行目录权限不符合要求，未使用该目录。' }
    $items = @($root) + @(Get-ChildItem -LiteralPath $script:DataDir -Force -Recurse)
    foreach ($item in $items) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '开机运行目录中存在链接，未使用该目录。' }
        $security = Get-Acl -LiteralPath $item.FullName
        if ($security.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $allowed) { throw '开机运行文件所有者不符合要求。' }
        $rules = @($security.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
        $full = @{}
        foreach ($rule in $rules) {
            if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or $rule.IdentityReference.Value -notin $allowed) {
                throw '开机运行文件存在非预期访问权限，未使用该文件。'
            }
            if (($rule.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -eq [Security.AccessControl.FileSystemRights]::FullControl) { $full[$rule.IdentityReference.Value] = $true }
        }
        if (-not $full.ContainsKey('S-1-5-18') -or -not $full.ContainsKey('S-1-5-32-544')) { throw '开机文件缺少 SYSTEM/管理员完整权限，未使用该文件。' }
    }
}

function Protect-MachineBytes([byte[]]$Bytes) {
    Add-Type -AssemblyName System.Security
    return ,([Security.Cryptography.ProtectedData]::Protect($Bytes, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine))
}

function Unprotect-MachineBytes([byte[]]$Bytes) {
    Add-Type -AssemblyName System.Security
    return ,([Security.Cryptography.ProtectedData]::Unprotect($Bytes, $null, [Security.Cryptography.DataProtectionScope]::LocalMachine))
}

function Write-CampusCredential($Credential) {
    $path = Get-CredentialPath
    if ($script:MachineScope) {
        Assert-MachineStore
        $plain = [Text.Encoding]::UTF8.GetBytes((@{ username = $Credential.UserName; password = $Credential.GetNetworkCredential().Password } | ConvertTo-Json -Compress))
        try { [IO.File]::WriteAllBytes(($path + '.new'), (Protect-MachineBytes $plain)) }
        finally { [Array]::Clear($plain, 0, $plain.Length) }
    } else { $Credential | Export-Clixml ($path + '.new') -Encoding UTF8 }
    if (Test-Path $path) { Copy-Item $path ($path + '.previous') -Force }
    Move-Item ($path + '.new') $path -Force
    try {
        $verified = Read-CampusCredential
        if ($verified.UserName -cne $Credential.UserName -or
            $verified.GetNetworkCredential().Password -cne $Credential.GetNetworkCredential().Password) { throw 'CredentialMismatch' }
    } catch {
        if (Test-Path ($path + '.previous')) { Copy-Item ($path + '.previous') $path -Force }
        throw '凭据写入后回读失败；如存在上一份加密凭据已恢复。未提交校园登录。'
    }
}

function Read-CampusCredential {
    $path = Get-CredentialPath
    if (-not $script:MachineScope) { return (Import-Clixml $path) }
    Assert-MachineStore
    $plain = Unprotect-MachineBytes ([IO.File]::ReadAllBytes($path))
    try {
        $data = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
        return (New-Object Management.Automation.PSCredential($data.username, (ConvertTo-SecureString $data.password -AsPlainText -Force)))
    } finally { [Array]::Clear($plain, 0, $plain.Length) }
}

function Submit-CampusLogin([string]$Ipv6 = '') {
    $credential=Read-CampusCredential
    if ($credential -isnot [Management.Automation.PSCredential]) { throw '本机凭据无效，请重新 Setup。' }
    if (-not $PSBoundParameters.ContainsKey('Ipv6')) {
        $probe=Invoke-DirectHttp 'http://cippv6.ustb.edu.cn/get_ip.php' '' 4
        if ($probe.Status -eq 200 -and $probe.Text -match "gIpV6Addr\s*=\s*'([0-9a-fA-F:]+)'") {
            $parsed=$null
            if ([Net.IPAddress]::TryParse($Matches[1],[ref]$parsed) -and $parsed.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) { $Ipv6=$parsed.ToString() }
        }
    }
    $form=ConvertTo-LoginForm $credential $Ipv6
    $script:LoginDiagnostics=[pscustomobject]@{ Method='POST'; HttpStatus=0; Result=''; MsgCode=''; ErrorCode=''; Class='Unavailable' }
    try {
        $r=Invoke-DirectHttp ($script:Portal + '/drcom/login') $form 8
        $script:LoginDiagnostics.HttpStatus=$r.Status
        if ($r.Status -ne 200) { return 'Unavailable' }
        $v=ConvertFrom-PortalResponse $r.Text
        if ($null -eq $v) { $script:LoginDiagnostics.Class='ProtocolChanged'; return 'ProtocolChanged' }
        $script:LoginDiagnostics.Result=$(if([string]$v.result -in @('0','1','ok')){[string]$v.result}else{'Unrecognized'})
        if($v.PSObject.Properties.Name -contains 'msg' -and [string]$v.msg -match '^[0-9]{1,12}$' -and [string]$v.msg -cne $credential.UserName -and [string]$v.msg -cne $credential.GetNetworkCredential().Password) { $script:LoginDiagnostics.MsgCode=[string]$v.msg }
        if ([string]$v.result -in @('1','ok')) { $script:LoginDiagnostics.Class='Accepted'; return 'Accepted' }
        if ([string]$v.result -ne '0') { $script:LoginDiagnostics.Class='ProtocolChanged'; return 'ProtocolChanged' }
        $code=''
        if ($v.PSObject.Properties.Name -contains 'msga' -and $v.msga -is [string] -and $v.msga -match '^[A-Za-z0-9 _./:-]{1,80}$') {
            $candidate=[string]$v.msga
            # A server could echo secrets; do not move them into a URL or diagnostic field.
            if (-not $candidate.Contains($credential.UserName) -and -not $candidate.Contains($credential.GetNetworkCredential().Password)) { $code=$candidate }
        }
        $script:LoginDiagnostics.ErrorCode=$code
        $prompt=Get-PortalErrorPrompt $code
        $class=Get-LoginFailureClass $prompt
        $script:LoginDiagnostics.Class=$class
        return $class
    } finally { $form=$null; $credential=$null }
}

function New-RecoveryState {
    return @{ Failures = 0; LastWifi = ''; LastLogin = ''; BlockedCredentialStamp = '' }
}

function Test-Cooldown([string]$Timestamp, [int]$Seconds) {
    if (-not $Timestamp) { return $true }
    return (([DateTime]::UtcNow - [DateTime]::Parse($Timestamp).ToUniversalTime()).TotalSeconds -ge $Seconds)
}

function Read-Connectivity($Config) {
    $script:DiagnosticStage='Authentication'
    $campus=Get-PortalStatus
    if ($campus -eq 'Offline') {
        $script:LastConnectivity=[pscustomobject]@{ IPv4='NotChecked'; Campus='Offline' }
        return 'Unauthenticated'
    }
    $script:DiagnosticStage='IPv4Probe'
    $sourceIP=''
    if($null -ne $script:RouteDiagnostic -and $script:RouteDiagnostic.PSObject.Properties.Name -contains 'SourceIP') { $sourceIP=$script:RouteDiagnostic.SourceIP }
    $v4=Test-Internet $sourceIP
    $script:LastConnectivity=[pscustomobject]@{ IPv4=$v4; Campus=$campus }
    if ($campus -eq 'Offline' -or $v4 -eq 'CaptivePortal') { return 'Unauthenticated' }
    if ($campus -eq 'Unknown' -and $v4 -eq 'Online') { return 'AuthenticationUnknown' }
    return $v4
}

function Format-ConnectivityStatus([string]$Status) {
    return ('{0}; IPv4={1}; Campus={2}' -f $Status, $script:LastConnectivity.IPv4, $script:LastConnectivity.Campus)
}

function Invoke-RecoveryCycle($Config, [hashtable]$State, [switch]$ReadOnly) {
    Reset-CycleDiagnostics
    $script:PolicyDiagnostic=[pscustomobject]@{ IntervalSeconds=$(if($Config.PSObject.Properties.Name -contains 'IntervalSeconds'){$Config.IntervalSeconds}else{30}); FailureThreshold=$Config.FailureThreshold; LoginCooldownSeconds=$Config.LoginCooldownSeconds }
    $script:WifiDiagnostic=$null; $script:RouteDiagnostic=$null
    $script:LastConnectivity = [pscustomobject]@{ IPv4='NotChecked'; Campus='NotChecked' }
    if (-not (Test-ConfiguredSsid $Config.Ssid)) { $State.Failures=0; return 'OtherWifi' }
    $wifi = Get-Wifi $Config.Interface
    $script:WifiDiagnostic=$wifi
    if ($null -eq $wifi) { $State.Failures=0; return 'WifiUnavailable' }
    if ($wifi.Ssid -and $wifi.Ssid -cne $Config.Ssid) { $State.Failures=0; return 'OtherWifi' }
    if (-not $wifi.Ssid) {
        $State.Failures=0
        if ($ReadOnly) { return 'WifiDisconnected' }
        if (Test-Cooldown $State.LastWifi 60) {
            $State.LastWifi = [DateTime]::UtcNow.ToString('o')
            if (Connect-Bkql $Config) { return 'WifiConnectRequested' }
            return 'WifiConnectFailed'
        }
        return 'WifiWaiting'
    }
    $script:DiagnosticStage='Route'
    if (-not (Test-PortalRoute $Config.Interface)) { $State.Failures=0; return 'WrongRoute' }
    $internet = Read-Connectivity $Config
    if ($internet -eq 'Online') { $State.Failures=0; return 'Online' }
    if ($internet -eq 'AuthenticationUnknown') { $State.Failures=0; return 'CampusStatusUnknown' }
    if ($internet -eq 'TLS') { $State.Failures=0; return 'IPv4TlsError' }
    if ($internet -eq 'ProbeError') { $State.Failures=0; return 'IPv4ProbeError' }
    $State.Failures++
    if ($ReadOnly) {
        if ($script:LastConnectivity.IPv4 -eq 'CaptivePortal') { return 'CaptivePortal' }
        if ($internet -eq 'Unauthenticated') { return 'CampusOffline' }
        return 'IPv4Unavailable'
    }
    if ($State.Failures -lt $Config.FailureThreshold) {
        if ($internet -eq 'Unauthenticated') { return 'ConfirmingCampusOffline' }
        return 'ConfirmingIPv4Failure'
    }
    $stamp = (Get-Item (Get-CredentialPath)).LastWriteTimeUtc.ToString('o')
    if ($State.BlockedCredentialStamp -eq $stamp) { return 'LoginBlocked' }
    if (-not (Test-Cooldown $State.LastLogin $Config.LoginCooldownSeconds)) { return 'LoginCooldown' }
    $wifi = Get-Wifi $Config.Interface
    if ($null -eq $wifi -or $wifi.Ssid -cne $Config.Ssid -or -not (Test-PortalRoute $Config.Interface)) {
        $State.Failures=0
        return 'NetworkChanged'
    }
    $State.LastLogin = [DateTime]::UtcNow.ToString('o')
    Write-Event (Format-ConnectivityStatus 'LoginAttempt')
    # Read only local routing. Missing IPv6 must never block IPv4 recovery.
    $loginIpv6=''; $sourceState='SourceLookupError'
    try {
        $source=Get-IPv6Source $Config
        $sourceState=$source.State
        if ($source.State -eq 'Ready') { $loginIpv6=$source.Source }
    } catch { }
    $script:DiagnosticStage='LoginPost'
    $result = Submit-CampusLogin $loginIpv6
    if ($null -ne $script:LoginDiagnostics) {
        $script:LoginDiagnostics | Add-Member NoteProperty IPv6SourceState $sourceState -Force
        $script:LoginDiagnostics | Add-Member NoteProperty IPv6Address $loginIpv6 -Force
    }
    # One POST, then bounded repeated observation: allow the authentication plane to settle.
    $verified='Unavailable'
    foreach ($delay in @(2,3,5)) {
        Start-Sleep -Seconds $delay
        $script:DiagnosticStage='PostLoginVerification'
        $verified=Read-Connectivity $Config
        $script:DiagnosticStage='PostLoginVerification'
        $script:VerificationDiagnostics += [pscustomobject]@{ AfterWaitSeconds=$delay; IPv4=$script:LastConnectivity.IPv4; Campus=$script:LastConnectivity.Campus }
        if ($verified -eq 'Online' -and $script:LastConnectivity.Campus -eq 'Online') {
            $State.Failures=0; $State.BlockedCredentialStamp=''
            return 'Recovered'
        }
    }
    if ($result -eq 'CredentialRejected') {
        $State.BlockedCredentialStamp=$stamp
        return 'LoginRejected'
    }
    if ($result -ne 'Accepted') { return ('Login' + $result) }
    if ($script:LastConnectivity.IPv4 -eq 'CaptivePortal') { return 'CaptivePortalStillPresent' }
    if ($verified -eq 'Unauthenticated') { return 'CampusStillOffline' }
    if ($script:LastConnectivity.Campus -ne 'Online') { return 'CampusStatusUnknown' }
    return 'IPv4StillUnavailable'

}

function Save-State($State, [string]$Status = '') {
    $snapshot = @{} + $State
    $snapshot.Version = $script:Version
    $snapshot.CheckedAtUtc = [DateTime]::UtcNow.ToString('o')
    $snapshot.Status = $Status
    $snapshot.IPv4 = $script:LastConnectivity.IPv4
    $snapshot.Campus = $script:LastConnectivity.Campus
    $path=Join-Path $script:DataDir 'state.json'
    $snapshot | ConvertTo-Json | Set-Content ($path + '.new') -Encoding UTF8
    Move-Item ($path + '.new') $path -Force
}

function Read-State {
    $state = New-RecoveryState
    $path = Join-Path $script:DataDir 'state.json'
    if (Test-Path $path) {
        try {
            $saved = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($key in @($state.Keys)) {
                if ($saved.PSObject.Properties.Name -contains $key) {
                    $value = $saved.$key
                    if ($value -is [DateTime]) { $value = $value.ToUniversalTime().ToString('o') }
                    $state[$key] = $value
                }
            }
        } catch { throw '状态文件无法读取。请先查看 state.json，保留备份后再移走损坏文件。' }
    }
    return $state
}

function Setup-Local([string]$AccountPath = '') {
    New-Item $script:DataDir -ItemType Directory -Force | Out-Null
    $wlan = Invoke-NetshText @('wlan','show','interfaces')
    if ($wlan.ExitCode -ne 0) { throw '无法读取 WLAN 状态，请检查 WLAN AutoConfig 服务和 Wi-Fi 无线电。' }
    $items = @(ConvertFrom-WlanText $wlan.Text)
    if ($items.Count -eq 0) { throw '没有可用 Wi-Fi 接口。先连接并保存目标 Wi-Fi，再运行 Setup。' }
    $items | Format-Table Name, Ssid | Out-Host
    $ssid = 'BKQL'
    $defaultName = $items | Where-Object { $_.Ssid -ceq $ssid } | Select-Object -First 1 -ExpandProperty Name
    if (-not $defaultName -and $items.Count -eq 1) { $defaultName = $items[0].Name }
    $name = Read-Host ('Wi-Fi 接口名称 [' + $defaultName + ']')
    if (-not $name) { $name = $defaultName }
    if ($name -notin @($items.Name)) { throw 'Wi-Fi 接口名称不在上述列表中。' }
    $selected = $items | Where-Object { $_.Name -eq $name } | Select-Object -First 1
    if ($selected.Ssid -cne $ssid) {
        throw '所选接口当前未连接 BKQL。请先连接并保存 BKQL Wi-Fi。'
    }
    $wifiProfile = Read-Host ('Windows 已保存的 Wi-Fi 配置名称 [' + $ssid + ']')
    if (-not $wifiProfile) { $wifiProfile = $ssid }
    if ($wifiProfile -match '["\r\n]') { throw '配置名称不允许引号或换行。' }
    $null = & netsh.exe wlan show profile ('name=' + $wifiProfile) ('interface=' + $name) 2>&1
    if ($LASTEXITCODE -ne 0) { throw '未找到已保存的 Wi-Fi 配置，请先在 Windows 中手动连接目标 Wi-Fi 一次。' }
    if (-not $AccountPath) { $AccountPath = $CredentialFile }
    if (-not $AccountPath) {
        $defaultFile = Join-Path (Split-Path $script:RuntimeSource -Parent) 'account.json'
        if (Test-Path $defaultFile) { $AccountPath = $defaultFile }
        else { $AccountPath = (Read-Host '校园账号 JSON 文件路径（留空则手动输入）').Trim('"') }
    }
    if ($AccountPath) {
        $credential = Read-ExternalCredential $AccountPath
    } else {
        $username = Read-Host '北科校园网上网账号'
        if ([string]::IsNullOrWhiteSpace($username)) { throw '账号不能为空。' }
        $password = Read-Host '校园网密码（输入不回显）' -AsSecureString
        if ($password.Length -eq 0) { throw '密码不能为空。' }
        $credential = New-Object Management.Automation.PSCredential($username, $password)
    }
    Write-CampusCredential $credential
    [ordered]@{
        Ssid = $ssid; Profile = $wifiProfile; Interface = $name
        IntervalSeconds = 30; FailureThreshold = 3; LoginCooldownSeconds = 300
    } | ConvertTo-Json | Set-Content (Join-Path $script:DataDir 'config.json') -Encoding UTF8
    Write-Host '已保存在本机当前用户目录；未执行登录、断开 Wi-Fi 或安装自启。'
}

function Get-CurrentIdentity { return [Security.Principal.WindowsIdentity]::GetCurrent() }

function Get-TaskExecutable { return (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') }

function Get-TaskName {
    return ('BKQL-Reconnect-' + (Get-CurrentIdentity).User.Value)
}

function Test-OwnedTask($Task, [string]$DataRoot = $script:DataDir) {
    $installed = Join-Path $DataRoot 'BKQL-Reconnect.ps1'
    $expected = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $installed + '" -Mode Run'
    $executable = Get-TaskExecutable
    $identity = Get-CurrentIdentity
    return (@($Task.Actions).Count -eq 1 -and $Task.Actions[0].Execute -eq $executable -and
        $Task.Actions[0].Arguments -ceq $expected -and
        $Task.Principal.UserId -in @($identity.Name, $identity.User.Value))
}

function Install-Startup {
    $null = Read-Settings
    if (-not (Test-Path (Join-Path $script:DataDir 'credential.xml'))) { throw '请先执行 Setup。' }
    $name = Get-TaskName
    $existing = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if ($existing -and -not (Test-OwnedTask $existing)) { throw '同名计划任务不属于本脚本，未覆盖。' }
    $installed = Join-Path $script:DataDir 'BKQL-Reconnect.ps1'
    if ($PSCommandPath -ne $installed) { Copy-Item $PSCommandPath $installed -Force }
    $powershell = Get-TaskExecutable
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $installed + '" -Mode Run'
    $action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments -WorkingDirectory $script:DataDir
    $user = (Get-CurrentIdentity).Name
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description '恢复已配置的 Wi-Fi；IPv4 连续出网失败时重新登录校园网。' -Force | Out-Null
    $registered = Get-ScheduledTask -TaskName $name
    if (-not (Test-OwnedTask $registered)) { throw '计划任务回读与预期不符，未请求启动。' }
    Start-ScheduledTask -TaskName $name
    $actual = Get-ScheduledTask -TaskName $name
    Write-Host ('已安装并请求启动，计划任务当前状态：' + $actual.State + '。当前用户以后登录时自动运行；网络恢复以日志复核为准。')
}

function Uninstall-Startup {
    $name = Get-TaskName
    $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if ($task) {
        if (-not (Test-OwnedTask $task)) { throw '同名任务不属于本脚本，未停止或删除。' }
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
    }
    Write-Host '已停止并移除本脚本的自启任务；账号配置和日志仍保留，网络设置未更改。'
}

function Get-RecoveryWaitSeconds([string]$Status, [int]$NormalSeconds) {
    if ($Status -eq 'ConfirmingCampusOffline') { return 5 }
    return $NormalSeconds
}

function Start-Recovery([string]$RunMode) {
    if ($RunMode -eq 'Check') {
        $c = Read-Settings
        $status = Invoke-RecoveryCycle $c (New-RecoveryState) -ReadOnly
        Write-Host (Format-ConnectivityStatus $status)
        return
    }
    if (-not $script:MachineScope) {
        $boot = Get-ScheduledTask -TaskName 'BKQL-Reconnect-Boot' -ErrorAction SilentlyContinue
        if ($boot -and @($boot.Actions | Where-Object { $_.Arguments -like '*BKQL-Reconnect.ps1* -Mode Run -Machine' }).Count -gt 0 -and
            $boot.Principal.UserId -in @('SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18')) {
            throw '已安装开机后台版，请使用 BKQL-Boot.ps1 检查或移除，避免同时运行两套监控。'
        }
    }
    $sid = (Get-CurrentIdentity).User.Value
    $mutexName = if ($script:MachineScope) { 'Global\BKQL-Reconnect-Boot' } else { 'Local\BKQL-Reconnect-' + $sid }
    $mutex = New-Object Threading.Mutex($false, $mutexName)
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw '已有监控实例运行。请先停止现有实例，避免并发操作。' }
        $state = Read-State
        do {
            $waitSeconds = 30
            $status='CycleError'; $errorType=''
            Reset-CycleDiagnostics
            $script:WifiDiagnostic=$null; $script:RouteDiagnostic=$null
            $script:DiagnosticStage='Settings'
            try {
                $c = Read-Settings
                $waitSeconds = $c.IntervalSeconds
                $status = Invoke-RecoveryCycle $c $state
                Write-Event (Format-ConnectivityStatus $status)
                Save-State $state $status
            } catch {
                # Error details are deliberately excluded: logs must never contain passwords or portal bodies.
                $status='CycleError'
                $errorType=$_.Exception.GetType().Name
                Write-Event ('CycleError [' + $_.Exception.GetType().Name + ']；查看配置、凭据及 Windows WLAN 状态。')
                if ($RunMode -ne 'Run') { throw }
            }
            $waitSeconds=Get-RecoveryWaitSeconds $status $waitSeconds
            if ($null -ne $script:PolicyDiagnostic) { $script:PolicyDiagnostic | Add-Member NoteProperty NextCheckSeconds $waitSeconds -Force }
            Write-DiagnosticRecord (Get-DiagnosticRecord $state $status $errorType)
            if ($RunMode -eq 'Run') { Start-Sleep -Seconds $waitSeconds }
        } while ($RunMode -eq 'Run')
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Main {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw '运行和配置仅支持 Windows 10/11、Windows PowerShell 5.1。' }
    if ($script:MachineScope) {
        Assert-MachineStore
        if ($Mode -notin @('Run', 'Check', 'Once')) { throw '开机版安装和导入请使用 BKQL-Boot.ps1。' }
    }
    $selected = $Mode
    if ($selected -eq 'Menu') {
        Write-Host 'BKQL 北科校园网恢复：1 配置账号  2 只读检查  3 单轮恢复  4 前台监控  5 安装并启动后台监控  6 停止并移除自启'
        $choice = Read-Host '选择 [1-6]'
        $modes = @{ '1' = 'Setup'; '2' = 'Check'; '3' = 'Once'; '4' = 'Run'; '5' = 'Install'; '6' = 'Uninstall' }
        if (-not $modes.ContainsKey($choice)) { return }
        $selected = $modes[$choice]
    }
    switch ($selected) {
        'Setup' { Setup-Local }
        'Install' { Install-Startup }
        'Uninstall' { Uninstall-Startup }
        default { Start-Recovery $selected }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Main } catch { Write-Error $_; exit 1 }
}
