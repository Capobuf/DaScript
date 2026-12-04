#Requires -Version 5.1
<#
.SYNOPSIS
    Downloads a pinned, hash-verified DaScript Windows Update release and starts it.
.DESCRIPTION
    irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1' | iex
    With parameters:
    & ([scriptblock]::Create((irm '<same URL>'))) -Categories Ordinary,Drivers -AllowServerReboot
    & ([scriptblock]::Create((irm '<same URL>'))) -Preview
#>
[CmdletBinding()]
param(
    # Unattended start: Ordinary, Optional, Drivers, Firmware, FeatureUpdate, Windows11.
    [string[]]$Categories,
    [switch]$AllowServerReboot,
    # Simulated screens only: no elevation, Windows Update, tasks or restarts.
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'

# Pinned release: build.ps1 rewrites this block. Every file is checked against its SHA256.
# --- release ---
$Release = 'windows-update-v2.0.0'
$Sha256 = @{
    'DaScript-WindowsUpdate-386.exe' = '07D0CECD168DC2448A61890E2BDC8E02AD7844A8206EE2EAC0778588DD0ACF76'
    'DaScript-WindowsUpdate-amd64.exe' = '1A4A0C0544EC9F6E0938CD38F12E65F81A28A44798492C2C5A70E591CE8E2971'
    'DaScript-WindowsUpdate-arm64.exe' = '745041C0247D6A6CBCE1A2E3DFED19F3F606D9579B055925E63673B1F145003B'
    'WindowsUpdate.ps1' = 'BB63F94CCEC6F501077FFB2526CF8D4039974AB21B476916FE05D3913FDD4A0E'
}
# --- end release ---

function Save-ReleaseFile {
    param([string]$Name, [string]$Destination)
    $uri = "https://github.com/Capobuf/DaScript/releases/download/$Release/$Name"
    Invoke-WebRequest -Uri $uri -UseBasicParsing -OutFile $Destination
    $hash = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
    if (-not $Sha256[$Name] -or $hash -ne $Sha256[$Name]) {
        Remove-Item -LiteralPath $Destination -Force
        throw "Verifica di integrita' non riuscita per $Name ($Release): file scartato, nessuna modifica."
    }
}

# Native architecture, also from a 32-bit PowerShell on 64-bit Windows.
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$exeName = @{ AMD64='DaScript-WindowsUpdate-amd64.exe'; ARM64='DaScript-WindowsUpdate-arm64.exe'; x86='DaScript-WindowsUpdate-386.exe' }[$arch]
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
$elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $Preview -and -not $elevated) { throw 'Aprire Windows PowerShell come amministratore.' }
if ($Preview -and -not $exeName) { throw "Architettura non supportata dall'interfaccia: $arch." }

# PowerShell 5.1 on older .NET defaults may not offer TLS 1.2, which GitHub requires.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$staging = Join-Path ([IO.Path]::GetTempPath()) ('DaScript-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $staging)
try {
    if ($elevated) {
        # Verified files must not be swapped by non-elevated processes before they run.
        & "$env:SystemRoot\System32\icacls.exe" $staging /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Impossibile proteggere la cartella temporanea.' }
    }
    $exe = Join-Path $staging 'DaScript-WindowsUpdate.exe'
    if ($exeName) { Save-ReleaseFile $exeName $exe }
    else { Write-Warning "Architettura $arch senza interfaccia: avvio solo non interattivo (-Categories)." }
    if ($Preview) {
        & $exe preview
        return
    }
    $script = Join-Path $staging 'WindowsUpdate.ps1'
    Save-ReleaseFile 'WindowsUpdate.ps1' $script
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-RemoveSource')
    # -File passes each value as a string; the worker splits the comma-separated list.
    if ($Categories) { $arguments += @('-Categories', ($Categories -join ',')) }
    if ($AllowServerReboot) { $arguments += '-AllowServerReboot' }
    & $powershell @arguments
    if ($LASTEXITCODE -ne 0) { throw "DaScript Windows Update terminato con codice $LASTEXITCODE." }
} finally {
    # Normally already removed by -RemoveSource. Never call exit here: it would close the console.
    if (Test-Path -LiteralPath $staging) {
        try { Remove-Item -LiteralPath $staging -Recurse -Force }
        catch { Write-Warning "Cartella temporanea non rimossa: $staging ($($_.Exception.Message))" }
    }
}
