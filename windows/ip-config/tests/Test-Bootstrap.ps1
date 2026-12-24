#Requires -Version 5.1
# Common checks and local packages come from tools\BootstrapTest.ps1: nothing is downloaded. In the
# packages the UI is a copy of whoami.exe: no adapter is read or changed.
. (Join-Path $PSScriptRoot '..\..\..\tools\BootstrapTest.ps1') -Bootstrap (Join-Path $PSScriptRoot '..\bootstrap.ps1') -Name 'IPConfig'

$fakeDownload.File = New-Package 'no-ui' @{ 'IPConfig.ps1' = '# stub' }
Assert-True ((Invoke-Bootstrap @{}) -like '*incompleto: manca DaScript-IPConfig.exe*') 'Package without UI not rejected.'
$fakeDownload.File = New-Package 'no-worker' @{ 'DaScript-IPConfig.exe' = $ui }
Assert-True ((Invoke-Bootstrap @{}) -like '*incompleto: manca IPConfig.ps1*') 'Package without worker not rejected.'
$fakeDownload.File = New-Package 'complete' @{ 'DaScript-IPConfig.exe' = $ui; 'IPConfig.ps1' = '# stub' }
Assert-True ((Invoke-Bootstrap @{}) -eq '') 'Complete package not started.'
# The stand-in rejects "preview": the exit code proves the argument reached the UI and is reported.
Assert-True ((Invoke-Bootstrap @{ Preview = $true }) -like '*terminato con codice*') 'Preview argument or exit code lost.'

Complete-BootstrapTest 'local packages; nothing downloaded, no adapter read or changed'
