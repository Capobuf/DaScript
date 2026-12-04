#Requires -Version 5.1
# Run from an elevated Windows PowerShell: the run mutexes are restricted to SYSTEM and Administrators.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module ScheduledTasks -ErrorAction Stop
$tokens = $null
$errors = $null
$source = Join-Path $PSScriptRoot '..\WindowsUpdate.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
# Define functions only. WUA, task registration, restarts and the entry point are never executed.
foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    # Keep the source file on each function, so $PSCommandPath/$PSScriptRoot behave as in the script.
    Set-Item -Path "Function:\$($node.Name)" -Value $node.Body.GetScriptBlock()
}
$script:checks = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function Assert-Throws {
    param([scriptblock]$Operation, [string]$Expected = '*')
    try { & $Operation | Out-Null }
    catch {
        Assert-True ($_.Exception.Message -like $Expected) ('Unexpected error: ' + $_.Exception.Message)
        return
    }
    throw "Expected an exception: $Expected"
}

# Replace external side effects; keep real state files, locks, callbacks and control flow.
$script:testBootId = 'cimboot:100'
function Assert-Administrator { }
function Get-BootId { return $script:testBootId }
function Get-SupportedPlatform { return $script:platform }
function Test-UwfEnabled { return $false }
function Test-RebootRequired { return $false }
function Test-InteractiveConsole { return $false }
function Initialize-Directory { [void][IO.Directory]::CreateDirectory($script:Root); return $false }
function Invoke-SystemRestart { $script:restarts++; return $script:restartExit }
function Remove-TaskSafely {
    param($Name, [switch]$Strict)
    if ($script:failCleanup -and $Strict) { throw 'Synthetic task cleanup failure' }
    $script:removedTasks++
}
function Get-ScheduledTask { param($TaskName, $TaskPath, $ErrorAction) return [pscustomobject]@{ TaskName=$TaskName } }
function Start-ScheduledTask { param($TaskName) $script:taskStarts++ }
# The module is already imported, so this function takes precedence over its cmdlet.
function Register-ScheduledTask {
    param($TaskName, $Action, $Trigger, $Principal, $Settings, [switch]$Force)
    $script:tasks[$TaskName] = [pscustomobject]@{ Action=$Action; Trigger=$Trigger; Principal=$Principal; Settings=$Settings }
}
function New-Object {
    [CmdletBinding()]
    param([Parameter(Position=0)][string]$TypeName, [string]$ComObject)
    if ($ComObject) { throw 'Tests must never instantiate WUA COM objects.' }
    Microsoft.PowerShell.Utility\New-Object @PSBoundParameters
}
function Show-Status { $script:statusShown++ }
function Start-Sleep { param($Seconds, $Milliseconds) if ($script:sleepHook) { & $script:sleepHook } }

$testBase = Join-Path ([IO.Path]::GetTempPath()) ('DaScript-tests-' + [Guid]::NewGuid().ToString('N'))
$script:Root = Join-Path $testBase 'DaScript\WindowsUpdate'
$script:WorkerPath = Join-Path $script:Root 'WindowsUpdate.ps1'
$script:ExeName = 'DaScript-WindowsUpdate.exe'
$script:ExePath = Join-Path $script:Root $script:ExeName
$script:StatePath = Join-Path $script:Root 'state.json'
$script:BackupPath = Join-Path $script:Root 'state.json.bak'
$script:StopPath = Join-Path $script:Root 'stop.request'
$script:ControlLockName = 'Local\DaScript-tests-control-' + [Guid]::NewGuid().ToString('N')
$script:WorkerLockName = 'Local\DaScript-tests-worker-' + [Guid]::NewGuid().ToString('N')
$script:TaskName = 'Unused-test-task'
$script:MonitorTaskName = 'Unused-test-monitor'
$script:StateVersion = 6
$script:TerminalStates = @('Completed', 'CompletedWithExclusions', 'CompletedWithErrors', 'Blocked', 'Stopped')
$script:AllCategories = @('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate', 'Windows11')
$script:MaxReboots = 8
$script:MaxAttempts = 3
$script:OperationTimeoutMinutes = 180
$script:MaxEvents = 30
$script:State = $null
# WindowsUpdate.ps1 parameters read by Invoke-Start.
$Categories = $null
$AllowServerReboot = $false
$RemoveSource = $false
$PauseAtEnd = $false
$script:platform = [pscustomobject]@{ IsServer=$false; IsWindows10=$false; IsWindows11=$true; Caption='Windows 11 Pro'; Version='10.0.26100' }
$script:restarts = 0
$script:restartExit = 0
$script:removedTasks = 0
$script:taskStarts = 0
$script:statusShown = 0
$script:tasks = @{}
$script:sleepHook = $null
$script:failCleanup = $false

function New-TestState {
    [void][IO.Directory]::CreateDirectory($script:Root)
    if ([IO.File]::Exists($script:StopPath)) { [IO.File]::Delete($script:StopPath) }
    $script:sleepHook = $null
    $state = [pscustomobject]@{
        Version=6; RunId=[Guid]::NewGuid().ToString('N'); Status='Running'; Phase='Queued'; Message=''; UpdatedUtc=''
        StartedUtc=[DateTime]::UtcNow.ToString('o'); Host='TEST'; PlatformCaption='Windows 11 Pro'; PlatformVersion='10.0.26100'
        IsServer=$false; AllowServerReboot=$false; Categories=@('Ordinary'); MaxReboots=8
        Scans=0; EmptyScans=0; Reboots=0; RebootBootId=''; RebootRequestedUtc=''; RebootCommitted=$false
        ConsecutiveErrors=0; LastError=''; ActiveOperation=''; OperationBootId=''; OperationStartedUtc=''; OperationProcessId=0
        Progress=$null; Windows11UpgradeOffered=$false; Windows11UpgradeStatus='NotRequested'
        Installed=@(); Skipped=@(); Failures=@(); Events=@(); ParentCreated=$false; CleanupError=''
    }
    $script:State = $state
    Save-State $state
    return $state
}
function New-TestJob {
    $job = [pscustomobject]@{
        IsCompleted=$false; Aborts=0; Cleaned=$false; FailProgress=$false
        Progress=[pscustomobject]@{ PercentComplete=42; CurrentUpdateIndex=0; CurrentUpdatePercentComplete=21 }
    }
    $job | Add-Member ScriptMethod RequestAbort { $this.Aborts++ }
    $job | Add-Member ScriptMethod CleanUp { if (-not $this.IsCompleted) { throw 'Unsafe cleanup' }; $this.Cleaned = $true }
    $job | Add-Member ScriptMethod GetProgress {
        if ($this.FailProgress) { throw 'Synthetic progress error' }
        return $this.Progress
    }
    return $job
}
function Get-EventText { return (@((Get-State).Events | ForEach-Object { $_.Message }) -join "`n") }

try {
    Initialize-WuaCallback
    $callback = New-Object DaScript.WindowsUpdate.Callback
    $dispatch = [Runtime.InteropServices.Marshal]::GetIDispatchForObject($callback)
    try { Assert-True ($dispatch -ne [IntPtr]::Zero) 'Callback has no IDispatch interface.' }
    finally { [void][Runtime.InteropServices.Marshal]::Release($dispatch) }

    # One worker per machine: a second owner cannot acquire the worker mutex.
    $first = Enter-RunLock $script:WorkerLockName -TimeoutSeconds 0
    $otherThread = [PowerShell]::Create()
    try {
        [void]$otherThread.AddScript('param($name) $m = [Threading.Mutex]::OpenExisting($name); try { $owned = $m.WaitOne(0); if ($owned) { $m.ReleaseMutex() }; $owned } finally { $m.Dispose() }').AddArgument($script:WorkerLockName)
        $result = @($otherThread.Invoke())
        Assert-True (-not $otherThread.HadErrors -and $result.Count -eq 1 -and -not $result[0]) 'Another thread acquired the worker mutex.'
    } finally { $otherThread.Dispose(); Exit-RunLock $first }
    $second = Enter-RunLock $script:WorkerLockName -TimeoutSeconds 0
    Exit-RunLock $second
    $script:checks++

    # A reader holding the state open (as the Go monitor does) never blocks the atomic replacement.
    $state = New-TestState
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $reader = [IO.File]::Open($script:StatePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    try { $state.Phase = 'Scan'; Save-State $state } finally { $reader.Dispose() }
    Assert-True ((Get-State).Phase -eq 'Scan' -and [IO.File]::Exists($script:BackupPath)) 'State replacement failed with an open reader.'

    # Restart: stop before or at the decision wins; otherwise the state is committed before Windows is asked.
    $state = New-TestState
    [IO.File]::WriteAllText($script:StopPath, 'stop')
    Request-Restart $state 'test'
    Assert-True ($state.Status -eq 'Stopped' -and $script:restarts -eq 0) 'Stop before the decision did not prevent the restart.'
    $realEnterLock = (Get-Item Function:Enter-RunLock).ScriptBlock
    function Enter-RunLock {
        param($Name, $TimeoutSeconds = 5)
        $handle = & $realEnterLock $Name $TimeoutSeconds
        [IO.File]::WriteAllText($script:StopPath, 'stop')
        return $handle
    }
    $state = New-TestState
    Request-Restart $state 'test'
    Assert-True ($state.Status -eq 'Stopped' -and $script:restarts -eq 0) 'Final restart decision ignored a concurrent stop.'
    Set-Item Function:Enter-RunLock $realEnterLock

    $state = New-TestState
    Request-Restart $state 'test'
    $saved = Get-State
    Assert-True ($saved.RebootCommitted -and $saved.Status -eq 'WaitingForReboot' -and $saved.Reboots -eq 1 -and $script:restarts -eq 1) 'Restart was not committed before shutdown.'
    Assert-True ($saved.RebootBootId -eq 'cimboot:100') 'Restart did not record the boot to leave.'
    Invoke-Stop
    Assert-True ((Get-State).Status -eq 'WaitingForReboot' -and [IO.File]::Exists($script:StopPath)) 'Late stop was not kept for the next boot.'
    Invoke-WorkerCore
    Assert-True ((Get-State).Status -eq 'WaitingForReboot') 'A pending restart was reported as stopped on the same boot.'
    $script:testBootId = 'cimboot:200'
    Invoke-WorkerCore
    Assert-True ((Get-State).Status -eq 'Stopped') 'Stop was not applied before resumed work.'
    $script:testBootId = 'cimboot:100'

    $state = New-TestState
    $state.Status = 'WaitingForReboot'
    $state.RebootCommitted = $true
    $state.RebootBootId = 'cimboot:100'
    $state.RebootRequestedUtc = [DateTime]::UtcNow.AddMinutes(-20).ToString('o')
    Save-State $state
    Invoke-WorkerCore
    Assert-True ((Get-State).Status -eq 'Blocked') 'A missed restart was not reported.'

    $state = New-TestState
    $script:restartExit = 5
    Request-Restart $state 'test'
    Assert-True ($state.Status -eq 'Blocked' -and -not $state.RebootCommitted) 'Rejected restart was not reported.'
    $script:restartExit = 0
    $before = $script:restarts
    $state = New-TestState
    $state.IsServer = $true
    Request-Restart $state 'test'
    Assert-True ($state.Status -eq 'Blocked' -and $script:restarts -eq $before) 'Server restarted without consent.'
    $state = New-TestState
    $state.Reboots = 8
    Request-Restart $state 'test'
    Assert-True ($state.Status -eq 'Blocked' -and $script:restarts -eq $before) 'Restart limit ignored.'

    $state = New-TestState
    $starts = $script:taskStarts
    Invoke-Stop
    Assert-True ((Get-State).Status -eq 'Running' -and $script:taskStarts -gt $starts -and [IO.File]::Exists($script:StopPath)) 'Stop overwrote state or did not wake the worker.'

    # A WUA operation of unknown outcome blocks on the same boot; a new boot clears it before any work.
    $state = New-TestState
    $state.ActiveOperation = 'Install'
    $state.OperationBootId = 'cimboot:100'
    Save-State $state
    Invoke-WorkerCore
    Assert-True ((Get-State).Status -eq 'Blocked' -and (Get-State).ActiveOperation -eq 'Install') 'Uncertain installation resumed on the same boot.'
    $state = New-TestState
    $state.ActiveOperation = 'Scan'
    $state.OperationBootId = 'cimboot:50'
    $state.Progress = [pscustomobject]@{ Operation='Scan'; Index=$null; Count=0; Title=''; BatchPercent=$null; UpdatePercent=$null }
    Save-State $state
    [IO.File]::WriteAllText($script:StopPath, 'stop')
    Invoke-WorkerCore
    $saved = Get-State
    Assert-True ($saved.Status -eq 'Stopped' -and -not $saved.ActiveOperation -and $null -eq $saved.Progress) 'New boot did not clear the old operation before the stop.'
    Assert-True ((Get-EventText) -like '*Scan precedente non concluso*nuovo avvio di Windows confermato*') 'Recovery event missing.'

    # Outcomes.
    $script:State = $state = New-TestState
    $target = [pscustomobject]@{ IsWindows11=$true }
    $state.Skipped = @([pscustomobject]@{ Id='x'; Title='Excluded driver'; Reason='Categoria non selezionata: Drivers' })
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithExclusions' -and $state.Message -like '*Errori aperti: 0, esclusi: 1*') 'Exclusions were classified as errors.'
    $state.Failures = @([pscustomobject]@{ Id='y'; Resolved=$false })
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithErrors') 'An actual failure was hidden by exclusions.'
    $state.Failures[0].Resolved = $true
    $state.Skipped = @()
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'Completed') 'A resolved error prevented completion.'
    $state.Categories = @('Ordinary', 'Windows11')
    $target.IsWindows11 = $false
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithExclusions' -and $state.Windows11UpgradeStatus -eq 'NotOffered') 'An unavailable upgrade was classified as a failure.'
    $state.Windows11UpgradeOffered = $true
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithErrors' -and $state.Windows11UpgradeStatus -eq 'NotCompleted') 'An offered but incomplete upgrade was reported as completed.'

    # Real WUA batch percentage only; invalid or missing values never become progress.
    $updates = [Collections.ArrayList]@([pscustomobject]@{ Title='First update' }, [pscustomobject]@{ Title='Second update' })
    $raw = [pscustomobject]@{ PercentComplete=42; CurrentUpdateIndex=0; CurrentUpdatePercentComplete=21 }
    $sample = Get-WuaProgressSample $raw $updates 'Download'
    Assert-True ($sample.BatchPercent -eq 42 -and $sample.UpdatePercent -eq 21 -and $sample.Index -eq 0 -and $sample.Count -eq 2 -and $sample.Title -eq 'First update') 'Batch and update progress were conflated.'
    $raw.PercentComplete = [decimal]::Parse('42.00', [Globalization.CultureInfo]::InvariantCulture)
    Assert-True ((Get-WuaProgressSample $raw $updates 'Download').BatchPercent -eq 42) 'COM DECIMAL percentage rejected.'
    foreach ($invalid in @($null, '', -1, 101, 'NaN', 'not numeric', 1.5, $true)) {
        $raw.PercentComplete = $invalid
        $raw.CurrentUpdatePercentComplete = $invalid
        $sample = Get-WuaProgressSample $raw $updates 'Install'
        Assert-True ($null -eq $sample.BatchPercent -and $null -eq $sample.UpdatePercent) "Invalid percentage became progress: $invalid"
    }
    $raw.CurrentUpdateIndex = 2
    $sample = Get-WuaProgressSample $raw $updates 'Download'
    Assert-True ($null -eq $sample.Index -and $sample.Title -eq '') 'Out-of-range index produced a title.'
    Assert-True ($null -eq (Get-WuaProgressSample ([pscustomobject]@{}) $updates 'Download').BatchPercent) 'Missing properties fabricated progress.'
    $unreadable = [pscustomobject]@{}
    $unreadable | Add-Member ScriptProperty PercentComplete { throw 'Synthetic getter failure' }
    Assert-True ($null -eq (Get-WuaProgressSample $unreadable $updates 'Download').BatchPercent) 'Unreadable property fabricated progress.'

    $state = New-TestState
    $script:fakeJob = New-TestJob
    $script:polls = 0
    $script:sleepHook = {
        $script:polls++
        if ($script:polls -eq 1) { $script:fakeJob.Progress.CurrentUpdateIndex = 1 } else { $script:fakeJob.IsCompleted = $true }
    }
    $null = Wait-WuaJob $state $script:fakeJob 'Install' $updates
    Assert-True ($state.Progress.Title -eq 'Second update' -and (Get-EventText) -like '*Install 2/2: Second update*') 'Current update transition was lost.'

    $state = New-TestState
    $script:fakeJob = New-TestJob
    [IO.File]::WriteAllText($script:StopPath, 'stop')
    $script:sleepHook = { $script:fakeJob.IsCompleted = $true }
    Assert-True (-not (Wait-WuaJob $state $script:fakeJob 'Install' $updates) -and $script:fakeJob.Aborts -eq 0) 'Stop interrupted an installation.'
    $script:fakeJob = New-TestJob
    Assert-True (-not (Wait-WuaJob $state $script:fakeJob 'Scan') -and $script:fakeJob.Aborts -eq 1) 'Scan did not request cooperative cancellation.'

    $state = New-TestState
    $script:OperationTimeoutMinutes = 0
    $script:fakeJob = New-TestJob
    $script:sleepHook = { $script:fakeJob.IsCompleted = $true }
    Assert-True ((Wait-WuaJob $state $script:fakeJob 'Install' $updates) -and $script:fakeJob.Aborts -eq 1) 'Timeout did not request WUA cancellation.'
    $script:fakeJob = New-TestJob
    $removed = $script:removedTasks
    Assert-True ((Wait-WuaJob $state $script:fakeJob 'Install' $updates -AbortGraceSeconds 0) -and $state.Status -eq 'Blocked' -and $script:removedTasks -gt $removed) 'Unfinished cancellation was not blocked.'
    Assert-True ($state.Phase -eq 'OperationStillRunning') 'Blocked operation phase not reported.'
    $script:OperationTimeoutMinutes = 180

    $state = New-TestState
    $script:fakeJob = New-TestJob
    $script:fakeJob.IsCompleted = $true
    $agent = [pscustomobject]@{}
    $agent | Add-Member ScriptMethod BeginSearch { param($criteria, $callback, $context) return $script:fakeJob }
    $agent | Add-Member ScriptMethod EndSearch { param($job) return [pscustomobject]@{ ResultCode=2 } }
    $result = Invoke-WuaOperation $state $agent 'Scan'
    Assert-True ($result.Result.ResultCode -eq 2 -and $script:fakeJob.Cleaned -and -not $state.ActiveOperation -and $null -eq $state.Progress) 'Completed operation was not finalized.'
    $script:fakeJob = New-TestJob
    $script:fakeJob.FailProgress = $true
    $agent | Add-Member ScriptMethod BeginDownload { param($progress, $callback, $context) return $script:fakeJob }
    Assert-Throws { Invoke-WuaOperation $state $agent 'Download' } '*Synthetic progress error*'
    Assert-True ($state.ActiveOperation -eq 'Download' -and -not $script:fakeJob.Cleaned) 'Incomplete operation lost its recovery marker or was cleaned up.'

    # Start: explicit categories, SYSTEM task, no overwrite of an active run.
    if (Test-Path -LiteralPath $script:Root) { Remove-Item -LiteralPath $script:Root -Recurse -Force }
    $Categories = @('Ordinary,Drivers')
    Invoke-Start
    $saved = Get-State
    Assert-True ($saved.Status -eq 'Running' -and (@($saved.Categories) -join ',') -eq 'Ordinary,Drivers') 'Start did not save the selection.'
    $worker = $script:tasks[$script:TaskName]
    Assert-True ($null -ne $worker -and $worker.Principal.UserId -eq 'SYSTEM' -and @($worker.Trigger).Count -eq 2) 'Worker task definition.'
    Assert-True ($worker.Action.Arguments -like '*-Action Worker*' -and -not $script:tasks.ContainsKey($script:MonitorTaskName)) 'Unexpected task set for a non-interactive start.'
    Assert-True ([IO.File]::Exists($script:WorkerPath)) 'Worker copy missing.'
    $shown = $script:statusShown
    Invoke-Start
    Assert-True ((Get-State).RunId -eq $saved.RunId -and $script:statusShown -eq $shown + 1) 'A second start overwrote or ignored the active run.'
    $Categories = $null
    Remove-Item -LiteralPath $script:Root -Recurse -Force
    $script:platform = [pscustomobject]@{ IsServer=$true; IsWindows10=$false; IsWindows11=$false; Caption='Windows Server 2022'; Version='10.0.20348' }
    $Categories = @('Ordinary')
    Assert-Throws { Invoke-Start } '*-AllowServerReboot*'
    Assert-True (-not (Test-Path -LiteralPath $script:StatePath)) 'Server start without consent changed the system.'
    $Categories = $null
    Assert-Throws { Invoke-Start } '*specificare -Categories*'

    # TUI contract: stdout lines and exit codes of "select".
    $fake = Join-Path $testBase 'fake-select.cmd'
    foreach ($case in @(
        @{ Out='@echo Ordinary,Drivers'; Code=0; Server=$false; Expect='Ordinary,Drivers' },
        @{ Out='@echo Ordinary& echo AllowServerReboot'; Code=0; Server=$true; Expect='Ordinary+consent' },
        @{ Out='@echo Ordinary'; Code=0; Server=$true; Expect='throw' },
        @{ Out='@rem'; Code=3; Server=$false; Expect='cancel' },
        @{ Out='@rem'; Code=4; Server=$false; Expect='throw' },
        @{ Out='@rem'; Code=0; Server=$false; Expect='throw' }
    )) {
        [IO.File]::WriteAllText($fake, "$($case.Out)`r`n@exit /b $($case.Code)`r`n")
        $plat = [pscustomobject]@{ IsServer=$case.Server; IsWindows10=$false; IsWindows11=-not $case.Server; Caption='Test'; Version='10.0' }
        switch ($case.Expect) {
            'throw' { Assert-Throws { Invoke-Selection $plat $fake } }
            'cancel' { Assert-True ($null -eq (Invoke-Selection $plat $fake)) 'Cancel did not return null.' }
            'Ordinary+consent' { $sel = Invoke-Selection $plat $fake; Assert-True ((@($sel.Categories) -join ',') -eq 'Ordinary' -and $sel.AllowServerReboot) 'Server consent lost.' }
            default { $sel = Invoke-Selection $plat $fake; Assert-True ((@($sel.Categories) -join ',') -eq $case.Expect -and -not $sel.AllowServerReboot) 'Selection lost.' }
        }
    }
    Remove-Item -LiteralPath $fake

    $state = New-TestState
    $arguments = Register-MonitorTask (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    $monitor = $script:tasks[$script:MonitorTaskName]
    Assert-True ($monitor.Action.Arguments -like '*-Action Monitor -PauseAtEnd*') 'Monitor action.'
    Assert-True ($monitor.Principal.LogonType -eq 'Interactive' -and $monitor.Principal.RunLevel -eq 'Highest') 'Monitor needs an interactive elevated token.'
    Assert-True ($monitor.Trigger.UserId -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) 'Logon trigger is not limited to the initiating account.'

    # Cleanup: only DaScript names, never with an uncertain operation or committed restart, exe lock reported.
    $state = New-TestState
    $state.Status = 'CompletedWithExclusions'
    $state.ParentCreated = $true
    Save-State $state
    [IO.File]::WriteAllText($script:WorkerPath, 'test worker')
    $script:failCleanup = $true
    Remove-RunArtifacts $state
    Assert-True ([IO.File]::Exists($script:StatePath) -and (Get-State).CleanupError -like '*task cleanup failure*') 'Failed cleanup erased state or hid its error.'
    $script:failCleanup = $false
    [IO.File]::WriteAllText((Join-Path $script:Root 'unrelated.txt'), 'preserve')
    Remove-RunArtifacts $state
    Assert-True ([IO.File]::Exists((Join-Path $script:Root 'unrelated.txt')) -and (Get-State).CleanupError -like '*non riconosciuto*') 'Cleanup removed an unrelated file.'
    [IO.File]::Delete((Join-Path $script:Root 'unrelated.txt'))
    [IO.File]::WriteAllText($script:ExePath, 'test exe')
    $lock = [IO.File]::Open($script:ExePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { Remove-RunArtifacts $state -ExeWaitSeconds 1 }
    finally { $lock.Dispose() }
    Assert-True ([IO.File]::Exists($script:StatePath) -and (Get-State).CleanupError -like '*ancora in uso*') 'A running monitor executable was not reported.'
    $state.ActiveOperation = 'Install'
    Save-State $state
    Remove-RunArtifacts $state
    Assert-True ([IO.File]::Exists($script:StatePath)) 'Cleanup erased an uncertain operation.'
    $state.ActiveOperation = ''
    $state.RebootCommitted = $true
    Save-State $state
    Remove-RunArtifacts $state
    Assert-True ([IO.File]::Exists($script:StatePath)) 'Cleanup erased a committed restart.'
    $state.RebootCommitted = $false
    Save-State $state
    Remove-RunArtifacts $state
    Assert-True (-not (Test-Path -LiteralPath $script:Root) -and -not (Test-Path -LiteralPath (Split-Path -Parent $script:Root))) 'Cleanup left runtime files or the empty parent behind.'

    $state = New-TestState
    $state.Status = 'Completed'
    Save-State $state
    Invoke-Worker
    Assert-True (-not (Test-Path -LiteralPath $script:Root) -and (Test-Path -LiteralPath (Split-Path -Parent $script:Root))) 'Terminal worker cleanup removed too little or a pre-existing parent.'
    Write-Output ("PASS: $script:checks lifecycle checks (synthetic jobs and selection, native task definitions, temporary state/locks; no updates, restarts or registered tasks).")
} finally {
    # Delete only this test's verified temporary directory.
    $resolved = [IO.Path]::GetFullPath($testBase)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -like 'DaScript-tests-*' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
