#Requires -Version 5.1
<#
.SYNOPSIS
    Downloads the latest DaScript Windows Update package from GitHub Releases and starts it.
.DESCRIPTION
    irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/windows-update/bootstrap.ps1' | iex
    With parameters:
    & ([scriptblock]::Create((irm '<same URL>'))) -Categories Ordinary,Drivers -AllowServerReboot
    & ([scriptblock]::Create((irm '<same URL>'))) -Preview
    Trust rests on GitHub and on control of the repository: the package is not checked separately.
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

# Native architecture, also from a 32-bit PowerShell on 64-bit Windows.
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$package = @{ AMD64 = 'amd64'; ARM64 = 'arm64'; x86 = '386' }[$arch]
if (-not $package) { throw "Architettura non supportata: $arch." }
$package = "DaScript-WindowsUpdate-$package.zip"
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
$elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $Preview -and -not $elevated) { throw 'Aprire Windows PowerShell come amministratore.' }

# PowerShell 5.1 on older .NET defaults may not offer TLS 1.2, which GitHub requires.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$staging = Join-Path ([IO.Path]::GetTempPath()) ('DaScript-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $staging)
try {
    if ($elevated) {
        # Downloaded files must not be swapped by non-elevated processes before they run.
        & "$env:SystemRoot\System32\icacls.exe" $staging /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Impossibile proteggere la cartella temporanea.' }
    }
    $zip = Join-Path $staging $package
    $uri = "https://github.com/Capobuf/DaScript/releases/latest/download/$package"
    try { Invoke-WebRequest -Uri $uri -UseBasicParsing -OutFile $zip }
    catch { throw "Download di $package non riuscito ($($_.Exception.Message)). Se nessuna release DaScript e' ancora pubblicata, usare l'avvio locale del README. Nessuna modifica." }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    try { [IO.Compression.ZipFile]::ExtractToDirectory($zip, $staging) }
    catch { throw "Pacchetto $package non valido ($($_.Exception.GetBaseException().Message)). Nessuna modifica." }
    Remove-Item -LiteralPath $zip -Force
    $exe = Join-Path $staging 'DaScript-WindowsUpdate.exe'
    $script = Join-Path $staging 'WindowsUpdate.ps1'
    foreach ($file in @($exe, $script)) {
        if (-not [IO.File]::Exists($file)) { throw "Pacchetto $package incompleto: manca $(Split-Path -Leaf $file). Nessuna modifica." }
    }
    if ($Preview) {
        & $exe preview
        return
    }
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
