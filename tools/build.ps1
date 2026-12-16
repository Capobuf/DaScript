#Requires -Version 5.1
<#
.SYNOPSIS
    Builds the DaScript console UIs; with -Version also the release packages.
.DESCRIPTION
    Requires Go (version in go.mod).
    Without -Version: builds each script's UI for this PC next to its worker
    (windows\<folder>\DaScript-<Name>.exe, ignored by git) for local runs. No version is shown.
    With -Version: builds amd64, arm64 and 386 and writes dist\DaScript-<Name>-<arch>.zip with the
    UI and the worker, both stamped with the version. Every package is checked before the end.
.EXAMPLE
    .\tools\build.ps1
.EXAMPLE
    .\tools\build.ps1 -Version 0.0.1
#>
param([ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version)

$ErrorActionPreference = 'Stop'
# The scripts of the collection: one folder under windows\ with tui\ and the worker.
$Scripts = @(
    @{ Name = 'WindowsUpdate'; Folder = 'windows-update'; Worker = 'WindowsUpdate.ps1' }
    @{ Name = 'IPConfig'; Folder = 'ip-config'; Worker = 'IPConfig.ps1' }
)
$Architectures = @('amd64', 'arm64', '386')
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$hostArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$native = @{ AMD64 = 'amd64'; ARM64 = 'arm64'; x86 = '386' }[$hostArch]
if (-not $native) { throw "Architettura non supportata: $hostArch." }

function Invoke-GoBuild([hashtable]$Tool, [string]$Arch, [string]$Output) {
    $ldflags = '-s -w -buildid='
    if ($Version) { $ldflags += " -X github.com/Capobuf/DaScript/ui.Version=$Version" }
    $env:GOOS, $env:GOARCH, $env:CGO_ENABLED = 'windows', $Arch, '0'
    # Only the exit code decides: Windows PowerShell 5.1 may turn go's stderr (downloads) into errors.
    $ErrorActionPreference = 'Continue'
    try {
        # Reproducible with the same Go version: no paths or build id in the executable.
        & go build -C $repo -trimpath -ldflags $ldflags -o $Output "./windows/$($Tool.Folder)/tui"
        if ($LASTEXITCODE -ne 0) { throw "go build $($Tool.Name) $Arch non riuscito." }
    } finally { Remove-Item Env:GOOS, Env:GOARCH, Env:CGO_ENABLED -ErrorAction SilentlyContinue }
}

if (-not $Version) {
    foreach ($s in $Scripts) {
        $exe = Join-Path $repo "windows\$($s.Folder)\DaScript-$($s.Name).exe"
        Invoke-GoBuild $s $native $exe
        Write-Host "Compilato $exe (build locale, senza versione)."
    }
    return
}

$dist = Join-Path $repo 'dist'
if (Test-Path -LiteralPath $dist) { Remove-Item -LiteralPath $dist -Recurse -Force }
[void](New-Item -ItemType Directory -Path $dist)
Add-Type -AssemblyName System.IO.Compression.FileSystem
$stamp = "(?m)^(\`$(?:script:)?DaScriptVersion = )''"

foreach ($s in $Scripts) {
    $exeName = "DaScript-$($s.Name).exe"
    # The worker of every package carries the same version as the UI.
    $source = Join-Path $repo "windows\$($s.Folder)\$($s.Worker)"
    $bytes = [IO.File]::ReadAllBytes($source)
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [IO.File]::ReadAllText($source)
    if ([regex]::Matches($text, $stamp).Count -ne 1) { throw "$($s.Worker): riga `$DaScriptVersion = '' non trovata una sola volta." }
    $worker = [regex]::Replace($text, $stamp, "`${1}'$Version'")
    $tokens = $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($worker, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "$($s.Worker) non valido dopo l'inserimento della versione." }

    foreach ($arch in $Architectures) {
        $stage = Join-Path $dist "$($s.Name)-$arch"
        [void](New-Item -ItemType Directory -Path $stage)
        $exe = Join-Path $stage $exeName
        Invoke-GoBuild $s $arch $exe
        # Keep the source encoding: Windows PowerShell 5.1 reads a file without BOM as ANSI.
        [IO.File]::WriteAllText((Join-Path $stage $s.Worker), $worker, [Text.UTF8Encoding]::new($bom))
        if (((& go version -m $exe) -join "`n") -notmatch "GOARCH=$arch\b") { throw "$exeName ($arch): architettura non corrispondente." }
        # The -X path is the same for every architecture: the one this PC runs proves it.
        if ($arch -eq $native -and ((& $exe version) -join '') -ne $Version) { throw "$exeName ($arch): versione non incorporata." }

        $zip = Join-Path $dist "DaScript-$($s.Name)-$arch.zip"
        Compress-Archive -LiteralPath $exe, (Join-Path $stage $s.Worker) -DestinationPath $zip
        Remove-Item -LiteralPath $stage -Recurse -Force
        # Exactly the runtime files, with the names the bootstrap and the worker expect.
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $names = @($archive.Entries | ForEach-Object FullName | Sort-Object)
            if (($names -join '|') -ne ((@($exeName, $s.Worker) | Sort-Object) -join '|')) { throw "$zip contiene: $($names -join ', ')." }
            $reader = [IO.StreamReader]::new(($archive.Entries | Where-Object FullName -eq $s.Worker).Open())
            try { $packed = $reader.ReadToEnd() } finally { $reader.Dispose() }
            if ($packed -ne $worker) { throw "$zip`: worker diverso da quello preparato." }
        } finally { $archive.Dispose() }
        Write-Host ('{0}  {1:N0} byte' -f (Split-Path -Leaf $zip), (Get-Item -LiteralPath $zip).Length)
    }
}
