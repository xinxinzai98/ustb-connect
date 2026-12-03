#requires -Version 5.1
# Offline tests only. Native DPAPI, Windows ACL application, WLAN and Task Scheduler are simulated.
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'BKQL-Boot.ps1')
$script:DataDir = Join-Path ([IO.Path]::GetTempPath()) ('bkql-boot-test-' + [Guid]::NewGuid().ToString('N'))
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
    $account = Join-Path $script:DataDir 'external.json'
    @{ username = 'fake+&user'; password = ' 密码+&= with spaces ' } | ConvertTo-Json | Set-Content $account -Encoding UTF8
    $before = (Get-FileHash $account).Hash
    $cred = Read-ExternalCredential $account
    Assert-Equal $cred.UserName 'fake+&user' 'External username'
    Assert-Equal $cred.GetNetworkCredential().Password ' 密码+&= with spaces ' 'Preserve password characters and whitespace'
    Assert-Equal (Get-FileHash $account).Hash $before 'Source account document remains unchanged'
    $bad = Join-Path $script:DataDir 'bad.json'
    foreach ($body in @('{}', '{"username":"x"}', '{"username":"x","password":""}', '{"username":12,"password":"x"}', '{"username":"YOUR_USTB_ACCOUNT","password":"YOUR_USTB_PASSWORD"}', '{broken')) {
        Set-Content $bad $body -Encoding UTF8
        Assert-Throws { Read-ExternalCredential $bad } 'Reject invalid account document'
    }
    Assert-Throws { Read-ExternalCredential '\\server\share\account.json' } 'Reject unavailable-at-boot UNC input'
    Assert-Equal (Split-Path (Get-CredentialPath) -Leaf) 'credential.machine' 'Machine account never falls back to user credential XML'
    $script:MachineScope = $false
    Assert-Equal (Split-Path (Get-CredentialPath) -Leaf) 'credential.xml' 'Legacy user credential path remains supported'
    $script:MachineScope = $true

    # Test the permission policy with fake ACL objects, without changing any real ACL on this host.
    $script:AclOwner = 'S-1-5-32-544'
    $script:AclProtected = $true
    $script:AclRules = @()
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $script:AclRules += [pscustomobject]@{ IdentityReference = [pscustomobject]@{ Value = $sid }; AccessControlType = 'Allow'; FileSystemRights = [Security.AccessControl.FileSystemRights]::FullControl }
    }
    function Get-Acl {
        param($LiteralPath)
        $a = [pscustomobject]@{ AreAccessRulesProtected = $script:AclProtected }
        $a | Add-Member ScriptMethod GetOwner { param($TargetType); return [pscustomobject]@{ Value = $script:AclOwner } }
        $a | Add-Member ScriptMethod GetAccessRules { param($Explicit,$Inherited,$TargetType); return $script:AclRules }
        return $a
    }
    Assert-MachineStore
    $script:Tests++
    $goodRules = $script:AclRules
    $script:AclRules = @()
    Assert-Throws { Assert-MachineStore } 'Reject null or empty DACL'
    $script:AclRules = $goodRules + [pscustomobject]@{ IdentityReference = [pscustomobject]@{ Value = 'S-1-1-0' }; AccessControlType = 'Allow'; FileSystemRights = [Security.AccessControl.FileSystemRights]::Read }
    Assert-Throws { Assert-MachineStore } 'Reject readable-by-Everyone machine secrets'
    $script:AclRules = $goodRules
    $script:AclOwner = 'S-1-5-21-1000'
    Assert-Throws { Assert-MachineStore } 'Reject low privilege owner of privileged runtime'
    $script:AclOwner = 'S-1-5-32-544'
    $script:AclProtected = $false
    Assert-Throws { Assert-MachineStore } 'Reject inherited unsealed root ACL'
    $script:AclProtected = $true

    # Reversible byte encoding is a test surrogate, not a DPAPI implementation or security proof.
    function Protect-MachineBytes([byte[]]$Bytes) { return ,([Text.Encoding]::UTF8.GetBytes([Convert]::ToBase64String($Bytes))) }
    function Unprotect-MachineBytes([byte[]]$Bytes) { return ,([Convert]::FromBase64String([Text.Encoding]::UTF8.GetString($Bytes))) }
    Write-CampusCredential $cred
    $loaded = Read-CampusCredential
    Assert-Equal $loaded.UserName $cred.UserName 'Machine import/load username roundtrip'
    Assert-Equal $loaded.GetNetworkCredential().Password $cred.GetNetworkCredential().Password 'Machine import/load password roundtrip'
    Assert-Equal ([IO.File]::ReadAllText((Get-CredentialPath)).Contains($cred.GetNetworkCredential().Password)) $false 'No plaintext password in test protected envelope'
    Write-CampusCredential $cred
    Assert-Equal (Test-Path ((Get-CredentialPath) + '.previous')) $true 'Keep previous protected credential on update'

    $en = 'Applied : Current User Profile' + [Environment]::NewLine + 'Connection mode : Connect manually'
    $cn = '应用于 : 所有用户配置文件' + [Environment]::NewLine + '连接模式 : 自动连接'
    Assert-Equal (ConvertFrom-ProfileText $en).Scope 'current' 'English profile scope'
    Assert-Equal (ConvertFrom-ProfileText $en).ConnectionMode 'manual' 'English manual connect'
    Assert-Equal (ConvertFrom-ProfileText $cn).Scope 'all' 'Chinese all-user scope'
    Assert-Equal (ConvertFrom-ProfileText $cn).ConnectionMode 'auto' 'Chinese automatic connect'
    Assert-Equal (ConvertFrom-ProfileText 'unrecognized output').Scope 'unknown' 'Do not guess unsupported profile output'

    function Get-CurrentIdentity { return [pscustomobject]@{ Name='OFFLINE\Tester'; User=[pscustomobject]@{ Value='S-1-5-21-123' } } }
    $script:ProfileScope = 'all'; $script:ProfileMode = 'auto'; $script:ChangedProfile = ''
    function Set-ProfileScope($Config,$Scope) { $script:ProfileScope=$Scope; $script:ChangedProfile=$Config.Profile }
    function Set-ProfileAuto($Config,$ConnectionMode) { $script:ProfileMode=$ConnectionMode; $script:ChangedProfile=$Config.Profile }
    function Get-ProfileSettings($Config) { return [pscustomobject]@{ Scope=$script:ProfileScope; ConnectionMode=$script:ProfileMode } }
    $record = [pscustomobject]@{ InstallerSid='S-1-5-21-123'; Profile='Example-Campus'; Interface='WLAN'; Scope='current'; ConnectionMode='manual'; ChangedMode=$true; ChangedScope=$true }
    Restore-ProfileSettings $record
    Assert-Equal $script:ProfileScope 'current' 'Rollback restores original profile scope'
    Assert-Equal $script:ProfileMode 'manual' 'Rollback restores original auto-connect setting'
    Assert-Equal $script:ChangedProfile 'Example-Campus' 'Rollback touches only selected BKQL profile'
    $record.InstallerSid='S-1-5-21-OTHER'
    Assert-Throws { Restore-ProfileSettings $record } 'Do not move another users Wi-Fi profile into this account'

    function Get-TaskExecutable { return 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' }
    function New-ScheduledTaskAction { param($Execute,$Argument,$WorkingDirectory); return [pscustomobject]@{ Execute=$Execute; Arguments=$Argument; WorkingDirectory=$WorkingDirectory } }
    function New-ScheduledTaskTrigger { param([switch]$AtStartup); $script:AtStartup=[bool]$AtStartup; return [pscustomobject]@{ Delay=''; CimClass=[pscustomobject]@{ CimClassName='MSFT_TaskBootTrigger' } } }
    function New-ScheduledTaskPrincipal { param($UserId,$LogonType,$RunLevel); return [pscustomobject]@{ UserId=$UserId; LogonType=$LogonType; RunLevel=$RunLevel } }
    function New-ScheduledTaskSettingsSet { param($MultipleInstances,$ExecutionTimeLimit,$RestartCount,$RestartInterval,[switch]$AllowStartIfOnBatteries,[switch]$DontStopIfGoingOnBatteries,[switch]$StartWhenAvailable); return [pscustomobject]@{ MultipleInstances=$MultipleInstances; ExecutionTimeLimit=$ExecutionTimeLimit } }
    function Register-ScheduledTask { param($TaskName,$Action,$Trigger,$Principal,$Settings,$Description); $script:Registered=[pscustomobject]@{ Actions=@($Action); Triggers=@($Trigger); Principal=$Principal; Settings=$Settings } }
    function Get-ScheduledTask { param($TaskName); return $script:Registered }
    Register-BootTask
    Assert-Equal $script:AtStartup $true 'Boot trigger, not user logon trigger'
    Assert-Equal $script:Registered.Triggers[0].Delay 'PT30S' 'Wait for boot services'
    Assert-Equal $script:Registered.Principal.UserId 'S-1-5-18' 'Run as LocalSystem'
    Assert-Equal $script:Registered.Principal.LogonType 'ServiceAccount' 'No interactive desktop or Windows password'
    Assert-Equal $script:Registered.Principal.RunLevel 'Highest' 'Explicit privileged context'
    Assert-Equal $script:Registered.Actions[0].Arguments.EndsWith('-Mode Run -Machine') $true 'Use separate protected machine store'
    Assert-Equal $script:Registered.Actions[0].Arguments.Contains('-NonInteractive -WindowStyle Hidden') $true 'No runtime dialogs'
    Assert-Equal (Test-OwnedBootTask $script:Registered) $true 'Recognize own boot task'
    $script:Registered.Actions[0].Arguments += ' -Other'
    Assert-Equal (Test-OwnedBootTask $script:Registered) $false 'Do not remove altered or unrelated task'

    # Updating installed code must preserve configuration, credentials, startup definition and Wi-Fi.
    $script:Registered.Actions[0].Arguments=Get-BootArguments
    $script:Registered | Add-Member NoteProperty State 'Running'
    function Assert-Administrator { }
    function Start-Sleep { param($Milliseconds) }
    $script:StopCalls=0; $script:StartCalls=0; $script:FailCopy=$false; $script:FailStarts=0; $script:StopBlocked=$false
    function Stop-ScheduledTask {
        param($TaskName,$ErrorAction)
        $script:StopCalls++
        if (-not $script:StopBlocked) { $script:Registered.State='Ready' }
    }
    function Start-ScheduledTask {
        param($TaskName)
        $script:StartCalls++
        if ($script:FailStarts -gt 0) { $script:FailStarts--; throw 'Fake startup failure' }
        $script:Registered.State='Running'
    }
    function Copy-BootRuntime {
        $path=Join-Path $script:DataDir 'BKQL-Reconnect.ps1'
        if ($script:FailCopy) { Set-Content $path 'PARTIAL_RUNTIME'; throw 'Fake copy failure' }
        Copy-Item $script:RuntimeSource $path -Force
    }
    $configPath=Join-Path $script:DataDir 'config.json'
    @{ Ssid='Example-Campus'; Interface='WLAN'; Profile='Example-Campus'; IntervalSeconds=30; FailureThreshold=3; LoginCooldownSeconds=300 } | ConvertTo-Json | Set-Content $configPath -Encoding UTF8
    $configHash=(Get-FileHash $configPath).Hash
    $credentialHash=(Get-FileHash (Get-CredentialPath)).Hash
    $statePath=Join-Path $script:DataDir 'state.json'
    @{ LastLogin='2026-10-19T00:00:00Z'; BlockedCredentialStamp='retained' } | ConvertTo-Json | Set-Content $statePath -Encoding UTF8
    $stateHash=(Get-FileHash $statePath).Hash
    $runtime=Join-Path $script:DataDir 'BKQL-Reconnect.ps1'
    Set-Content $runtime 'OLD_RUNTIME'
    $oldHash=(Get-FileHash $runtime).Hash
    Update-BootRuntime
    Assert-Equal (Get-FileHash $runtime).Hash (Get-FileHash $script:RuntimeSource).Hash 'Installed runtime matches new source'
    Assert-Equal (Get-FileHash ($runtime + '.previous')).Hash $oldHash 'Retain previous installed runtime'
    Assert-Equal (Get-FileHash $configPath).Hash $configHash 'Keep existing Wi-Fi and tuning config'
    Assert-Equal (Get-FileHash (Get-CredentialPath)).Hash $credentialHash 'No credential reimport or alteration during update'
    Assert-Equal (Get-FileHash $statePath).Hash $stateHash 'Keep existing cooldown and rejected-credential state'
    Assert-Equal $script:Registered.State 'Running' 'Request restart after code update'
    Assert-Equal (Test-OwnedBootTask $script:Registered) $true 'Keep protected SYSTEM startup task definition'
    Assert-Equal $script:ProfileMode 'manual' 'Code update never edits native Wi-Fi settings'
    Assert-Equal $script:StopCalls 1 'Stop old runtime before replacement'

    $installedHash=(Get-FileHash $runtime).Hash
    $script:FailCopy=$true
    Assert-Throws { Update-BootRuntime } 'Failed copy is reported'
    Assert-Equal (Get-FileHash $runtime).Hash $installedHash 'Restore runtime after partial copy failure'
    Assert-Equal $script:Registered.State 'Running' 'Restore previously running task after failed update'
    Assert-Equal (Get-FileHash (Get-CredentialPath)).Hash $credentialHash 'Failed upgrade retains credentials'
    $script:FailCopy=$false; $script:FailStarts=1
    Assert-Throws { Update-BootRuntime } 'Failed startup is reported rather than accepted as success'
    Assert-Equal (Get-FileHash $runtime).Hash $installedHash 'Restore code after startup failure'
    Assert-Equal $script:Registered.State 'Running' 'Attempt original runtime restart after startup failure'
    $script:StopBlocked=$true
    Assert-Throws { Update-BootRuntime } 'Refuse replacement if running task does not stop'
    Assert-Equal (Get-FileHash $runtime).Hash $installedHash 'Unstoppable task leaves runtime unchanged'
    $script:StopBlocked=$false
    $script:Registered.Actions[0].Arguments += ' -Other'
    Assert-Throws { Update-BootRuntime } 'Do not update unrelated or altered startup task'
    Assert-Equal (Get-FileHash $configPath).Hash $configHash 'Preserve configuration in every upgrade outcome'

    $script:Registered.Actions[0].Arguments=Get-BootArguments
    $script:Enabled=$true; $script:EnableCalls=0; $script:DisableCalls=0
    function Disable-ScheduledTask {
        param($TaskName,$ErrorAction)
        $script:DisableCalls++; $script:Enabled=$false
        if ($script:Registered.State -ne 'Running') { $script:Registered.State='Disabled' }
    }
    function Enable-ScheduledTask {
        param($TaskName,$ErrorAction)
        $script:EnableCalls++; $script:Enabled=$true
        if ($script:Registered.State -eq 'Disabled') { $script:Registered.State='Ready' }
    }
    function Stop-ScheduledTask {
        param($TaskName,$ErrorAction)
        $script:StopCalls++
        $script:Registered.State=if ($script:Enabled) { 'Ready' } else { 'Disabled' }
    }
    # Emergency stop must not need a healthy config, credential store or ACL.
    $script:AclProtected=$false
    Set-Content $configPath '{broken'
    Stop-Boot
    Assert-Equal $script:Registered.State 'Disabled' 'Manual stop terminates runtime and disables restart'
    Assert-Equal $script:Enabled $false 'Stop persists across the next Windows boot'
    Assert-Equal (Get-FileHash (Get-CredentialPath)).Hash $credentialHash 'Manual stop retains credentials'
    Assert-Equal (Get-FileHash $statePath).Hash $stateHash 'Manual stop retains cooldown and rejection state'
    $stoppedCalls=$script:StopCalls
    Stop-Boot
    Assert-Equal $script:StopCalls $stoppedCalls 'Stopping twice is safe'
    Assert-Throws { Start-Boot } 'Resume validates machine store before enabling task'
    Assert-Equal $script:EnableCalls 0 'Invalid store cannot be re-enabled'
    $script:AclProtected=$true
    @{ Ssid='Example-Campus'; Interface='WLAN'; Profile='Example-Campus'; IntervalSeconds=30; FailureThreshold=3; LoginCooldownSeconds=300 } | ConvertTo-Json | Set-Content $configPath -Encoding UTF8
    Update-BootRuntime
    Assert-Equal $script:Registered.State 'Disabled' 'Updating a manually stopped task keeps it stopped'
    Assert-Equal $script:Enabled $false 'Update never silently enables a stopped task'
    Start-Boot
    Assert-Equal $script:Registered.State 'Running' 'Explicit resume enables and starts task'
    Assert-Equal $script:Enabled $true 'Resume restores startup'
    Assert-Equal (Get-FileHash (Get-CredentialPath)).Hash $credentialHash 'Resume preserves imported credentials'
    Assert-Equal (Get-FileHash $statePath).Hash $stateHash 'Resume does not bypass persistent cooldown or block'
    $script:Registered.Actions[0].Arguments += ' -Other'
    $disableCalls=$script:DisableCalls; $enableCalls=$script:EnableCalls
    Assert-Throws { Stop-Boot } 'Manual stop refuses an unrelated or altered task'
    Assert-Throws { Start-Boot } 'Manual resume refuses an unrelated or altered task'
    Assert-Equal $script:DisableCalls $disableCalls 'No unrelated task disabled'
    Assert-Equal $script:EnableCalls $enableCalls 'No unrelated task enabled'
    $script:Registered=$null
    Stop-Boot
    Assert-Equal $script:DisableCalls $disableCalls 'Absent task is a harmless no-op'

    Write-Host ('PASS: ' + $script:Tests + ' boot/import assertions; all Windows native operations simulated.')
} finally { Remove-Item $script:DataDir -Recurse -Force }
