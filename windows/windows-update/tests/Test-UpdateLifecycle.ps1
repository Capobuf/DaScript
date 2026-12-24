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

# Machine information is read-only: run the real reader once before replacing it.
$machine = Get-MachineInfo
Assert-True ($machine.Host -eq $env:COMPUTERNAME -and $machine.Build -match '^\d+(\.\d+)?$') 'Machine information not read.'
Assert-True ($machine.IPv4 -eq '' -or $machine.IPv4 -match '^\d{1,3}(\.\d{1,3}){3}$') 'IPv4 not an address.'
Assert-True ($machine.MAC -eq '' -or $machine.MAC -match '^[0-9A-F]{2}(:[0-9A-F]{2}){5}$') 'MAC not in colon notation.'
# No blocking prompt in the unattended flow, and no cleanup success message.
$text = [IO.File]::ReadAllText((Resolve-Path $source))
Assert-True ($text -notmatch 'Read-Host|PauseAtEnd|Pulizia verificata') 'Prompt or cleanup success message in the worker.'

# Replace external side effects; keep real state files, locks, callbacks and control flow.
$realInitialize = (Get-Item Function:Initialize-Directory).ScriptBlock
$bootA, $bootB, $bootOld = ('a', 'b', '0' | ForEach-Object { 'boot:' + ($_ * 32) })
$script:testBootId = $bootA
function Get-BootId { return $script:testBootId }
function Get-SupportedPlatform { return $script:platform }
function Get-MachineInfo { return [pscustomobject]@{ Host='TEST'; IPv4='192.0.2.10'; MAC='00:00:5E:00:53:01'; Edition='Windows 11 Pro'; Release='24H2'; Build='26100.1' } }
function Test-UwfEnabled { return $false }
function Test-RebootRequired { return $script:rebootPending }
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
$script:CategoriesPath = Join-Path $script:Root 'categories.json'
$script:MonitorLockPath = Join-Path $script:Root 'monitor.lock'
$script:ControlLockName = 'Local\DaScript-tests-control-' + [Guid]::NewGuid().ToString('N')
$script:WorkerLockName = 'Local\DaScript-tests-worker-' + [Guid]::NewGuid().ToString('N')
$script:TaskName = 'Unused-test-task'
$script:MonitorTaskName = 'Unused-test-monitor'
$script:StateVersion = 8
$script:BootHive = [Microsoft.Win32.RegistryHive]::CurrentUser
$script:BootKey = 'Software\DaScript-tests-' + [Guid]::NewGuid().ToString('N')
$script:DaScriptVersion = '0.0.7'
$script:TerminalStates = @('Completed', 'CompletedWithExclusions', 'CompletedWithErrors', 'Blocked', 'Stopped')
$script:AllCategories = @('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate', 'Windows11')
$script:CategoryLabels = @{
    Ordinary='Ordinari'; Optional='Facoltativi'; Drivers='Driver'; Firmware='Firmware / BIOS'
    FeatureUpdate='Feature update'; Windows11='Upgrade a Windows 11'
}
$script:MaxReboots = 8
$script:MaxAttempts = 3
$script:OperationTimeoutMinutes = 180
$script:MaxEvents = 400
$script:State = $null
# WindowsUpdate.ps1 parameters read by Invoke-Start.
$Categories = $null
$AllowServerReboot = $false
$RemoveSource = $false
$script:platform = [pscustomobject]@{ IsServer=$false; IsWindows10=$false; IsWindows11=$true }
$script:restarts = 0
$script:restartExit = 0
$script:rebootPending = $false
$script:removedTasks = 0
$script:taskStarts = 0
$script:statusShown = 0
$script:tasks = @{}
$script:sleepHook = $null
$script:failCleanup = $false

function New-TestState {
    [void][IO.Directory]::CreateDirectory($script:Root)
    foreach ($path in @($script:StopPath, $script:CategoriesPath, $script:MonitorLockPath)) {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    $script:sleepHook = $null
    $state = [pscustomobject]@{
        Version=8; RunId=[Guid]::NewGuid().ToString('N'); Status='Running'; Phase='Queued'; Message=''; UpdatedUtc=''
        StartedUtc=[DateTime]::UtcNow.ToString('o'); Machine=(Get-MachineInfo); IsServer=$false; AllowServerReboot=$false
        AvailableCategories=@(New-CategoryList @('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate')); Categories=@('Ordinary')
        EmptyScans=0; Reboots=0; RebootRequests=0; RebootBootId=''; RebootRequestedUtc=''; RebootCommitted=$false
        ConsecutiveErrors=0; ActiveOperation=''; OperationBootId=''; OperationStartedUtc=''; OperationProcessId=0
        Progress=$null; StopRequested=$false; StopReason=''; Windows11UpgradeOffered=$false
        Queue=@(); Installed=@(); Skipped=@(); Failures=@(); Events=@(); EventSeq=0; ParentCreated=$false; CleanupError=''
    }
    $script:State = $state
    Save-State $state
    return $state
}
function New-TestJob {
    $job = [pscustomobject]@{
        IsCompleted=$false; Aborts=0; Cleaned=$false; FailProgress=$false
        Progress=[pscustomobject]@{ PercentComplete=42 }
    }
    $job | Add-Member ScriptMethod RequestAbort { $this.Aborts++ }
    $job | Add-Member ScriptMethod CleanUp { if (-not $this.IsCompleted) { throw 'Unsafe cleanup' }; $this.Cleaned = $true }
    $job | Add-Member ScriptMethod GetProgress {
        if ($this.FailProgress) { throw 'Synthetic progress error' }
        return $this.Progress
    }
    return $job
}
function New-TestProgress { return [pscustomobject]@{ Title='Update A'; KB='KB1'; Index=1; Count=2; Percent=$null } }
function Get-EventText { return (@((Get-State).Events | ForEach-Object { $_.Message }) -join "`n") }
# Holds monitor.lock the way the Go monitor does: open, no sharing.
function Open-MonitorLock { return [IO.File]::Open($script:MonitorLockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Read, [IO.FileShare]::None) }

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
    # A reader without delete sharing blocks the replacement: the save waits for it, and reports one that never lets go.
    $blocker = [IO.File]::Open($script:StatePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $script:sleepHook = { $blocker.Dispose() }
    try { $state.Phase = 'Verify'; Save-State $state } finally { $blocker.Dispose() }
    Assert-True ((Get-State).Phase -eq 'Verify') 'A momentary lock on the state lost the save.'
    $script:sleepHook = $null
    $blocker = [IO.File]::Open($script:StatePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { Assert-Throws { Save-State $state } } finally { $blocker.Dispose() }
    Assert-True (@(Get-ChildItem -LiteralPath $script:Root -Filter 'state.*.tmp').Count -eq 0) 'A failed save left its temporary file.'

    # Activity: tagged, numbered, no consecutive duplicates; the bounded list keeps numbering.
    $state = New-TestState
    $script:MaxEvents = 3
    foreach ($message in @('a', 'a', 'b', 'c', 'd')) { Write-Log $message 'INFO' }
    Write-Log 'd' 'WARN'
    Assert-True ((@($state.Events | ForEach-Object { '{0}{1}' -f $_.Seq, $_.Message }) -join ',') -eq '3c,4d,5d' -and $state.EventSeq -eq 5) 'Event numbering or deduplication.'
    Assert-True ($state.Events[2].Level -eq 'WARN') 'Event tag lost.'
    $script:MaxEvents = 400

    # Restart: stop before or at the decision wins; otherwise the state is committed before Windows is asked.
    $state = New-TestState
    [IO.File]::WriteAllText($script:StopPath, 'stop')
    Request-Restart $state 'test'
    Assert-True ($state.Status -eq 'Stopped' -and $script:restarts -eq 0 -and $state.StopReason -eq 'Operator') 'Stop before the decision did not prevent the restart.'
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
    $script:rebootPending = $true
    [IO.File]::WriteAllText($script:StopPath, 'stop')
    Assert-True (Test-StopRequested $state) 'Stop not detected.'
    Assert-True ($state.Message -like '*richiede un riavvio per completare*') 'Pending restart after a stop not reported.'
    $script:rebootPending = $false

    $state = New-TestState
    Request-Restart $state 'test'
    $saved = Get-State
    Assert-True ($saved.RebootCommitted -and $saved.Status -eq 'WaitingForReboot' -and $saved.RebootRequests -eq 1 -and $script:restarts -eq 1) 'Restart was not committed before shutdown.'
    Assert-True ($saved.Reboots -eq 0 -and $saved.RebootBootId -eq $bootA) 'Restart counted before it happened, or boot to leave not recorded.'
    Invoke-Stop
    Assert-True ((Get-State).Status -eq 'WaitingForReboot' -and [IO.File]::Exists($script:StopPath)) 'Late stop was not kept for the next boot.'
    Invoke-WorkerCore
    Assert-True ((Get-State).Status -eq 'WaitingForReboot') 'A pending restart was reported as stopped on the same boot.'
    $script:testBootId = $bootB
    Invoke-WorkerCore
    $saved = Get-State
    Assert-True ($saved.Status -eq 'Stopped' -and $saved.Reboots -eq 1) 'Stop was not applied before resumed work, or the verified restart was not counted.'
    $script:testBootId = $bootA

    $state = New-TestState
    $state.Status = 'WaitingForReboot'
    $state.RebootCommitted = $true
    $state.RebootBootId = $bootA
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
    $state.RebootRequests = 8
    Request-Restart $state 'test'
    Assert-True ($state.Status -eq 'Blocked' -and $script:restarts -eq $before) 'Restart limit ignored.'

    $state = New-TestState
    $starts = $script:taskStarts
    Invoke-Stop
    Assert-True ((Get-State).Status -eq 'Running' -and $script:taskStarts -gt $starts -and [IO.File]::Exists($script:StopPath)) 'Stop overwrote state or did not wake the worker.'

    # A WUA operation of unknown outcome blocks on the same boot; a new boot clears it before any work.
    $state = New-TestState
    $state.ActiveOperation = 'Install'
    $state.OperationBootId = $bootA
    Save-State $state
    Invoke-WorkerCore
    Assert-True ((Get-State).Status -eq 'Blocked' -and (Get-State).ActiveOperation -eq 'Install') 'Uncertain installation resumed on the same boot.'
    $state = New-TestState
    $state.ActiveOperation = 'Scan'
    $state.OperationBootId = $bootOld
    $state.Progress = New-TestProgress
    Save-State $state
    [IO.File]::WriteAllText($script:StopPath, 'stop')
    Invoke-WorkerCore
    $saved = Get-State
    Assert-True ($saved.Status -eq 'Stopped' -and -not $saved.ActiveOperation -and $null -eq $saved.Progress) 'New boot did not clear the old operation before the stop.'
    Assert-True ((Get-EventText) -like '*Scan precedente non concluso*nuovo avvio di Windows confermato*') 'Recovery event missing.'

    # Monitor: a held lock is a live monitor; a lock nobody holds is a monitor gone during the run.
    $state = New-TestState
    Assert-True (-not (Test-MonitorLost)) 'A missing lock (unattended run) counted as a lost monitor.'
    $lock = Open-MonitorLock
    try {
        Assert-True (-not (Test-MonitorLost)) 'A held lock counted as a lost monitor.'
        Invoke-WorkerCore # reaches the scan, refused here by the synthetic COM guard: a temporary error
        $saved = Get-State
        Assert-True ($saved.Status -eq 'Running' -and $saved.Phase -eq 'Retry' -and -not $saved.StopRequested) 'A live monitor stopped the run.'
        Assert-True ($saved.Machine.Host -eq 'TEST') 'Machine information not refreshed by the worker.'
    } finally { $lock.Dispose() }
    Invoke-WorkerCore
    $saved = Get-State
    Assert-True ($saved.Status -eq 'Stopped' -and $saved.StopReason -eq 'MonitorLost' -and $saved.Message -like 'Monitor chiuso*') 'A lost monitor did not stop the run.'
    Assert-True (-not [IO.File]::Exists($script:MonitorLockPath) -and [IO.File]::Exists($script:StopPath)) 'Lost monitor lock not removed or stop not recorded.'
    # A planned restart ends the monitor: at resume its stale lock is not a stop.
    $state = New-TestState
    $state.Status = 'WaitingForReboot'
    $state.RebootCommitted = $true
    $state.RebootBootId = $bootA
    $state.RebootRequestedUtc = [DateTime]::UtcNow.ToString('o')
    Save-State $state
    (Open-MonitorLock).Dispose()
    Invoke-WorkerCore
    Assert-True ((Get-State).Status -eq 'WaitingForReboot') 'A stale lock stopped a run waiting for its restart.'
    $script:testBootId = $bootB
    Invoke-WorkerCore
    $saved = Get-State
    Assert-True ($saved.Status -eq 'Running' -and -not $saved.StopRequested -and $saved.Reboots -eq 1 -and -not [IO.File]::Exists($script:MonitorLockPath)) 'Planned restart treated as a lost monitor.'
    Assert-True ((@($saved.Events | Where-Object { $_.Level -eq 'BOOT' }).Count -eq 1) -and (Get-EventText) -like '*Riavvio completato.*') 'Resume not reported.'
    $script:testBootId = $bootA

    # Categories chosen in the monitor: validated, applied to queue and exclusions, kept in the state across restarts.
    $state = New-TestState
    $state.Categories = @('Ordinary', 'Drivers')
    $state.Queue = @(
        [pscustomobject]@{ Id='o'; Title='Ordinary A'; KB='KB1'; Category='Ordinary'; Reason='' },
        [pscustomobject]@{ Id='d'; Title='Driver B'; KB=''; Category='Drivers'; Reason='' })
    $state.Skipped = @(
        [pscustomobject]@{ Id='p'; Title='Preview C'; KB=''; Category='Optional'; Reason='Categoria disattivata: Facoltativi' },
        [pscustomobject]@{ Id='b'; Title='Beta D'; KB=''; Category=''; Reason='Versione beta esclusa' })
    Save-State $state
    Sync-Categories $state
    Assert-True ((@($state.Categories) -join ',') -eq 'Ordinary,Drivers' -and $state.EventSeq -eq 0) 'Choice changed without a file.'
    [IO.File]::WriteAllText($script:CategoriesPath, '{"Categories":["Optional","Ordinary","Windows11","Unknown"]}')
    Sync-Categories $state
    $saved = Get-State
    Assert-True ((@($saved.Categories) -join ',') -eq 'Ordinary,Optional') 'Choice not validated against the available categories.'
    Assert-True ((@($saved.Queue | ForEach-Object { $_.Id }) -join ',') -eq 'o,p') 'Enabled category not queued.'
    Assert-True ((@($saved.Skipped | ForEach-Object { $_.Id + '=' + $_.Reason }) -join ',') -eq 'b=Versione beta esclusa,d=Categoria disattivata: Driver') 'Disabled category not excluded with its reason.'
    Assert-True ((Get-EventText) -like '*Categoria attivata: Facoltativi*Categoria disattivata: Driver*') 'Category change not reported.'
    $seq = $state.EventSeq
    Sync-Categories $state
    Assert-True ($state.EventSeq -eq $seq) 'An unchanged choice was reported again.'
    [IO.File]::WriteAllText($script:CategoriesPath, '{"Categories":[]}')
    Sync-Categories $state
    Assert-True (@((Get-State).Categories).Count -eq 0 -and @((Get-State).Queue).Count -eq 0) 'An empty choice left updates queued.'
    [IO.File]::WriteAllText($script:CategoriesPath, 'not json')
    Sync-Categories $state
    Assert-True ($state.Events[-1].Level -eq 'WARN' -and @($state.Categories).Count -eq 0) 'An unreadable choice changed the run or was not reported.'

    # WUA jobs: real percentage only; stop never interrupts an installation; choices apply while it runs.
    foreach ($invalid in @($null, '', -1, 101, 'NaN', 'not numeric', 1.5, $true)) {
        Assert-True ($null -eq (Get-WuaProgressNumber ([pscustomobject]@{ PercentComplete=$invalid }) 'PercentComplete' 100)) "Invalid percentage became progress: $invalid"
    }
    Assert-True ((Get-WuaProgressNumber ([pscustomobject]@{ PercentComplete=[decimal]::Parse('42.00', [Globalization.CultureInfo]::InvariantCulture) }) 'PercentComplete' 100) -eq 42) 'COM DECIMAL percentage rejected.'
    $unreadable = [pscustomobject]@{}
    $unreadable | Add-Member ScriptProperty PercentComplete { throw 'Synthetic getter failure' }
    Assert-True ($null -eq (Get-WuaProgressNumber $unreadable 'PercentComplete' 100)) 'Unreadable property fabricated progress.'

    $state = New-TestState
    $state.Categories = @('Ordinary', 'Drivers')
    $state.Progress = New-TestProgress
    $script:fakeJob = New-TestJob
    [IO.File]::WriteAllText($script:CategoriesPath, '{"Categories":["Ordinary"]}')
    [IO.File]::WriteAllText($script:StopPath, 'stop')
    $script:sleepHook = { $script:fakeJob.IsCompleted = $true }
    Assert-True (-not (Wait-WuaJob $state $script:fakeJob 'Install') -and $script:fakeJob.Aborts -eq 0) 'Stop interrupted an installation.'
    Assert-True ($state.Progress.Percent -eq 42 -and (@($state.Categories) -join ',') -eq 'Ordinary' -and $state.StopRequested) 'Progress, choice or stop not taken during an installation.'
    $script:fakeJob = New-TestJob
    Assert-True (-not (Wait-WuaJob $state $script:fakeJob 'Scan') -and $script:fakeJob.Aborts -eq 1) 'Scan did not request cooperative cancellation.'

    $state = New-TestState
    $state.Progress = New-TestProgress
    $script:OperationTimeoutMinutes = 0
    $script:fakeJob = New-TestJob
    $script:sleepHook = { $script:fakeJob.IsCompleted = $true }
    Assert-True ((Wait-WuaJob $state $script:fakeJob 'Install') -and $script:fakeJob.Aborts -eq 1) 'Timeout did not request WUA cancellation.'
    $script:fakeJob = New-TestJob
    $removed = $script:removedTasks
    Assert-True ((Wait-WuaJob $state $script:fakeJob 'Install' -AbortGraceSeconds 0) -and $state.Status -eq 'Blocked' -and $script:removedTasks -gt $removed) 'Unfinished cancellation was not blocked.'
    Assert-True ($state.Phase -eq 'OperationStillRunning' -and (Get-EventText) -like '*WUA non ha concluso*') 'Blocked operation not reported.'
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
    Assert-Throws { Invoke-WuaOperation $state $agent 'Download' (New-TestProgress) } '*Synthetic progress error*'
    Assert-True ($state.ActiveOperation -eq 'Download' -and -not $script:fakeJob.Cleaned -and $state.Progress.Title -eq 'Update A') 'Incomplete operation lost its recovery marker or was cleaned up.'

    # Outcomes: partial results are never reported as a full success.
    $script:State = $state = New-TestState
    $target = [pscustomobject]@{ IsWindows11=$true }
    $state.Skipped = @([pscustomobject]@{ Id='x'; Title='Excluded driver'; KB=''; Category='Drivers'; Reason='Categoria disattivata: Driver' })
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithExclusions' -and $state.Message -like '*esclusi non sono stati installati*') 'Exclusions were classified as errors.'
    $state.Failures = @([pscustomobject]@{ Id='y'; Resolved=$false })
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithErrors' -and $state.Events[-1].Level -eq 'ERROR') 'An actual failure was hidden by exclusions.'
    $state.Failures[0].Resolved = $true
    $state.Skipped = @()
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'Completed' -and $state.Events[-1].Level -eq 'OK') 'A resolved error prevented completion.'
    $state.Categories = @('Ordinary', 'Windows11')
    $target.IsWindows11 = $false
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithExclusions' -and $state.Message -like '*non offerto*') 'An unavailable upgrade was classified as a failure.'
    $state.Windows11UpgradeOffered = $true
    Complete-UpdateRun $state $target
    Assert-True ($state.Status -eq 'CompletedWithErrors' -and $state.Message -like '*offerto ma non completato*') 'An offered but incomplete upgrade was reported as completed.'

    # Start without a monitor: explicit categories, SYSTEM task, no overwrite of an active run.
    if (Test-Path -LiteralPath $script:Root) { Remove-Item -LiteralPath $script:Root -Recurse -Force }
    $Categories = @('Ordinary,Drivers')
    Invoke-Start
    $saved = Get-State
    Assert-True ($saved.Status -eq 'Running' -and (@($saved.Categories) -join ',') -eq 'Ordinary,Drivers') 'Start did not save the selection.'
    Assert-True ((@($saved.AvailableCategories | ForEach-Object { $_.Label }) -join ',') -eq 'Ordinari,Facoltativi,Driver,Firmware / BIOS,Feature update' -and $saved.Machine.IPv4 -eq '192.0.2.10') 'Categories or machine not recorded for the monitor.'
    $worker = $script:tasks[$script:TaskName]
    Assert-True ($null -ne $worker -and $worker.Principal.UserId -eq 'SYSTEM' -and @($worker.Trigger).Count -eq 2) 'Worker task definition.'
    Assert-True ($worker.Action.Arguments -like '*-Action Worker*' -and -not $script:tasks.ContainsKey($script:MonitorTaskName)) 'Unexpected task set for a non-interactive start.'
    Assert-True ([IO.File]::Exists($script:WorkerPath)) 'Worker copy missing.'
    Assert-True (@($saved.Events)[0].Message -like 'Avvio DaScript v0.0.7. Categorie: *') 'Release version not in the start event.'
    $shown = $script:statusShown
    Invoke-Start
    Assert-True ((Get-State).RunId -eq $saved.RunId -and $script:statusShown -eq $shown + 1) 'A second start overwrote or ignored the active run.'
    # An ended run of uncertain outcome keeps its state on the same boot; a new boot of Windows lets a new run start.
    $blocked = Get-State
    $blocked.Status, $blocked.ActiveOperation, $blocked.OperationBootId = 'Blocked', 'Install', $bootA
    $blocked.RebootCommitted, $blocked.RebootBootId = $true, $bootA
    Save-State $blocked
    $said = @(Invoke-Start 6>&1) -join ' '
    Assert-True ((Get-State).RunId -eq $saved.RunId -and $script:statusShown -eq $shown + 2) 'An uncertain outcome was discarded on the same boot.'
    Assert-True ($said -like '*esito incerto*riavviare*' -and $said -notlike '*gia'' attiva*') "An ended run was announced as active: $said"
    $script:testBootId = $bootB
    Invoke-Start
    $restarted = Get-State
    Assert-True ($restarted.RunId -ne $saved.RunId -and $restarted.Status -eq 'Running' -and -not $restarted.ActiveOperation -and -not $restarted.RebootCommitted) 'A new boot did not let a new run start.'
    $script:testBootId = $bootA
    $Categories = $null
    Remove-Item -LiteralPath $script:Root -Recurse -Force
    Assert-Throws { Invoke-Start } '*specificare -Categories*'
    $script:platform = [pscustomobject]@{ IsServer=$true; IsWindows10=$false; IsWindows11=$false }
    $Categories = @('Ordinary')
    Assert-Throws { Invoke-Start } '*-AllowServerReboot*'
    Assert-True (-not (Test-Path -LiteralPath $script:StatePath)) 'Server start without consent changed the system.'
    $script:platform = [pscustomobject]@{ IsServer=$false; IsWindows10=$true; IsWindows11=$false }

    # Start with a monitor: no questions, default categories (no Windows 11 upgrade), logon task, monitor opened.
    $realAvailable = (Get-Item Function:Test-MonitorAvailable).ScriptBlock
    $realMonitor = (Get-Item Function:Invoke-Monitor).ScriptBlock
    function Test-MonitorAvailable { param($Exe) return $true }
    function Invoke-Monitor { $script:monitorRuns++ }
    $script:monitorRuns = 0
    $Categories = $null
    $starts = $script:taskStarts
    Invoke-Start
    $saved = Get-State
    Assert-True ((@($saved.Categories) -join ',') -eq 'Ordinary,Optional,Drivers,Firmware,FeatureUpdate' -and @($saved.AvailableCategories).Count -eq 6) 'Defaults not used for an immediate start.'
    Assert-True ($script:monitorRuns -eq 1 -and $script:taskStarts -eq $starts + 1 -and $script:tasks.ContainsKey($script:MonitorTaskName)) 'Worker, monitor or logon task not started.'
    Set-Item Function:Test-MonitorAvailable $realAvailable
    Set-Item Function:Invoke-Monitor $realMonitor
    Remove-Item -LiteralPath $script:Root -Recurse -Force
    $script:platform = [pscustomobject]@{ IsServer=$false; IsWindows10=$false; IsWindows11=$true }

    $state = New-TestState
    Register-MonitorTask (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
    $monitor = $script:tasks[$script:MonitorTaskName]
    Assert-True ($monitor.Action.Arguments -like '*-Action Monitor') 'Monitor action.'
    Assert-True ($monitor.Principal.LogonType -eq 'Interactive' -and $monitor.Principal.RunLevel -eq 'Highest') 'Monitor needs an interactive elevated token.'
    Assert-True ($monitor.Trigger.UserId -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) 'Logon trigger is not limited to the initiating account.'

    # Monitor exit codes: the final screen waits for Enter only after a real end; cleanup is silent when verified.
    $realCleanup = (Get-Item Function:Wait-RunCleanup).ScriptBlock
    function Test-MonitorAvailable { param($Exe) return $true }
    function Wait-RunCleanup { param($LastState) $script:cleanupWaits++; return $false }
    function Wait-Close { param($Warned) $script:closes++ }
    $script:cleanupWaits = 0
    $script:closes = 0
    $script:ExePath = Join-Path $testBase 'fake-monitor.cmd'
    foreach ($case in @(@{ Code=0; Closes=1; Status=0 }, @{ Code=6; Closes=0; Status=1 }, @{ Code=1; Closes=0; Status=1 })) {
        $state = New-TestState
        [IO.File]::WriteAllText($script:ExePath, "@exit /b $($case.Code)`r`n")
        $closedBefore, $shown = $script:closes, $script:statusShown
        Invoke-Monitor 3>$null
        Assert-True ($script:closes -eq $closedBefore + $case.Closes -and $script:statusShown -eq $shown + $case.Status) "Monitor exit code $($case.Code) handled incorrectly (closes $script:closes, status $script:statusShown)."
    }
    $script:ExePath = Join-Path $script:Root $script:ExeName
    Set-Item Function:Test-MonitorAvailable $realAvailable
    Set-Item Function:Wait-RunCleanup $realCleanup
    $state = New-TestState
    $state.Status = 'Completed'
    $state.CleanupError = 'Synthetic'
    Save-State $state
    $out = @(Wait-RunCleanup $state 3>&1)
    Assert-True ($out[-1] -eq $true -and @($out | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count -eq 1) 'Cleanup failure not reported.'
    $state.CleanupError = ''
    $state.ActiveOperation = 'Install'
    Save-State $state
    $out = @(Wait-RunCleanup $state 3>&1)
    Assert-True ($out[-1] -eq $true -and "$($out[0])" -like '*conservato per sicurezza*') 'State kept for safety not reported.'
    Remove-Item -LiteralPath $script:Root -Recurse -Force
    $out = @(Wait-RunCleanup $state 3>&1 6>&1)
    Assert-True ($out.Count -eq 1 -and $out[0] -eq $false) 'Verified cleanup was not silent.'

    # Cleanup: only DaScript names, never with an uncertain operation or committed restart, exe lock reported.
    $state = New-TestState
    $state.Status = 'CompletedWithExclusions'
    $state.ParentCreated = $true
    Save-State $state
    [IO.File]::WriteAllText($script:WorkerPath, 'test worker')
    $script:failCleanup = $true
    Remove-RunArtifacts $state 3>$null
    Assert-True ([IO.File]::Exists($script:StatePath) -and (Get-State).CleanupError -like '*task cleanup failure*') 'Failed cleanup erased state or hid its error.'
    $script:failCleanup = $false
    [IO.File]::WriteAllText((Join-Path $script:Root 'unrelated.txt'), 'preserve')
    Remove-RunArtifacts $state 3>$null
    Assert-True ([IO.File]::Exists((Join-Path $script:Root 'unrelated.txt')) -and (Get-State).CleanupError -like '*non riconosciuto*') 'Cleanup removed an unrelated file.'
    [IO.File]::Delete((Join-Path $script:Root 'unrelated.txt'))
    [IO.File]::WriteAllText($script:ExePath, 'test exe')
    $lock = [IO.File]::Open($script:ExePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { Remove-RunArtifacts $state -ExeWaitSeconds 1 3>$null }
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
    foreach ($name in @('categories.json', 'monitor.lock', 'stop.request', ('categories.' + [Guid]::NewGuid().ToString('N') + '.tmp'))) {
        [IO.File]::WriteAllText((Join-Path $script:Root $name), 'x')
    }
    Remove-RunArtifacts $state
    Assert-True (-not (Test-Path -LiteralPath $script:Root) -and -not (Test-Path -LiteralPath (Split-Path -Parent $script:Root))) 'Cleanup left runtime files or the empty parent behind.'

    $state = New-TestState
    $state.Status = 'Completed'
    Save-State $state
    Invoke-Worker
    Assert-True (-not (Test-Path -LiteralPath $script:Root) -and (Test-Path -LiteralPath (Split-Path -Parent $script:Root))) 'Terminal worker cleanup removed too little or a pre-existing parent.'

    # Runtime folder: made for SYSTEM and Administrators only; one that grants or belongs to anybody else is refused.
    $parent = Split-Path -Parent $script:Root
    $sid = [Security.Principal.SecurityIdentifier]
    Remove-Item -LiteralPath $parent -Recurse -Force
    Assert-True (& $realInitialize) 'A new parent folder was not reported as created.'
    foreach ($path in @($parent, $script:Root)) {
        $acl = [IO.Directory]::GetAccessControl($path, 'Owner, Access')
        $who = @($acl.GetAccessRules($true, $true, $sid) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object) -join ','
        Assert-True ($acl.AreAccessRulesProtected -and $acl.GetOwner($sid).Value -eq 'S-1-5-32-544' -and $who -eq 'S-1-5-18,S-1-5-32-544') "Runtime folder open to others: $path ($who)."
    }
    Assert-True (-not (& $realInitialize)) 'An existing parent folder was reported as created.'
    $acl = [IO.Directory]::GetAccessControl($script:Root, 'Access')
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid::new('S-1-5-32-545'), 'Modify', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    [IO.Directory]::SetAccessControl($script:Root, $acl)
    Assert-Throws { Assert-RuntimeFolder } '*non riservata*\WindowsUpdate. Potrebbe*'
    Assert-Throws { & $realInitialize } '*non riservata*'
    [IO.Directory]::Delete($script:Root)
    $acl = [IO.Directory]::GetAccessControl($parent, 'Owner')
    $acl.SetOwner([Security.Principal.WindowsIdentity]::GetCurrent().User)
    [IO.Directory]::SetAccessControl($parent, $acl)
    Assert-Throws { Assert-RuntimeFolder } '*non riservata*\DaScript. Potrebbe*'
    Assert-Throws { & $realInitialize } '*non riservata*'
    Write-Output ("PASS: $script:checks lifecycle checks (synthetic jobs and monitor, native task definitions, temporary state/locks; no updates, restarts or registered tasks).")
} finally {
    # Delete only this test's verified temporary directory.
    $resolved = [IO.Path]::GetFullPath($testBase)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and [IO.Path]::GetFileName($resolved) -like 'DaScript-tests-*' -and (Test-Path -LiteralPath $resolved)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
