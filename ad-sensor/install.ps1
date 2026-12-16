#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs the AuthnullDCSensor Windows service on a Domain Controller.
.DESCRIPTION
    Downloads the AuthnullDCSensor binary from GitHub releases, copies sensor.yml
    to the expected config location, and registers + starts the Windows service.
.NOTES
    Run as Domain Admin / Administrator on the Domain Controller.
    Place sensor.yml in the same folder as this script before running.
#>

$ErrorActionPreference = "Stop"

$svcName    = "AuthnullDCSensor"
$installDir = "C:\Program Files\Authnull\DCSensor"
$configDir  = "C:\ProgramData\Authnull"
$exePath    = "$installDir\AuthnullDCSensor.exe"
$sspDll     = "AuthnullSSP"
$binaryUrl      = "https://raw.githubusercontent.com/authnull0/windows-endpoint/main/ad-sensor/AuthnullDCSensor.exe"
$winDivertDllUrl = "https://raw.githubusercontent.com/authnull0/windows-endpoint/main/ad-sensor/WinDivert.dll"
$winDivertSysUrl = "https://raw.githubusercontent.com/authnull0/windows-endpoint/main/ad-sensor/WinDivert64.sys"
$sspDllUrl       = "https://raw.githubusercontent.com/authnull0/windows-endpoint/main/ad-sensor/AuthnullSSP.dll"

Write-Host "[1/7] Creating directories..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $installDir | Out-Null
New-Item -ItemType Directory -Force -Path $configDir  | Out-Null

Write-Host "[2/7] Copying sensor config..." -ForegroundColor Cyan
$sensorYml = Join-Path $PSScriptRoot "sensor.yml"
if (-not (Test-Path $sensorYml)) {
    Write-Error "sensor.yml not found at $sensorYml`nDownload it from the Authnull dashboard and place it in the same folder as this script."
}
# Run from the config folder itself (a reinstall), the config is already in place.
if ((Resolve-Path $sensorYml).Path -ne (Join-Path $configDir "sensor.yml")) {
    Copy-Item $sensorYml "$configDir\sensor.yml" -Force
}
Write-Host "    Config written to $configDir\sensor.yml" -ForegroundColor Green

# Stop a running sensor first: Windows will not overwrite the exe (or WinDivert) while the
# service has them open, and a reinstall would silently keep the old build.
$existing = Get-Service -Name $svcName -ErrorAction SilentlyContinue
if ($existing -and $existing.Status -ne 'Stopped') {
    Write-Host "    Stopping the running sensor..." -ForegroundColor Yellow
    Stop-Service -Name $svcName -Force
    $existing.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    Start-Sleep -Seconds 2
}

# Download to a temp file, then replace: a failed download never leaves a half-written binary.
# An unchanged file is left alone. A file Windows keeps loaded (the WinDivert driver stays
# loaded after the sensor stops) cannot be replaced until a reboot: with -InUseOk that is a
# warning, not a failed install.
function Get-Release([string]$url, [string]$dest, [switch]$InUseOk) {
    $tmp = "$dest.download"
    Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
    if ((Test-Path $dest) -and ((Get-FileHash $dest).Hash -eq (Get-FileHash $tmp).Hash)) {
        Remove-Item $tmp -Force
        return
    }
    try {
        Move-Item -Path $tmp -Destination $dest -Force
    } catch {
        if (-not $InUseOk) { throw }
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        Write-Warning "$dest is in use and was not replaced. Reboot, then run this script again to update it."
    }
}

Write-Host "[3/7] Downloading AuthnullDCSensor binary..." -ForegroundColor Cyan
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Get-Release $binaryUrl $exePath
Write-Host "    Binary saved to $exePath (SHA256 $((Get-FileHash $exePath -Algorithm SHA256).Hash))" -ForegroundColor Green

Write-Host "    Downloading WinDivert drivers..." -ForegroundColor Cyan
Get-Release $winDivertDllUrl "$installDir\WinDivert.dll" -InUseOk
Get-Release $winDivertSysUrl "$installDir\WinDivert64.sys" -InUseOk
Write-Host "    WinDivert drivers saved to $installDir" -ForegroundColor Green

Write-Host "[4/7] Installing AuthnullSSP DLL..." -ForegroundColor Cyan
$sspDest = "$env:SystemRoot\System32\AuthnullSSP.dll"
# LSASS keeps the SSP loaded until a reboot, so an installed copy cannot be replaced while
# Windows runs. Same file: nothing to do. Different: keep the old one and say a reboot is due.
$sspTmp = "$env:TEMP\AuthnullSSP.dll.download"
Invoke-WebRequest -Uri $sspDllUrl -OutFile $sspTmp -UseBasicParsing
if ((Test-Path $sspDest) -and ((Get-FileHash $sspDest).Hash -eq (Get-FileHash $sspTmp).Hash)) {
    Remove-Item $sspTmp -Force
    Write-Host "    AuthnullSSP.dll is already current." -ForegroundColor Green
} else {
    try {
        Move-Item -Path $sspTmp -Destination $sspDest -Force
        Write-Host "    AuthnullSSP.dll copied to $sspDest" -ForegroundColor Green
    } catch {
        Write-Warning "AuthnullSSP.dll is in use by LSASS and was not replaced. Reboot, then run this script again to update it. The new copy is at $sspTmp"
    }
}

# Register AuthnullSSP as an LSA Security Package
$lsaKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Lsa"
$current = (Get-ItemProperty -Path $lsaKey -Name "Security Packages")."Security Packages"
if ($current -notcontains $sspDll) {
    $updated = $current + $sspDll
    Set-ItemProperty -Path $lsaKey -Name "Security Packages" -Value $updated
    Write-Host "    AuthnullSSP registered in LSA Security Packages." -ForegroundColor Green
} else {
    Write-Host "    AuthnullSSP already registered in LSA Security Packages." -ForegroundColor Yellow
}

Write-Host "[5/7] Installing Windows service..." -ForegroundColor Cyan
$existing = Get-Service -Name $svcName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host "    Removing existing service..." -ForegroundColor Yellow
    Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
    & sc.exe delete $svcName | Out-Null
    Start-Sleep -Seconds 2
}
New-Service -Name $svcName `
            -BinaryPathName "`"$exePath`"" `
            -DisplayName "Authnull DC Sensor" `
            -Description "Authnull AD Shield - Domain Controller authentication sensor" `
            -StartupType Automatic
# Auto-restart on crash: after 5s, 10s, then 30s
& sc.exe failure $svcName reset= 86400 actions= restart/5000/restart/10000/restart/30000 | Out-Null
Write-Host "    Service registered." -ForegroundColor Green

Write-Host "[6/7] Starting service..." -ForegroundColor Cyan
Start-Service -Name $svcName

$svc = Get-Service -Name $svcName
Write-Host "    Service status: $($svc.Status)" -ForegroundColor Green

Write-Host ""
Write-Host "[7/7] Reboot required." -ForegroundColor Yellow
Write-Host "    AuthnullSSP.dll is registered but will not load into LSASS until the DC is rebooted."
Write-Host "    Schedule a reboot at your earliest maintenance window to activate NTLM enforcement."
Write-Host ""
$reboot = Read-Host "Reboot now? (y/n)"
if ($reboot -eq "y") {
    Write-Host "Rebooting..." -ForegroundColor Yellow
    Restart-Computer -Force
} else {
    Write-Host ""
    Write-Host "Installation complete. Reboot the DC to activate NTLM enforcement." -ForegroundColor Green
    Write-Host ""
    Write-Host "To verify after reboot:"
    Write-Host "  Get-Service AuthnullDCSensor"
    Write-Host "  Get-EventLog -LogName Application -Source AuthnullDCSensor -Newest 20"
}
