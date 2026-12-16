#Requires -Version 5.1
# Network-free: Invoke-WebRequest is replaced by local packages, so nothing is downloaded. In the
# packages the UI is a copy of whoami.exe and the worker a stub: nothing on the system changes.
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
$stub = 'param([switch]$RemoveSource, [string[]]$Categories, [switch]$AllowServerReboot) [IO.File]::WriteAllText($env:DASCRIPT_TEST_MARKER, "$RemoveSource|$Categories|$AllowServerReboot")'
$complete = New-Package 'complete' @{ 'DaScript-WindowsUpdate.exe' = $ui; 'WindowsUpdate.ps1' = $stub }
$incomplete = New-Package 'incomplete' @{ 'WindowsUpdate.ps1' = $stub }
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
    try { & $bootstrap @Arguments | Out-Null; return '' } catch { return $_.Exception.Message }
}
$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$before = Get-StagingDirs
$saved = $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432
try {
    # One ZIP per native architecture, also from 32-bit PowerShell on 64-bit Windows; a failed download stops.
    foreach ($case in @(@('AMD64', $null, 'amd64'), @('ARM64', $null, 'arm64'), @('x86', $null, '386'), @('x86', 'AMD64', 'amd64'), @('x86', 'ARM64', 'arm64'))) {
        $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432 = $case[0], $case[1]
        $message = Invoke-Bootstrap @{ Preview = $true }
        $name = "DaScript-WindowsUpdate-$($case[2]).zip"
        Assert-True ($message -like "Download di $name non riuscito*404*") "Failed download not reported for $($case[0])/$($case[1]): $message"
        Assert-True ($requestLog.Count -eq 1 -and $requestLog[0] -eq "https://github.com/Capobuf/DaScript/releases/latest/download/$name") "Unexpected download: $requestLog"
    }
    $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432 = 'IA64', $null
    $message = Invoke-Bootstrap @{ Preview = $true }
    Assert-True ($message -like '*non supportata*' -and $requestLog.Count -eq 0) "Unknown architecture: $message"
} finally { $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432 = $saved }

$fakeDownload.File = $invalid
Assert-True ((Invoke-Bootstrap @{ Preview = $true }) -like '*non valido*') 'Unreadable package not rejected.'
$fakeDownload.File = $incomplete
Assert-True ((Invoke-Bootstrap @{ Preview = $true }) -like '*incompleto: manca DaScript-WindowsUpdate.exe*') 'Incomplete package not rejected.'
$fakeDownload.File = $complete
Assert-True ((Invoke-Bootstrap @{ Preview = $true }) -eq '') 'Preview of a complete package failed.'

$marker = Join-Path $work 'worker-arguments.txt'
$env:DASCRIPT_TEST_MARKER = $marker
try {
    $message = Invoke-Bootstrap @{ Categories = @('Ordinary', 'Drivers'); AllowServerReboot = $true }
    if ($elevated) {
        Assert-True ($message -eq '' -and [IO.File]::ReadAllText($marker) -eq 'True|Ordinary,Drivers|True') "Worker not started with the options: $message"
    } else {
        Assert-True ($message -like '*amministratore*' -and $requestLog.Count -eq 0 -and -not (Test-Path -LiteralPath $marker)) "Start without elevation: $message"
    }
} finally { Remove-Item Env:DASCRIPT_TEST_MARKER }

Assert-True (-not (Compare-Object @($before) @(Get-StagingDirs))) 'Staging folder left behind.'
Remove-Item -LiteralPath $work -Recurse -Force
Write-Output ("PASS: $script:checks bootstrap checks (local packages; nothing downloaded, no system changes; elevated: $elevated).")
