#Requires -Version 5.1
<#
.SYNOPSIS
    Downloads a pinned, hash-verified DaScript IP Config release and starts it.
.DESCRIPTION
    irm 'https://raw.githubusercontent.com/Capobuf/DaScript/main/windows/ip-config/bootstrap.ps1' | iex
    Preview:
    & ([scriptblock]::Create((irm '<same URL>'))) -Preview
    Without administrator rights the adapters can be read, not changed.
#>
[CmdletBinding()]
param(
    # Simulated adapters only: no elevation, network changes or saved settings.
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'

# Pinned release: build.ps1 -Release rewrites this block. Every file is checked against its SHA256.
# --- release ---
$Release = 'ip-config-v1.0.0'
$Sha256 = @{
    'DaScript-IPConfig-386.exe' = '878D4788D4D63B71A4586F62A84EEBB965FB46BAAA2F674CCF315EBE046F301C'
    'DaScript-IPConfig-amd64.exe' = '62074629053CFD21D913CBAAFE248276025498BA3564273CF3059A5A53236B73'
    'DaScript-IPConfig-arm64.exe' = 'B557F65EE73F3358BB474B1BBCB5A5EAA3F5A5F0E9EAC0494BC6A65D331A03B5'
    'IPConfig.ps1' = '9A3CDC2E166ABEB66E79002E94871F644EFE5420899622ABE73FC84C404A80B8'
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

if (-not $Release) { throw "Nessuna release di IP Config fissata in questo bootstrap: usare l'avvio locale descritto nel README." }
# Native architecture, also from a 32-bit PowerShell on 64-bit Windows.
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$exeName = @{ AMD64 = 'DaScript-IPConfig-amd64.exe'; ARM64 = 'DaScript-IPConfig-arm64.exe'; x86 = 'DaScript-IPConfig-386.exe' }[$arch]
if (-not $exeName) { throw "Architettura non supportata dall'interfaccia: $arch." }
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
$elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $Preview -and -not $elevated) { Write-Warning 'Senza privilegi di amministratore le schede si possono leggere, non modificare.' }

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
    $exe = Join-Path $staging 'DaScript-IPConfig.exe'
    Save-ReleaseFile $exeName $exe
    if ($Preview) {
        & $exe preview
    } else {
        # The executable starts the worker IPConfig.ps1 from its own folder.
        Save-ReleaseFile 'IPConfig.ps1' (Join-Path $staging 'IPConfig.ps1')
        & $exe
    }
    if ($LASTEXITCODE -ne 0) { throw "DaScript IP Config terminato con codice $LASTEXITCODE." }
} finally {
    # Never call exit here: it would close the console. Settings stay in %LOCALAPPDATA%.
    if (Test-Path -LiteralPath $staging) {
        try { Remove-Item -LiteralPath $staging -Recurse -Force }
        catch { Write-Warning "Cartella temporanea non rimossa: $staging ($($_.Exception.Message))" }
    }
}
