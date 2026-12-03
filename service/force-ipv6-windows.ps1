# Launched as a short-lived administrator supervisor by windows-force-ipv6.cjs.
$ErrorActionPreference = 'Stop'
$parent = Get-Process -Id ([int]$data.parentPid) -ErrorAction Stop
$stage = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) ('USTB-ForceIPv6-' + [guid]::NewGuid().ToString('N'))
$core = $null

try {
    if (-not (Test-Path -LiteralPath $data.profile -PathType Leaf)) { exit 0 }
    New-Item -ItemType Directory -Path $stage | Out-Null
    # Only elevated administrators and SYSTEM may modify the executable, DLL and profile.
    & (Join-Path $env:SystemRoot 'System32\icacls.exe') $stage /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not protect the TUN working directory.' }
    foreach ($name in @('mihomo.exe','wintun.dll')) {
        $destination = Join-Path $stage $name
        Copy-Item -LiteralPath (Join-Path $data.assets $name) -Destination $destination
        if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $data.hashes.$name) {
            throw 'Invalid Windows TUN component.'
        }
    }
    $profile = Join-Path $stage 'config.json'
    Copy-Item -LiteralPath $data.profile -Destination $profile
    if ((Get-FileHash -LiteralPath $profile -Algorithm SHA256).Hash -ne $data.profileHash) {
        throw 'The TUN profile changed during startup.'
    }
    $exe = Join-Path $stage 'mihomo.exe'
    $arguments = '-d "' + $stage + '" -f "' + $profile + '"'
    $check = Start-Process -FilePath $exe -WorkingDirectory $stage -ArgumentList ($arguments + ' -t') -WindowStyle Hidden -PassThru
    if (-not $check.WaitForExit(15000)) {
        Stop-Process -Id $check.Id -Force -ErrorAction SilentlyContinue
        throw 'The TUN configuration check timed out.'
    }
    if ($check.ExitCode -ne 0) { throw 'The TUN configuration check failed.' }
    if ($parent.HasExited -or -not (Test-Path -LiteralPath $data.profile -PathType Leaf)) { exit 0 }
    $core = Start-Process -FilePath $exe -WorkingDirectory $stage -ArgumentList $arguments -WindowStyle Hidden -PassThru
    while (-not $core.HasExited -and -not $parent.HasExited -and (Test-Path -LiteralPath $data.profile -PathType Leaf)) {
        Start-Sleep -Milliseconds 300
    }
    if ($core.HasExited) { exit 1 }
} finally {
    if ($null -ne $core -and -not $core.HasExited) {
        Stop-Process -Id $core.Id -Force -ErrorAction SilentlyContinue
        [void]$core.WaitForExit(5000)
    }
    if (Test-Path -LiteralPath $stage) {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}
