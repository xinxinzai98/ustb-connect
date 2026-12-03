#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Update', 'Import', 'Check', 'Stop', 'Start', 'Diagnose', 'Uninstall')]
    [string]$Action = 'Install',
    [string]$AccountFile = '',
    [switch]$RestoreWifi
)

$ErrorActionPreference = 'Stop'
$script:UserDataDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'BKQL-Reconnect'
. (Join-Path $PSScriptRoot 'BKQL-Reconnect.ps1') -Machine
$script:BootTaskName = 'BKQL-Reconnect-Boot'

function Test-Administrator {
    $identity = Get-CurrentIdentity
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Administrator {
    if (-not (Test-Administrator)) {
        throw '安装、更新、导入和移除开机版需要管理员权限。请右键对应 CMD，选择“以管理员身份运行”。'
    }
}

function New-MachineStore {
    if (-not (Test-Path -LiteralPath $script:DataDir)) {
        $acl = New-Object Security.AccessControl.DirectorySecurity
        $admins = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $acl.SetOwner($admins)
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
            $identity = New-Object Security.Principal.SecurityIdentifier($sid)
            $rule = New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
            $acl.AddAccessRule($rule)
        }
        # Windows PowerShell 5.1 / .NET Framework: create the directory with its final DACL in one call.
        $null = [IO.Directory]::CreateDirectory($script:DataDir, $acl)
    }
    Assert-MachineStore
}

function ConvertFrom-ProfileText([string]$Text) {
    $scope = 'unknown'
    $mode = 'unknown'
    if ($Text -match '(?im)^\s*(?:Applied|应用于)\s*:\s*(.+)$') {
        if ($Matches[1] -match 'All User|所有用户') { $scope = 'all' }
        elseif ($Matches[1] -match 'Current User|当前用户') { $scope = 'current' }
    }
    if ($Text -match '(?im)^\s*(?:Connection mode|连接模式)\s*:\s*(.+)$') {
        if ($Matches[1] -match 'automatically|自动') { $mode = 'auto' }
        elseif ($Matches[1] -match 'manually|手动') { $mode = 'manual' }
    }
    return [pscustomobject]@{ Scope = $scope; ConnectionMode = $mode }
}

function Get-ProfileSettings($Config) {
    $r = Invoke-NetshText @('wlan','show','profile',('name=' + $Config.Profile),('interface=' + $Config.Interface))
    if ($r.ExitCode -ne 0) { throw '无法读取已保存的 Wi-Fi 配置。先在 Windows 中连接目标 Wi-Fi 并保存密码。' }
    $value = ConvertFrom-ProfileText $r.Text
    if ($value.Scope -eq 'unknown' -or $value.ConnectionMode -eq 'unknown') { throw '无法确认 Wi-Fi 配置范围或自动连接设置，未猜测修改。请核对 netsh wlan show profile 的输出。' }
    return $value
}

function Set-ProfileScope($Config, [string]$Scope) {
    if ($Scope -notin @('all', 'current')) { throw '无效的 Wi-Fi 配置范围。' }
    $null = & netsh.exe wlan set profiletype ('name=' + $Config.Profile) ('profiletype=' + $Scope) ('interface=' + $Config.Interface) 2>&1
    if ($LASTEXITCODE -ne 0) { throw 'Wi-Fi 配置范围设置失败。' }
}

function Set-ProfileAuto($Config, [string]$ConnectionMode) {
    if ($ConnectionMode -notin @('auto', 'manual')) { throw '无效的 Wi-Fi 连接方式。' }
    $null = & netsh.exe wlan set profileparameter ('name=' + $Config.Profile) ('ConnectionMode=' + $ConnectionMode) ('interface=' + $Config.Interface) 2>&1
    if ($LASTEXITCODE -ne 0) { throw '目标 Wi-Fi 自动连接设置失败。' }
}

function Get-BootArguments {
    return ('-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Join-Path $script:DataDir 'BKQL-Reconnect.ps1') + '" -Mode Run -Machine')
}

function Copy-BootRuntime {
    $path = Join-Path $script:DataDir 'BKQL-Reconnect.ps1'
    [IO.File]::WriteAllBytes(($path + '.new'), [IO.File]::ReadAllBytes($script:RuntimeSource))
    $acl = New-Object Security.AccessControl.FileSecurity
    $admins = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $acl.SetOwner($admins)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $identity = New-Object Security.Principal.SecurityIdentifier($sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'Allow')))
    }
    Set-Acl -LiteralPath ($path + '.new') -AclObject $acl
    Move-Item ($path + '.new') $path -Force
}

function Test-OwnedBootTask($Task) {
    $executable = Get-TaskExecutable
    return (@($Task.Actions).Count -eq 1 -and $Task.Actions[0].Execute -eq $executable -and
        $Task.Actions[0].Arguments -ceq (Get-BootArguments) -and
        $Task.Principal.UserId -in @('SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18') -and
        [string]$Task.Principal.LogonType -eq 'ServiceAccount')
}

function Register-BootTask {
    $powershell = Get-TaskExecutable
    $actionItem = New-ScheduledTaskAction -Execute $powershell -Argument (Get-BootArguments) -WorkingDirectory $script:DataDir
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $trigger.Delay = 'PT30S'
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $script:BootTaskName -Action $actionItem -Trigger $trigger -Principal $principal -Settings $settings -Description '开机后恢复 BKQL Wi-Fi；校园认证离线或 IPv4 连续出网失败时重新登录校园网；SYSTEM 后台运行。' | Out-Null
    $task = Get-ScheduledTask -TaskName $script:BootTaskName
    if (-not (Test-OwnedBootTask $task) -or @($task.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger' }).Count -ne 1) {
        throw '开机任务回读与预期不符，未请求启动。'
    }
}

function Restore-ProfileSettings($Record) {
    $sid = (Get-CurrentIdentity).User.Value
    if ($Record.InstallerSid -ne $sid) { throw '恢复 Wi-Fi 范围需使用首次安装时的同一 Windows 账号。' }
    $c = [pscustomobject]@{ Profile = $Record.Profile; Interface = $Record.Interface }
    if ($Record.ChangedMode) { Set-ProfileAuto $c $Record.ConnectionMode }
    if ($Record.ChangedScope) { Set-ProfileScope $c $Record.Scope }
    $actual = Get-ProfileSettings $c
    if ($actual.Scope -ne $Record.Scope -or $actual.ConnectionMode -ne $Record.ConnectionMode) { throw 'Wi-Fi 配置恢复回读不一致。' }
}

function Install-Boot {
    Assert-Administrator
    $path = $AccountFile
    if (-not $path) { $path = Join-Path (Split-Path $script:RuntimeSource -Parent) 'account.json' }
    if (-not (Test-Path -LiteralPath $path)) { $path = (Read-Host '外部校园账号 JSON 文件路径').Trim('"') }
    $null = Read-ExternalCredential $path
    $oldBoot = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
    if ($oldBoot) {
        if (-not (Test-OwnedBootTask $oldBoot)) { throw '同名开机任务不属于本脚本，未更改。' }
        throw '开机版已安装。更新账号使用 -Action Import；更新程序使用 -Action Update。'
    }
    New-MachineStore
    $backup = Join-Path $script:DataDir ('backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item $backup -ItemType Directory | Out-Null
    foreach ($file in @('config.json', 'credential.machine', 'BKQL-Reconnect.ps1', 'wifi-original.json')) {
        if (Test-Path (Join-Path $script:DataDir $file)) { Copy-Item (Join-Path $script:DataDir $file) $backup }
    }
    $oldName = Get-TaskName
    $oldTask = Get-ScheduledTask -TaskName $oldName -ErrorAction SilentlyContinue
    if ($oldTask -and -not (Test-OwnedTask $oldTask $script:UserDataDir)) { $oldTask = $null }
    $oldWasRunning = ($oldTask -and [string]$oldTask.State -eq 'Running')
    $profileRecord = $null
    $stage = '检查旧监控'
    try {
        if ($oldWasRunning) { Stop-ScheduledTask -TaskName $oldName; Start-Sleep -Seconds 1 }
        $sid = (Get-CurrentIdentity).User.Value
        $probeMutex = $null
        try {
            if ([Threading.Mutex]::TryOpenExisting(('Local\BKQL-Reconnect-' + $sid), [ref]$probeMutex)) {
                $available = $false
                try { $available = $probeMutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $available = $true }
                if ($available) { $probeMutex.ReleaseMutex() }
                else { throw '原版前台监控仍在运行，请先 Ctrl+C 关闭，再安装开机版。' }
            }
        } finally { if ($null -ne $probeMutex) { $probeMutex.Dispose() } }
        $stage = '导入账号和选择 Wi-Fi 接口'
        Setup-Local $path
        $c = Read-Settings
        $stage = '读取 Wi-Fi 原配置'
        $original = Get-ProfileSettings $c
        $profileRecord = [pscustomobject]@{
            Profile = $c.Profile; Interface = $c.Interface; InstallerSid = $sid
            Scope = $original.Scope; ConnectionMode = $original.ConnectionMode
            ChangedScope = $false; ChangedMode = $false
        }
        # Retain the encrypted native profile for manual recovery; never request key=clear.
        $null = & netsh.exe wlan export profile ('name=' + $c.Profile) ('interface=' + $c.Interface) ('folder=' + $backup) 2>&1
        if ($LASTEXITCODE -ne 0) { throw 'Wi-Fi 配置备份失败，未修改配置。' }
        $stage = '设置 Wi-Fi 所有用户可用和自动连接'
        if ($original.Scope -ne 'all') { Set-ProfileScope $c 'all'; $profileRecord.ChangedScope = $true }
        if ($original.ConnectionMode -ne 'auto') { Set-ProfileAuto $c 'auto'; $profileRecord.ChangedMode = $true }
        $actual = Get-ProfileSettings $c
        if ($actual.Scope -ne 'all' -or $actual.ConnectionMode -ne 'auto') { throw 'Wi-Fi 所有用户/自动连接设置回读失败。' }
        $profileRecord | ConvertTo-Json | Set-Content (Join-Path $script:DataDir 'wifi-original.json') -Encoding UTF8
        $stage = '复制受保护的后台运行文件'
        Copy-BootRuntime
        Assert-MachineStore
        $stage = '注册 SYSTEM 开机任务'
        Register-BootTask
        Start-ScheduledTask -TaskName $script:BootTaskName
        $started = Get-ScheduledTask -TaskName $script:BootTaskName
        if ($oldTask) {
            $currentOld = Get-ScheduledTask -TaskName $oldName -ErrorAction SilentlyContinue
            if ($currentOld -and (Test-OwnedTask $currentOld $script:UserDataDir)) { Unregister-ScheduledTask -TaskName $oldName -Confirm:$false }
        }
        Write-Host ('已设置 目标 Wi-Fi 自动连接，并注册开机后台任务。当前任务状态：' + $started.State + '。重启后是否恢复以目标电脑测试和日志为准。')
    } catch {
        $failureType = $_.Exception.GetType().Name
        $rollbackFailed = $false
        try {
            $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
            if ($task -and (Test-OwnedBootTask $task)) {
                Stop-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $script:BootTaskName -Confirm:$false
            }
            if ($null -ne $profileRecord -and ($profileRecord.ChangedScope -or $profileRecord.ChangedMode)) { Restore-ProfileSettings $profileRecord }
            foreach ($file in @('config.json', 'credential.machine', 'BKQL-Reconnect.ps1', 'wifi-original.json')) {
                if (Test-Path (Join-Path $backup $file)) { Copy-Item (Join-Path $backup $file) (Join-Path $script:DataDir $file) -Force }
            }
            if ($oldWasRunning) { Start-ScheduledTask -TaskName $oldName }
        } catch { $rollbackFailed = $true }
        if ($rollbackFailed) { throw ('安装未完成，阶段：' + $stage + ' [' + $failureType + ']，部分回退未确认；原配置备份在 ' + $backup) }
        throw ('安装未完成，阶段：' + $stage + ' [' + $failureType + ']，已执行回退；备份保留在 ' + $backup + '。')
    }
}

function Import-BootCredential {
    Assert-Administrator
    Assert-MachineStore
    $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    if (-not (Test-OwnedBootTask $task)) { throw '未找到本脚本的开机任务，未导入。' }
    $path = $AccountFile
    if (-not $path) { $path = Join-Path (Split-Path $script:RuntimeSource -Parent) 'account.json' }
    $credential = Read-ExternalCredential $path
    Write-CampusCredential $credential
    Write-Host '外部账号已重新导入；后台下一轮使用新的本机加密凭据，不需要保留原 JSON 文件。'
}

function Stop-BootRuntime {
    $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    if ([string]$task.State -notin @('Running', 'Queued')) { return }
    Stop-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    for ($i = 0; $i -lt 10; $i++) {
        $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
        if ([string]$task.State -notin @('Running', 'Queued')) { return }
        Start-Sleep -Milliseconds 500
    }
    throw '开机任务尚未停止，未确认可以替换运行文件。'
}

function Update-BootRuntime {
    Assert-Administrator
    Assert-MachineStore
    $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    if (-not (Test-OwnedBootTask $task)) { throw '开机任务不属于本脚本，未更新。' }
    $null = Read-Settings
    if (-not (Test-Path -LiteralPath (Get-CredentialPath))) { throw '缺少本机加密凭据，未更新。' }
    $path = Join-Path $script:DataDir 'BKQL-Reconnect.ps1'
    $backup = $path + '.previous'
    Copy-Item $path $backup -Force
    $wasRunning = ([string]$task.State -eq 'Running')
    $wasDisabled = ([string]$task.State -eq 'Disabled')
    try {
        Stop-BootRuntime
        Copy-BootRuntime
        Assert-MachineStore
        if ((Get-FileHash -LiteralPath $path).Hash -ne (Get-FileHash -LiteralPath $script:RuntimeSource).Hash) { throw '运行文件复制回读不一致。' }
        if (-not $wasDisabled) { Start-ScheduledTask -TaskName $script:BootTaskName }
        $actual = Get-ScheduledTask -TaskName $script:BootTaskName
        if (-not (Test-OwnedBootTask $actual)) { throw '更新后任务回读不一致。' }
        Write-Host ('IPv4 版已更新，任务状态：' + $actual.State + '。账号、目标 Wi-Fi 自动连接和原配置保留；手动停用的任务保持停用。')
    } catch {
        try {
            Stop-BootRuntime
            Copy-Item $backup $path -Force
            Assert-MachineStore
            if ((Get-FileHash -LiteralPath $path).Hash -ne (Get-FileHash -LiteralPath $backup).Hash) { throw '回退文件校验失败。' }
            if ($wasRunning) { Start-ScheduledTask -TaskName $script:BootTaskName }
        } catch { throw ('更新失败，部分回退未确认；请检查任务状态。上一版运行文件保留在 ' + $backup) }
        throw '更新失败，已还原上一版运行文件，并请求恢复原先运行的任务；请检查权限和任务状态。'
    }
}

function Stop-Boot {
    Assert-Administrator
    # Emergency stop must work even if credentials, configuration or store ACLs are broken.
    $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
    if (-not $task) { Write-Host '未发现本脚本的开机任务，当前没有此后台任务需要停止。'; return }
    if (-not (Test-OwnedBootTask $task)) { throw '同名任务不属于本脚本，未停止或禁用。' }
    $null = Disable-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    Stop-BootRuntime
    $actual = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    if ([string]$actual.State -ne 'Disabled') { throw '停止后未确认任务已禁用，请检查任务计划程序。' }
    Write-Host '已停止后台并禁用自启，重启电脑后仍保持停止。账号、日志和 Wi-Fi 设置保留。需要恢复时运行“恢复自动重登.cmd”。'
}

function Start-Boot {
    Assert-Administrator
    Assert-MachineStore
    $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    if (-not (Test-OwnedBootTask $task)) { throw '开机任务不属于本脚本，未恢复。' }
    $null = Read-Settings
    $null = Read-CampusCredential
    $null = Enable-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    Start-ScheduledTask -TaskName $script:BootTaskName
    $actual = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction Stop
    Write-Host ('已启用自启并请求恢复后台，任务状态：' + $actual.State + '。联网结果请查看 reconnect.log。')
}

function Uninstall-Boot {
    Assert-Administrator
    Assert-MachineStore
    $task = Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
    if ($task) {
        if (-not (Test-OwnedBootTask $task)) { throw '同名任务不属于本脚本，未停止或移除。' }
        Stop-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $script:BootTaskName -Confirm:$false
        if (Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue) { throw '移除任务后回读仍存在。' }
    }
    if ($RestoreWifi) {
        $record = Get-Content (Join-Path $script:DataDir 'wifi-original.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        Restore-ProfileSettings $record
    }
    Write-Host '开机任务已移除。凭据、日志和备份保留；默认保留 目标 Wi-Fi 自动连接，指定 -RestoreWifi 才恢复安装前设置。'
}

function Export-BootDiagnostics([string]$OutputDirectory = '') {
    Assert-Administrator
    Assert-MachineStore
    $config=Read-Settings
    $state=New-RecoveryState
    $status='CycleError'; $errorType=''
    try { $status=Invoke-RecoveryCycle $config $state -ReadOnly }
    catch { $errorType=$_.Exception.GetType().Name }
    $live=Get-DiagnosticRecord $state $status $errorType
    $page=Get-PortalPageEvidence
    $sourceIP=''
    if($null -ne $script:RouteDiagnostic -and $script:RouteDiagnostic.PSObject.Properties.Name -contains 'SourceIP') { $sourceIP=$script:RouteDiagnostic.SourceIP }
    $legacyCanary=Test-Canary $sourceIP
    $alternate=$null; $originalPortal=$script:Portal
    try {
        $script:Portal='http://202.204.48.82'
        $alternateState=Get-PortalStatus
        $alternate=[pscustomobject]@{ Host='202.204.48.82'; State=$alternateState; Evidence=$script:AuthDiagnostics }
    } finally { $script:Portal=$originalPortal }
    # Public error-code lookup only: this tests the translator without a failed login.
    $translation=Get-PortalErrorPrompt 'userid error1'
    $credentialReadable=$false; $credentialError=''
    try { $check=Read-CampusCredential; $credentialReadable=($check -is [Management.Automation.PSCredential]); $check=$null }
    catch { $credentialError=$_.Exception.GetType().Name }
    $task=Get-ScheduledTask -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
    $taskInfo=Get-ScheduledTaskInfo -TaskName $script:BootTaskName -ErrorAction SilentlyContinue
    $network=$null
    try {
        $ip=Get-NetIPConfiguration -InterfaceAlias $config.Interface -ErrorAction Stop
        $dns=Get-DnsClientServerAddress -InterfaceAlias $config.Interface -AddressFamily IPv4 -ErrorAction Stop
        $network=[pscustomobject]@{
            Interface=$ip.InterfaceAlias; IPv4=@($ip.IPv4Address.IPAddress)
            Gateway=@($ip.IPv4DefaultGateway.NextHop); Dns=@($dns.ServerAddresses)
        }
    } catch { $network=[pscustomobject]@{ ErrorType=$_.Exception.GetType().Name } }
    $saved=$null
    try {
        $raw=Get-Content (Join-Path $script:DataDir 'state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $saved=$raw | Select-Object Version,CheckedAtUtc,Status,IPv4,Campus,Failures,LastLogin
    } catch { $saved=[pscustomobject]@{ ErrorType=$_.Exception.GetType().Name } }
    $report=[ordered]@{
        CollectedAt=(Get-Date).ToString('o'); Computer=$env:COMPUTERNAME; CheckerVersion=$script:Version
        PowerShellVersion=$PSVersionTable.PSVersion.ToString(); OperatingSystem=[Environment]::OSVersion.VersionString
        ReadOnly=$true; NoLoginSubmitted=$true; CredentialReadable=$credentialReadable; CredentialErrorType=$credentialError
        Task=($task | Select-Object TaskName,@{Name='State';Expression={[string]$_.State}}); TaskInfo=($taskInfo | Select-Object LastRunTime,LastTaskResult)
        Config=($config | Select-Object Ssid,Interface,Profile,IntervalSeconds,FailureThreshold,LoginCooldownSeconds)
        SavedState=$saved; LiveCheck=$live; IPv4Network=$network; PortalPage=$page
        LegacyCanaryDiagnosticOnly=$legacyCanary; AllExecutedProbes=@($script:ProbeDiagnostics); AlternatePortal=$alternate
        ReadOnlyRequests=@($script:HttpDiagnostics)
        ErrorTranslator=[pscustomobject]@{ Code='userid error1'; Available=([bool]$translation); Category=(Get-LoginFailureClass $translation) }
        RuntimeHash=(Get-FileHash (Join-Path $script:DataDir 'BKQL-Reconnect.ps1') -Algorithm SHA256).Hash
    }
    $name='BKQL-Diagnostics-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0,6)
    $folder=Join-Path ([IO.Path]::GetTempPath()) $name
    New-Item $folder -ItemType Directory | Out-Null
    $report | ConvertTo-Json -Depth 12 | Set-Content (Join-Path $folder 'report.json') -Encoding UTF8
    # Explicit allowlist: never include credentials, account JSON, cookies or raw portal pages.
    foreach($filename in @('reconnect.log','reconnect.log.1','diagnostics.jsonl','diagnostics.jsonl.1','diagnostics.jsonl.2','diagnostics.jsonl.3','diagnostics.jsonl.4')) {
        $file=Join-Path $script:DataDir $filename
        if(Test-Path -LiteralPath $file) { Copy-Item -LiteralPath $file -Destination (Join-Path $folder $filename) }
    }
    if(-not $OutputDirectory) { $OutputDirectory=[Environment]::GetFolderPath('Desktop') }
    $archive=Join-Path $OutputDirectory ($name + '.zip')
    Compress-Archive -Path (Join-Path $folder '*') -DestinationPath $archive
    if(-not (Test-Path -LiteralPath $archive)) { throw '诊断包没有生成。' }
    Remove-Item -LiteralPath $folder -Recurse -Force
    Write-Host ('已导出只读诊断包：' + $archive)
    return $archive
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { throw '开机版只支持 Windows PowerShell 5.1。' }
        if ($Action -in @('Stop', 'Start', 'Diagnose') -and -not (Test-Administrator)) {
            $arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Action ' + $Action
            $process = Start-Process -FilePath (Get-TaskExecutable) -ArgumentList $arguments -Verb RunAs -Wait -PassThru
            if ($process.ExitCode -ne 0) { throw '手动控制未完成，请检查管理员授权或任务状态。' }
            if($Action -eq 'Diagnose') { Write-Host '诊断包已导出到桌面。'; exit 0 }
            Write-Host $(if ($Action -eq 'Stop') { '已停止后台并禁用自启。' } else { '已启用并请求恢复后台。' })
            exit 0
        }
        switch ($Action) {
            'Install' { Install-Boot }
            'Update' { Update-BootRuntime }
            'Import' { Import-BootCredential }
            'Check' { Assert-Administrator; Assert-MachineStore; Start-Recovery 'Check' }
            'Stop' { Stop-Boot }
            'Start' { Start-Boot }
            'Diagnose' { Export-BootDiagnostics | Out-Null }
            'Uninstall' { Uninstall-Boot }
        }
    } catch { Write-Error $_; exit 1 }
}
