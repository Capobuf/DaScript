#Requires -Version 5.1
<#
.SYNOPSIS
    Downloads the latest DaScript IP Config package from GitHub Releases and starts it.
.DESCRIPTION
    irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/ip-config/bootstrap.ps1' | iex
    Preview:
    & ([scriptblock]::Create((irm '<same URL>'))) -Preview
    Without administrator rights the adapters can be read, not changed.
    Trust rests on GitHub and on control of the repository: the package is not checked separately.
#>
[CmdletBinding()]
param(
    # Simulated adapters only: no elevation, network changes or saved settings.
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'

# Native architecture, also from a 32-bit PowerShell on 64-bit Windows.
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$package = @{ AMD64 = 'amd64'; ARM64 = 'arm64'; x86 = '386' }[$arch]
if (-not $package) { throw "Architettura non supportata: $arch." }
$package = "DaScript-IPConfig-$package.zip"
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
$elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $Preview -and -not $elevated) { Write-Warning 'Senza privilegi di amministratore le schede si possono leggere, non modificare.' }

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
    # The executable starts the worker IPConfig.ps1 from its own folder.
    $exe = Join-Path $staging 'DaScript-IPConfig.exe'
    foreach ($file in @($exe, (Join-Path $staging 'IPConfig.ps1'))) {
        if (-not [IO.File]::Exists($file)) { throw "Pacchetto $package incompleto: manca $(Split-Path -Leaf $file). Nessuna modifica." }
    }
    if ($Preview) { & $exe preview } else { & $exe }
    if ($LASTEXITCODE -ne 0) { throw "DaScript IP Config terminato con codice $LASTEXITCODE." }
} finally {
    # Never call exit here: it would close the console. Settings stay in %LOCALAPPDATA%.
    if (Test-Path -LiteralPath $staging) {
        try { Remove-Item -LiteralPath $staging -Recurse -Force }
        catch { Write-Warning "Cartella temporanea non rimossa: $staging ($($_.Exception.Message))" }
    }
}
