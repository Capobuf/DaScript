#Requires -Version 5.1
# Common checks and local packages come from tools\BootstrapTest.ps1: nothing is downloaded. In the
# packages the UI is a copy of whoami.exe and the worker a stub: nothing on the system changes.
. (Join-Path $PSScriptRoot '..\..\..\tools\BootstrapTest.ps1') -Bootstrap (Join-Path $PSScriptRoot '..\bootstrap.ps1') -Name 'WindowsUpdate' -Arguments @{ Preview = $true }

$stub = 'param([switch]$RemoveSource, [string[]]$Categories, [switch]$AllowServerReboot) [IO.File]::WriteAllText($env:DASCRIPT_TEST_MARKER, "$RemoveSource|$Categories|$AllowServerReboot")'
$fakeDownload.File = New-Package 'incomplete' @{ 'WindowsUpdate.ps1' = $stub }
Assert-True ((Invoke-Bootstrap @{ Preview = $true }) -like '*incompleto: manca DaScript-WindowsUpdate.exe*') 'Incomplete package not rejected.'
$fakeDownload.File = New-Package 'complete' @{ 'DaScript-WindowsUpdate.exe' = $ui; 'WindowsUpdate.ps1' = $stub }
Assert-True ((Invoke-Bootstrap @{ Preview = $true }) -eq '') 'Preview of a complete package failed.'

$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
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

Complete-BootstrapTest "local packages; nothing downloaded, no system changes; elevated: $elevated"
