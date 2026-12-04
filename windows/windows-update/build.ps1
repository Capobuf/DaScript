#Requires -Version 5.1
<#
.SYNOPSIS
    Builds the release files into dist\ (TUI per architecture + WindowsUpdate.ps1) and prints their SHA256.
.DESCRIPTION
    Requires Go (see go.mod). Builds are reproducible (-trimpath, empty build id) with the same Go version.
    With -Release the tag and hashes are pinned in bootstrap.ps1; upload dist\* to that GitHub release.
    Also copies the native executable next to WindowsUpdate.ps1 for local runs (ignored by git).
.EXAMPLE
    .\build.ps1 -Release windows-update-v2.0.0
#>
param([string]$Release)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$dist = Join-Path $PSScriptRoot 'dist'
if (Test-Path -LiteralPath $dist) { Remove-Item -LiteralPath $dist -Recurse -Force }
[void](New-Item -ItemType Directory -Path $dist)

$env:GOOS = 'windows'
$env:CGO_ENABLED = '0'
try {
    foreach ($arch in @('amd64', 'arm64', '386')) {
        $env:GOARCH = $arch
        & go build -C $repo -trimpath -ldflags '-s -w -buildid=' -o (Join-Path $dist "DaScript-WindowsUpdate-$arch.exe") ./windows/windows-update/tui
        if ($LASTEXITCODE -ne 0) { throw "go build $arch non riuscito." }
    }
} finally { Remove-Item Env:GOOS, Env:GOARCH, Env:CGO_ENABLED -ErrorAction SilentlyContinue }
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'WindowsUpdate.ps1') -Destination $dist

$native = @{ AMD64='amd64'; ARM64='arm64'; x86='386' }[$(if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE })]
if ($native) { Copy-Item -LiteralPath (Join-Path $dist "DaScript-WindowsUpdate-$native.exe") -Destination (Join-Path $PSScriptRoot 'DaScript-WindowsUpdate.exe') -Force }

$files = @(Get-ChildItem -LiteralPath $dist -File | Sort-Object Name)
$files | ForEach-Object { '{0}  {1}' -f (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash, $_.Name }

if ($Release) {
    $bootstrap = Join-Path $PSScriptRoot 'bootstrap.ps1'
    $text = [IO.File]::ReadAllText($bootstrap)
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = @("`$Release = '$Release'", '$Sha256 = @{')
    $lines += $files | ForEach-Object { "    '{0}' = '{1}'" -f $_.Name, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
    $lines += '}'
    $pattern = '(?s)(# --- release ---\r?\n).*?(# --- end release ---)'
    if ($text -notmatch $pattern) { throw 'Blocco release non trovato in bootstrap.ps1.' }
    $block = ($lines -join $nl) + $nl
    $text = [regex]::Replace($text, $pattern, { param($m) $m.Groups[1].Value + $block + $m.Groups[2].Value })
    [IO.File]::WriteAllText($bootstrap, $text, [Text.UTF8Encoding]::new($false))
    Write-Host "bootstrap.ps1 fissato su $Release. Caricare dist\* nella release GitHub $Release."
}
