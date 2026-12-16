#Requires -Version 5.1
# Network-free: Invoke-WebRequest is replaced by local packages, so nothing is downloaded. In the
# packages the UI is a copy of whoami.exe: no adapter is read or changed.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$bootstrap = Join-Path $PSScriptRoot '..\bootstrap.ps1'
$script:checks = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}

$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path $bootstrap).Path, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'bootstrap.ps1 does not parse.'
# Run through "irm | iex", exit would close the operator's console.
Assert-True (@($ast.FindAll({ param($n) $n -is [Management.Automation.Language.ExitStatementAst] }, $true)).Count -eq 0) 'bootstrap.ps1 must not call exit.'
Assert-True ($ast.Extent.Text -notmatch 'Sha256|Get-FileHash|releases/download/') 'bootstrap.ps1 still pins a release or its hashes.'

$work = Join-Path ([IO.Path]::GetTempPath()) ('DaScript-tests-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $work)
Add-Type -AssemblyName System.IO.Compression.FileSystem
function New-Package([string]$Name, [hashtable]$Files) {
    $dir = Join-Path $work $Name
    [void](New-Item -ItemType Directory -Path $dir)
    foreach ($f in $Files.GetEnumerator()) {
        if ($f.Value -is [IO.FileInfo]) { Copy-Item -LiteralPath $f.Value.FullName -Destination (Join-Path $dir $f.Key) }
        else { [IO.File]::WriteAllText((Join-Path $dir $f.Key), $f.Value) }
    }
    $zip = Join-Path $work "$Name.zip"
    [IO.Compression.ZipFile]::CreateFromDirectory($dir, $zip)
    return $zip
}
$ui = Get-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\whoami.exe')
$complete = New-Package 'complete' @{ 'DaScript-IPConfig.exe' = $ui; 'IPConfig.ps1' = '# stub' }
$noWorker = New-Package 'no-worker' @{ 'DaScript-IPConfig.exe' = $ui }
$noUI = New-Package 'no-ui' @{ 'IPConfig.ps1' = '# stub' }
$invalid = Join-Path $work 'invalid.zip'
[IO.File]::WriteAllText($invalid, 'not a zip archive')

# Found by dynamic scoping from inside bootstrap.ps1 (its own $script: scope is a different one).
$requestLog = [Collections.Generic.List[string]]::new()
$fakeDownload = @{ File = $null }
function Invoke-WebRequest {
    param($Uri, [switch]$UseBasicParsing, $OutFile)
    $requestLog.Add([string]$Uri)
    if (-not $fakeDownload.File) { throw [Net.WebException]::new('The remote server returned an error: (404) Not Found.') }
    Copy-Item -LiteralPath $fakeDownload.File -Destination $OutFile
}
function Get-StagingDirs { @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'DaScript-*' | Where-Object { $_.Name -match '^DaScript-[0-9a-f]{32}$' } | ForEach-Object FullName) }
function Invoke-Bootstrap([hashtable]$Arguments) {
    $requestLog.Clear()
    try { & $bootstrap @Arguments 3>$null | Out-Null; return '' } catch { return $_.Exception.Message }
}

$before = Get-StagingDirs
$saved = $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432
try {
    # One ZIP per native architecture, also from 32-bit PowerShell on 64-bit Windows; a failed download stops.
    foreach ($case in @(@('AMD64', $null, 'amd64'), @('ARM64', $null, 'arm64'), @('x86', $null, '386'), @('x86', 'AMD64', 'amd64'), @('x86', 'ARM64', 'arm64'))) {
        $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432 = $case[0], $case[1]
        $message = Invoke-Bootstrap @{}
        $name = "DaScript-IPConfig-$($case[2]).zip"
        Assert-True ($message -like "Download di $name non riuscito*404*") "Failed download not reported for $($case[0])/$($case[1]): $message"
        Assert-True ($requestLog.Count -eq 1 -and $requestLog[0] -eq "https://github.com/Capobuf/DaScript/releases/latest/download/$name") "Unexpected download: $requestLog"
    }
    $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432 = 'IA64', $null
    $message = Invoke-Bootstrap @{ Preview = $true }
    Assert-True ($message -like '*non supportata*' -and $requestLog.Count -eq 0) "Unknown architecture: $message"
} finally { $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432 = $saved }

$fakeDownload.File = $invalid
Assert-True ((Invoke-Bootstrap @{}) -like '*non valido*') 'Unreadable package not rejected.'
$fakeDownload.File = $noUI
Assert-True ((Invoke-Bootstrap @{}) -like '*incompleto: manca DaScript-IPConfig.exe*') 'Package without UI not rejected.'
$fakeDownload.File = $noWorker
Assert-True ((Invoke-Bootstrap @{}) -like '*incompleto: manca IPConfig.ps1*') 'Package without worker not rejected.'
$fakeDownload.File = $complete
Assert-True ((Invoke-Bootstrap @{}) -eq '') 'Complete package not started.'
# The stand-in rejects "preview": the exit code proves the argument reached the UI and is reported.
Assert-True ((Invoke-Bootstrap @{ Preview = $true }) -like '*terminato con codice*') 'Preview argument or exit code lost.'

Assert-True (-not (Compare-Object @($before) @(Get-StagingDirs))) 'Staging folder left behind.'
Remove-Item -LiteralPath $work -Recurse -Force
Write-Output ("PASS: $script:checks bootstrap checks (local packages; nothing downloaded, no adapter read or changed).")
