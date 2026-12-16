#Requires -Version 5.1
# Network-free: Invoke-WebRequest is replaced, so nothing is downloaded and nothing is started.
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
$release = ($ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$Release' }, $true) | Select-Object -First 1).Right.Extent.Text.Trim("'")

# Found by dynamic scoping from inside bootstrap.ps1 (its own $script: scope is a different one).
$requestLog = [Collections.Generic.List[string]]::new()
function Invoke-WebRequest {
    param($Uri, [switch]$UseBasicParsing, $OutFile)
    $requestLog.Add([string]$Uri)
    [IO.File]::WriteAllText($OutFile, 'tampered content')
}
function Get-StagingDirs { @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'DaScript-*' | Where-Object { $_.Name -match '^DaScript-[0-9a-f]{32}$' } | ForEach-Object FullName) }

$before = Get-StagingDirs
if (-not $release) {
    # Not pinned yet: a readable refusal, before any download.
    $message = ''
    try { & $bootstrap } catch { $message = $_.Exception.Message }
    Assert-True ($message -like '*Nessuna release*' -and $requestLog.Count -eq 0) "Unpinned bootstrap: $message"
} else {
    Assert-True ($release -match '^ip-config-v\d+\.\d+\.\d+$') 'Release tag is not in the ip-config-vX.Y.Z form.'
    foreach ($arguments in @(@{}, @{ Preview = $true })) {
        $requestLog.Clear()
        $message = ''
        try { & $bootstrap @arguments } catch { $message = $_.Exception.Message }
        Assert-True ($message -like '*integrita*') "Tampered download was not rejected: $message"
        Assert-True ($requestLog.Count -eq 1 -and $requestLog[0] -like "https://github.com/Capobuf/DaScript/releases/download/$release/DaScript-IPConfig-*.exe") 'Unexpected download URL.'
    }
    $saved = $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432
    try {
        $env:PROCESSOR_ARCHITECTURE = 'IA64'
        $env:PROCESSOR_ARCHITEW6432 = $null
        $message = ''
        try { & $bootstrap -Preview } catch { $message = $_.Exception.Message }
        Assert-True ($message -like '*non supportata*') 'Unknown architecture was not reported.'
    } finally { $env:PROCESSOR_ARCHITECTURE, $env:PROCESSOR_ARCHITEW6432 = $saved }
}
Assert-True (-not (Compare-Object @($before) @(Get-StagingDirs))) 'Staging folder left behind.'
Write-Output ("PASS: $script:checks bootstrap checks (synthetic downloads; nothing downloaded or started).")
