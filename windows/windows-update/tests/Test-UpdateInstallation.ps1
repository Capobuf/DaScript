#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Load only the tested functions; never execute Start/Worker or create real WUA objects.
$source = Join-Path $PSScriptRoot '..\WindowsUpdate.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$names = @('Get-Candidates','Get-UpdateId','Get-UpdateKB','Test-FeatureUpgrade','Get-UpdateCategory','Set-QueueByCategory',
    'New-CategoryList','Get-CategoryLabel','Install-Queue','Invoke-WuaOperation','Wait-WuaJob','Format-HResult',
    'Get-Failure','Add-Failure','Resolve-Failure')
foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($node.Name -in $names) { . ([scriptblock]::Create($node.Extent.Text)) }
}
$script:MaxAttempts = 3
$script:OperationTimeoutMinutes = 180
$script:CategoryLabels = @{ Ordinary='Ordinari'; Optional='Facoltativi'; Drivers='Driver'; Firmware='Firmware / BIOS' }
$script:checks = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function Save-State { param($State) }
function Get-BootId { return 'cimboot:100' }
function Initialize-WuaCallback { }
function Test-RebootRequired { return $false }
# Stop and category changes are injected through these hooks, checked by Install-Queue before each update.
function Test-StopRequested { param($State) return ($null -ne $script:stopAfter -and $script:installs.Count -ge $script:stopAfter) }
function Sync-Categories { param($State) if ($script:syncHook) { & $script:syncHook $State } }
function Request-Restart { param($State, $Reason) $script:restartRequests++ }
function Finish-Run { throw 'Unexpected end of run.' }
function Write-Log {
    param($Message, $Level='INFO')
    $script:log.Add([pscustomobject]@{Message=$Message; Level=$Level})
}
function New-Object {
    param([string]$TypeName, [string]$ComObject)
    if ($ComObject -eq 'Microsoft.Update.UpdateColl') { return ,([Collections.ArrayList]::new()) }
    if ($TypeName -eq 'DaScript.WindowsUpdate.Callback') { return [pscustomobject]@{} }
    throw 'Unexpected object creation in test.'
}
function New-TestUpdate {
    param([string]$Title, [bool]$CanRequestUserInput, [int]$ResultCode=2, [long]$HResult=0, [int]$Type=2)
    $update = [pscustomobject]@{
        Title=$Title; Identity=[pscustomobject]@{UpdateID=$Title; RevisionNumber=1}
        Type=$Type; IsBeta=$false; Categories=@(); BrowseOnly=$false; DriverClass='Net'; KBArticleIDs=@()
        InstallationBehavior=[pscustomobject]@{CanRequestUserInput=$CanRequestUserInput; Impact=0}
        EulaAccepted=$false; IsDownloaded=$false; NeedsRestart=$false
        TestResult=[pscustomobject]@{ResultCode=$ResultCode; HResult=$HResult; RebootRequired=$false}
    }
    $update | Add-Member ScriptMethod AcceptEula { $this.EulaAccepted=$true }
    return $update
}
function New-TestState {
    $script:log = [Collections.Generic.List[object]]::new()
    $script:downloads = [Collections.Generic.List[object]]::new()
    $script:installs = [Collections.Generic.List[object]]::new()
    $script:positions = [Collections.Generic.List[string]]::new()
    $script:stopAfter = $null
    $script:syncHook = $null
    $script:restartRequests = 0
    $script:installer.RebootRequiredBeforeInstallation = $false
    $script:state = [pscustomobject]@{
        AvailableCategories=@(New-CategoryList @('Ordinary', 'Optional', 'Drivers', 'Firmware'))
        Categories=@('Ordinary', 'Optional', 'Drivers', 'Firmware'); StartedUtc=[DateTime]::UtcNow.ToString('o')
        Queue=@(); Failures=@(); Skipped=@(); Installed=@(); Windows11UpgradeOffered=$false; Windows11UpgradeStatus='NotRequested'
        ActiveOperation=''; OperationBootId=''; OperationStartedUtc=''; OperationProcessId=0; Progress=$null; Phase=''; Message=''
    }
    return $script:state
}
function Select-TestUpdate {
    param($State, [object[]]$Updates)
    $collection = [pscustomobject]@{ Entries=$Updates; Count=$Updates.Count }
    $collection | Add-Member -MemberType ScriptMethod -Name Item -Value { param($index) return $this.Entries[$index] }
    return @(Get-Candidates $State ([pscustomobject]@{ Updates=$collection }) $script:platform)
}

$script:job = [pscustomobject]@{IsCompleted=$true; Cleanups=0}
$script:job | Add-Member ScriptMethod CleanUp { $this.Cleanups++ }
$script:downloader = [pscustomobject]@{Updates=$null}
$script:downloader | Add-Member ScriptMethod BeginDownload {
    param($progress, $callback, $context)
    $script:downloads.Add(@($this.Updates))
    return $script:job
}
$script:downloader | Add-Member ScriptMethod EndDownload {
    param($job)
    foreach ($update in $this.Updates) { $update.IsDownloaded=$true }
    $result = [pscustomobject]@{}
    $result | Add-Member ScriptMethod GetUpdateResult { param($index) return [pscustomobject]@{ResultCode=2; HResult=0} }
    return $result
}
$script:installer = [pscustomobject]@{
    Updates=$null; AllowSourcePrompts=$true; ForceQuiet=$false; IsBusy=$false; RebootRequiredBeforeInstallation=$false
}
$script:installer | Add-Member ScriptMethod BeginInstall {
    param($progress, $callback, $context)
    Assert-True ($this.ForceQuiet -and -not $this.AllowSourcePrompts) 'Unattended installation enabled prompts.'
    $script:installs.Add(@($this.Updates))
    $script:positions.Add(('{0}/{1} {2}' -f $script:state.Progress.Index, $script:state.Progress.Count, $script:state.Progress.Title))
    return $script:job
}
$script:installer | Add-Member ScriptMethod EndInstall {
    param($job)
    # The aggregate result deliberately succeeds: the update's own result must still be inspected.
    $result = [pscustomobject]@{ResultCode=2; RebootRequired=$false; Entries=@($this.Updates)}
    $result | Add-Member ScriptMethod GetUpdateResult { param($index) return $this.Entries[$index].TestResult }
    return $result
}
$session = [pscustomobject]@{}
$session | Add-Member ScriptMethod CreateUpdateDownloader { return $script:downloader }
$session | Add-Member ScriptMethod CreateUpdateInstaller { return $script:installer }
$script:platform = [pscustomobject]@{IsServer=$false; IsWindows10=$false; IsWindows11=$true}

# One WUA job per update, in scan order, each downloaded and installed alone.
$state = New-TestState
$driver = New-TestUpdate 'Realtek Semiconductor Corp. Driver Update (1030.52.1216.2025)' $true
$regular = New-TestUpdate 'Ordinary update (KB5000001)' $false -Type 1
$regular.KBArticleIDs = @('5000001')
$outcome = Install-Queue $state $session @(Select-TestUpdate $state @($driver, $regular))
Assert-True ($script:downloads.Count -eq 2 -and $script:downloads[0].Count -eq 1 -and $script:downloads[0][0] -eq $driver) 'Updates were not downloaded one at a time.'
Assert-True ($script:installs.Count -eq 2 -and $script:installs[1].Count -eq 1 -and $script:installs[1][0] -eq $regular) 'Updates were not installed one at a time.'
Assert-True (($script:positions -join '|') -eq ('1/2 ' + $driver.Title + '|2/2 ' + $regular.Title)) 'Queue position or title not reported.'
Assert-True ($driver.EulaAccepted -and $driver.IsDownloaded) 'Flagged update bypassed normal preparation.'
Assert-True ($outcome.Attempted -eq 2 -and $outcome.Installed -eq 2 -and @($state.Installed).Count -eq 2 -and @($state.Queue).Count -eq 0) 'Successful updates were not completed normally.'
Assert-True ($state.Installed[1].KB -eq 'KB5000001' -and $state.Failures.Count -eq 0) 'KB not recorded with the installed update.'
$notice = @($script:log | Where-Object { $_.Message -like 'Potrebbe richiedere input*' })
Assert-True ($notice.Count -eq 1 -and $notice[0].Level -eq 'INFO') 'Possible interaction was not purely informational.'
Assert-True ((@($script:log | ForEach-Object { $_.Level }) -join ',') -eq 'INFO,DL,DL,INST,OK,DL,DL,INST,OK') 'Activity tags for download and installation.'
Assert-True (-not $state.ActiveOperation -and $null -eq $state.Progress -and $script:job.Cleanups -eq 4) 'Asynchronous operations were not finalized.'
Assert-True ($script:restartRequests -eq 0) 'Restart requested without a WUA request.'

$cases = @(
    @{Code=4; HR=0x8024200A; Diagnostic='*WU_E_UH_CANREQUIREINPUT: intervento manuale necessario*'}
    @{Code=4; HR=0x80240020; Diagnostic='*WU_E_NO_INTERACTIVE_USER: intervento manuale necessario*'}
    @{Code=4; HR=0x80242004; Diagnostic='*WU_E_UH_DOESNOTSUPPORTACTION:*verifica dell''operatore*'}
)
foreach ($code in @(0,1,3,4,5)) {
    $cases += @{Code=$code; HR=0x80004005; Diagnostic='Result=*; HRESULT=0x80004005'}
}
foreach ($case in $cases) {
    $state = New-TestState
    $failed = New-TestUpdate 'Flagged failure' $true $case.Code $case.HR
    $other = New-TestUpdate 'Successful companion' $false
    $outcome = Install-Queue $state $session @(Select-TestUpdate $state @($failed, $other))
    Assert-True ($script:installs.Count -eq 2 -and $script:installs[1][0] -eq $other) 'One failing update prevented another installation attempt.'
    Assert-True ($outcome.Installed -eq 1 -and $state.Installed.Count -eq 1 -and $state.Installed[0].Title -eq $other.Title) 'Aggregate success hid an individual failure.'
    Assert-True ($state.Failures.Count -eq 1 -and $state.Skipped.Count -eq 0) 'Actual failure was lost or marked as an exclusion.'
    $failure = $state.Failures[0]
    Assert-True ($failure.Reason -like $case.Diagnostic -and $failure.Reason.Contains("Result=$($case.Code); HRESULT=$(Format-HResult $case.HR)")) 'Actual result or diagnostic was lost.'
    if ($case.HR -eq 0x80004005) {
        Assert-True ($failure.Reason -notlike '*intervento manuale*') 'Metadata falsely classified a generic failure as an interaction requirement.'
    }
    Assert-True ($failure.Stage -eq 'Install' -and $failure.Attempts -eq 1 -and -not $failure.Resolved) 'Existing failure bookkeeping changed.'
    Assert-True (@($script:log | Where-Object { $_.Level -eq 'ERROR' -and $_.Message -like '*Flagged failure*HRESULT=*' }).Count -eq 1) 'Failure not reported in the activity with its HRESULT.'
    # Retried at the next scan: success resolves the failure, the installed list has no duplicate.
    $failed.TestResult = [pscustomobject]@{ResultCode=2; HResult=0; RebootRequired=$false}
    $outcome = Install-Queue $state $session @(Select-TestUpdate $state @($failed, $other))
    Assert-True ($outcome.Installed -eq 2 -and $failure.Resolved -and $state.Installed.Count -eq 2) 'A successful retry left its failure open or duplicated an installation.'
}

$state = New-TestState
$failed = New-TestUpdate 'Only failed update' $true 4 0x8024200A
$outcome = Install-Queue $state $session @(Select-TestUpdate $state @($failed))
Assert-True ($outcome.Attempted -eq 1 -and $outcome.Installed -eq 0) 'A failed-only pass claimed progress.'
Assert-True ($state.Installed.Count -eq 0 -and $state.Failures.Count -eq 1) 'A failed-only pass recorded an installation.'

# Stop between updates: the current installation completes, no further update starts.
$state = New-TestState
$script:stopAfter = 1
$first, $second = (New-TestUpdate 'First' $false), (New-TestUpdate 'Second' $false)
$first.TestResult.RebootRequired = $true
$outcome = Install-Queue $state $session @(Select-TestUpdate $state @($first, $second))
Assert-True ($script:installs.Count -eq 1 -and $outcome.Installed -eq 1 -and $script:downloads.Count -eq 1) 'An update started after the stop.'
Assert-True ($script:restartRequests -eq 0 -and @($state.Queue).Count -eq 1) 'A restart was requested after the stop, or the queue was lost.'

# Category disabled while an update installs: its other updates do not start and are reported as excluded.
$state = New-TestState
$script:syncHook = { param($State) if ($script:installs.Count -eq 1) { $State.Categories = @('Ordinary'); Set-QueueByCategory $State } }
$outcome = Install-Queue $state $session @(Select-TestUpdate $state @((New-TestUpdate 'Driver one' $false), (New-TestUpdate 'Driver two' $false)))
Assert-True ($script:installs.Count -eq 1 -and $outcome.Attempted -eq 1) 'An update of a disabled category was installed.'
Assert-True (@($state.Skipped | Where-Object { $_.Title -eq 'Driver two' -and $_.Reason -eq 'Categoria disattivata: Driver' }).Count -eq 1) 'Disabled update not reported as excluded.'
# Enabled again before its turn: installed in the same pass.
$state = New-TestState
$state.Categories = @('Ordinary')
$script:syncHook = { param($State) if ($script:installs.Count -eq 1) { $State.Categories = @('Ordinary', 'Drivers'); Set-QueueByCategory $State } }
$pass = @(Select-TestUpdate $state @((New-TestUpdate 'Ordinary one' $false -Type 1), (New-TestUpdate 'Driver later' $false)))
Assert-True (@($state.Queue).Count -eq 1) 'Disabled category queued.'
$outcome = Install-Queue $state $session $pass
Assert-True ($script:installs.Count -eq 2 -and $script:installs[1][0].Title -eq 'Driver later' -and @($state.Skipped).Count -eq 0) 'A category enabled again was not installed.'

# Restart requested once, after the pass; an update needing a restart first goes back to the queue.
$state = New-TestState
$first, $second = (New-TestUpdate 'Needs restart' $false), (New-TestUpdate 'Plain' $false)
$first.TestResult.RebootRequired = $true
$null = Install-Queue $state $session @(Select-TestUpdate $state @($first, $second))
Assert-True ($script:installs.Count -eq 2 -and $script:restartRequests -eq 1) 'Restart not requested once after the pass.'
$state = New-TestState
$script:installer.RebootRequiredBeforeInstallation = $true
$outcome = Install-Queue $state $session @(Select-TestUpdate $state @((New-TestUpdate 'After restart' $false)))
Assert-True ($script:installs.Count -eq 0 -and $script:restartRequests -eq 1 -and $outcome.Attempted -eq 0) 'Pending restart did not come first.'
Assert-True (@($state.Queue | Where-Object { $_.Title -eq 'After restart' }).Count -eq 1) 'Update waiting for a restart left the queue.'
$script:installer.RebootRequiredBeforeInstallation = $false
Write-Output ("PASS: $script:checks installation checks (synthetic WUA objects/results; no updates or system changes).")
