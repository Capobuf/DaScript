#Requires -Version 5.1
<#
.SYNOPSIS
    Runs the checks that leave the system unchanged: Windows PowerShell 5.1 syntax of every
    script, the tests in windows\*\tests and go vet / go test. Stops at the first failure.
.DESCRIPTION
    Run from an elevated Windows PowerShell: Test-UpdateLifecycle.ps1 needs administrator rights.
    No updates, restarts, scheduled tasks or network changes; nothing is downloaded.
.EXAMPLE
    .\tools\test.ps1
#>
$ErrorActionPreference = 'Stop'
# The parser of the running host is the one checked: the field runs Windows PowerShell 5.1.
if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Eseguire da Windows PowerShell 5.1 (powershell.exe).' }
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$scripts = @(Get-ChildItem -LiteralPath (Join-Path $repo 'windows'), (Join-Path $repo 'tools') -Filter '*.ps1' -Recurse)
foreach ($file in $scripts) {
    $tokens = $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
    if ($errors) { throw "$($file.FullName): " + (($errors | ForEach-Object { "riga $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ') }
}
Write-Host "Sintassi Windows PowerShell $($PSVersionTable.PSVersion): $($scripts.Count) script."

function Invoke-Checked {
    # Only the exit code decides: Windows PowerShell 5.1 may turn the stderr of a program into errors.
    $ErrorActionPreference = 'Continue'
    & $args[0] $args[1..($args.Count - 1)]
    if ($LASTEXITCODE -ne 0) { throw "$($args -join ' '): non superato (codice $LASTEXITCODE)." }
}

foreach ($test in @(Get-ChildItem -Path (Join-Path $repo 'windows\*\tests\*.ps1') | Sort-Object FullName)) {
    Write-Host "== $($test.Directory.Parent.Name)\$($test.Name)"
    Invoke-Checked powershell.exe -NoProfile -ExecutionPolicy Bypass -File $test.FullName
}
Push-Location $repo
try {
    Invoke-Checked go vet ./...
    Invoke-Checked go test ./...
} finally { Pop-Location }
