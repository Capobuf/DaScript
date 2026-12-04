#Requires -Version 5.1
<#
.SYNOPSIS
    Installs Windows updates by category, restarting and resuming until no eligible update is left.
.DESCRIPTION
    Uses the Windows Update Agent API and the configured Windows Update/WSUS source.
    The worker runs as SYSTEM from a temporary scheduled task and removes every DaScript
    artifact when the run ends. Stop is cooperative: an installation is never interrupted.
.EXAMPLE
    .\WindowsUpdate.ps1
    Interactive console: category selection and monitor (DaScript-WindowsUpdate.exe next to the script).
.EXAMPLE
    .\WindowsUpdate.ps1 -Categories Ordinary,Drivers -AllowServerReboot
    Unattended start with explicit categories.
.EXAMPLE
    .\WindowsUpdate.ps1 -Action Status
#>
[CmdletBinding()]
param(
    [ValidateSet('Start', 'Worker', 'Monitor', 'Status', 'Stop')]
    [string]$Action = 'Start',
    # Ordinary, Optional, Drivers, Firmware, FeatureUpdate, Windows11 (comma separated with -File).
    [string[]]$Categories,
    [switch]$AllowServerReboot,
    # Used by bootstrap.ps1: delete the downloaded copies once installed in the runtime directory.
    [switch]$RemoveSource,
    # Used by the logon monitor task, which owns its console window.
    [switch]$PauseAtEnd
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:StateVersion = 6
$script:TaskName = 'DaScript-WindowsUpdate'
$script:MonitorTaskName = 'DaScript-WindowsUpdate-Monitor'
$script:Root = Join-Path $env:ProgramData 'DaScript\WindowsUpdate'
$script:WorkerPath = Join-Path $script:Root 'WindowsUpdate.ps1'
$script:ExeName = 'DaScript-WindowsUpdate.exe'
$script:ExePath = Join-Path $script:Root $script:ExeName
$script:StatePath = Join-Path $script:Root 'state.json'
$script:BackupPath = Join-Path $script:Root 'state.json.bak'
$script:StopPath = Join-Path $script:Root 'stop.request'
$script:ControlLockName = 'Global\DaScript-WindowsUpdate-Control'
$script:WorkerLockName = 'Global\DaScript-WindowsUpdate-Worker'
$script:TerminalStates = @('Completed', 'CompletedWithExclusions', 'CompletedWithErrors', 'Blocked', 'Stopped')
$script:AllCategories = @('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate', 'Windows11')
$script:MaxReboots = 8
$script:MaxAttempts = 3
$script:OperationTimeoutMinutes = 180
$script:MaxEvents = 30
$script:State = $null

function Assert-Administrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Aprire Windows PowerShell come amministratore.'
    }
}

function Get-SupportedPlatform {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $type = [int]$os.ProductType
    if ($type -notin @(1, 2, 3)) { throw 'Impossibile stabilire se Windows e'' client o server.' }
    $version = [version]$os.Version
    # Go 1.21+ (TUI) and this worker target Windows 10 / Server 2016 (build 14393) or later.
    if ($type -eq 1 -and $version -lt [version]'10.0') { throw 'Richiesto Windows 10 o successivo.' }
    if ($type -ne 1 -and $version -lt [version]'10.0.14393') { throw 'Richiesto Windows Server 2016 o successivo.' }
    # ProductType identifies servers without relying on localized edition names.
    return [pscustomobject]@{
        IsServer    = ($type -ne 1)
        IsWindows10 = ($type -eq 1 -and $version.Build -lt 22000)
        IsWindows11 = ($type -eq 1 -and $version.Build -ge 22000)
        Caption     = ([string]$os.Caption -replace '^Microsoft\s+', '')
        Version     = [string]$os.Version
    }
}

function Get-CategoryChoice {
    param([object]$Platform)
    # Applicable categories and defaults per platform; Server feature upgrades are never offered.
    if ($Platform.IsServer) {
        return [pscustomobject]@{ Available=@('Ordinary', 'Optional', 'Drivers', 'Firmware'); Default=@('Ordinary') }
    }
    $available = @('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate')
    if ($Platform.IsWindows10) { $available += 'Windows11' }
    return [pscustomobject]@{ Available=$available; Default=@('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate') }
}

function Resolve-Categories {
    param([object]$Platform, [string[]]$Requested)
    # powershell.exe -File passes "a,b" as one string: split before validating.
    $names = @($Requested | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $available = (Get-CategoryChoice $Platform).Available
    $selected = @()
    foreach ($name in $names) {
        $match = @($script:AllCategories | Where-Object { $_ -eq $name })
        if (-not $match) { throw ("Categoria sconosciuta: $name. Valori: " + ($script:AllCategories -join ', ')) }
        if ($match[0] -notin $available) {
            Write-Warning "Categoria non applicabile su questo sistema, ignorata: $($match[0])"
            continue
        }
        if ($match[0] -notin $selected) { $selected += $match[0] }
    }
    if (-not $selected) { throw 'Nessuna categoria applicabile selezionata.' }
    return $selected
}

function Enter-RunLock {
    param([string]$Name, [int]$TimeoutSeconds = 5)
    # Kernel objects leave no lock files and protect cleanup across Windows sessions.
    $security = [Security.AccessControl.MutexSecurity]::new()
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.MutexAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sid), 'FullControl', 'Allow'))
    }
    $created = $false
    $mutex = [Threading.Mutex]::new($false, $Name, [ref]$created, $security)
    try {
        try { $owned = $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds)) }
        catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw [TimeoutException]::new("Un'altra operazione DaScript e' in corso ($Name). Riprovare al termine.") }
        return $mutex
    } catch { $mutex.Dispose(); throw }
}

function Exit-RunLock {
    param([Threading.Mutex]$Mutex)
    if ($null -ne $Mutex) {
        try { $Mutex.ReleaseMutex() } finally { $Mutex.Dispose() }
    }
}

function Initialize-WuaCallback {
    if ('DaScript.WindowsUpdate.Callback' -as [type]) { return }
    # WUA accepts an Automation callback with DISPID 0. No PowerShell runs on COM threads.
    Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
namespace DaScript.WindowsUpdate {
    [ComVisible(true), ClassInterface(ClassInterfaceType.AutoDispatch)]
    public sealed class Callback {
        [DispId(0)] public void Invoke(object job, object args) { }
    }
}
'@
}

function Get-WuaProgressNumber {
    param([object]$Progress, [string]$Name, [decimal]$Maximum = [decimal]::MaxValue)
    try {
        $raw = $Progress.$Name
        # COM may return DECIMAL or other numeric types; accept only whole, in-range values.
        if ($raw -is [decimal]) {
            if ($raw -ge 0 -and $raw -le $Maximum -and [decimal]::Truncate($raw) -eq $raw) { return [decimal]::Truncate($raw) }
            return $null
        }
        $value = [decimal]0
        if ($null -ne $raw -and [string]$raw -match '^\d+$' -and
            [decimal]::TryParse([string]$raw, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$value) -and $value -le $Maximum) {
            return $value
        }
    } catch { }
    return $null
}

function Get-WuaProgressSample {
    param([object]$Progress, [object]$Updates, [string]$Operation)
    $sample = [pscustomobject]@{ Operation=$Operation; Index=$null; Count=0; Title=''; BatchPercent=$null; UpdatePercent=$null }
    $sample.BatchPercent = Get-WuaProgressNumber $Progress 'PercentComplete' 100
    if ($null -ne $Updates) { $sample.Count = [int]$Updates.Count }
    $index = Get-WuaProgressNumber $Progress 'CurrentUpdateIndex' ([int]::MaxValue)
    if ($null -ne $index -and $index -lt $sample.Count) {
        $sample.Index = [int]$index
        try { $sample.Title = [string]$Updates.Item([int]$index).Title } catch { }
        $sample.UpdatePercent = Get-WuaProgressNumber $Progress 'CurrentUpdatePercentComplete' 100
    }
    return $sample
}

function Wait-WuaJob {
    param([object]$State, [object]$Job, [string]$Operation, [object]$Updates, [int]$AbortGraceSeconds = 300)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $deadline = [DateTime]::Parse([string]$State.StartedUtc).ToUniversalTime().AddDays(7)
    $abortAt = $null
    $timedOut = $false
    $blocked = $false
    $lastMessage = ''
    $lastIndex = $null
    while (-not $Job.IsCompleted) {
        $stopRequested = Test-Path -LiteralPath $script:StopPath
        if ($clock.Elapsed.TotalMinutes -ge $script:OperationTimeoutMinutes -or [DateTime]::UtcNow -ge $deadline) { $timedOut = $true }
        # Search and download can be cancelled; an installation is always allowed to finish.
        if ($null -eq $abortAt -and ($timedOut -or ($stopRequested -and $Operation -ne 'Install'))) {
            $abortAt = $clock.Elapsed.TotalSeconds
            try { $Job.RequestAbort() }
            catch { Write-Log ('Richiesta di annullamento WUA non riuscita: ' + $_.Exception.Message) 'ERROR' }
        }
        if ($null -ne $abortAt -and -not $blocked -and ($clock.Elapsed.TotalSeconds - $abortAt) -ge $AbortGraceSeconds) {
            $blocked = $true
            $timedOut = $true
            $State.Status = 'Blocked'
            Remove-TaskSafely
        }
        if ($Operation -ne 'Scan') {
            try {
                $progress = $Job.GetProgress()
                if ($null -eq $progress) { throw 'WUA non ha restituito dati di avanzamento.' }
            } catch {
                Write-Log ("Lettura avanzamento $Operation non riuscita: " + $_.Exception.Message) 'ERROR'
                throw
            }
            $State.Progress = Get-WuaProgressSample $progress $Updates $Operation
            if ($null -ne $State.Progress.Index -and $State.Progress.Index -ne $lastIndex) {
                $lastIndex = $State.Progress.Index
                Write-Log ("$Operation $($lastIndex + 1)/$($State.Progress.Count): $($State.Progress.Title)")
            }
        }
        $message = "$Operation in corso."
        if ($blocked) {
            $message = 'WUA non ha concluso l''annullamento entro 5 minuti: l''operazione potrebbe essere ancora attiva. Nessun altro aggiornamento o riavvio automatico. Verifica dell''operatore necessaria.'
        } elseif ($timedOut) {
            $message = "$Operation oltre il tempo massimo: attesa dell'annullamento cooperativo di WUA."
        } elseif ($stopRequested) {
            $message = "Stop richiesto: attesa della conclusione dell'operazione $Operation."
        }
        $State.Phase = $(if ($blocked) { 'OperationStillRunning' } elseif ($null -ne $abortAt) { 'Cancelling' } else { $Operation })
        $State.Message = $message
        if ($message -ne $lastMessage) { Write-Log $message; $lastMessage = $message }
        Save-State $State
        Start-Sleep -Seconds 2
    }
    return $timedOut
}

function Invoke-WuaOperation {
    param([object]$State, [object]$Agent, [ValidateSet('Scan', 'Download', 'Install')][string]$Operation, [object]$Updates)
    Initialize-WuaCallback
    $callback = New-Object DaScript.WindowsUpdate.Callback
    $State.ActiveOperation = $Operation
    $State.OperationBootId = Get-BootId
    $State.OperationStartedUtc = [DateTime]::UtcNow.ToString('o')
    $State.OperationProcessId = $PID
    $State.Progress = $null
    Save-State $State
    $job = $null
    try {
        switch ($Operation) {
            'Scan' { $job = $Agent.BeginSearch('IsInstalled=0 and IsHidden=0', $callback, $null) }
            'Download' { $job = $Agent.BeginDownload($callback, $callback, $null) }
            'Install' { $job = $Agent.BeginInstall($callback, $callback, $null) }
        }
        $timedOut = Wait-WuaJob $State $job $Operation $Updates
        switch ($Operation) {
            'Scan' { $result = $Agent.EndSearch($job) }
            'Download' { $result = $Agent.EndDownload($job) }
            'Install' { $result = $Agent.EndInstall($job) }
        }
        return [pscustomobject]@{ Result=$result; TimedOut=$timedOut }
    } finally {
        # Never call CleanUp on an incomplete job or clear its recovery marker.
        if ($null -ne $job -and $job.IsCompleted) {
            $State.ActiveOperation = ''
            $State.Progress = $null
            Save-State $State
            $job.CleanUp()
        }
        [GC]::KeepAlive($callback)
    }
}

function Test-UwfEnabled {
    try {
        $uwf = @(Get-CimInstance -Namespace 'root/standardcimv2/embedded' -ClassName UWF_Filter -ErrorAction Stop)
    } catch {
        # StatusCode is numeric; NativeErrorCode exposes the locale-independent enum.
        if ($_.Exception -is [Microsoft.Management.Infrastructure.CimException] -and
            $_.Exception.NativeErrorCode -in @(
                [Microsoft.Management.Infrastructure.NativeErrorCode]::InvalidNamespace,
                [Microsoft.Management.Infrastructure.NativeErrorCode]::InvalidClass
            )) {
            return $false
        }
        throw ('Impossibile determinare lo stato di Unified Write Filter: ' + $_.Exception.Message)
    }
    return (@($uwf | Where-Object { [bool]$_.CurrentEnabled }).Count -gt 0)
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $Message = $Message -replace '[\r\n]+', ' '
    Write-Verbose "[$Level] $Message"
    if ($null -eq $script:State) { return }
    # A few recent events live in the state file only; the next Save-State persists them.
    $entry = [pscustomobject]@{ Time=[DateTime]::UtcNow.ToString('o'); Level=$Level; Message=$Message }
    $script:State.Events = @(@($script:State.Events) + @($entry) | Select-Object -Last $script:MaxEvents)
}

function Save-State {
    param([object]$State)
    $State.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
    $json = ConvertTo-Json -InputObject $State -Depth 6
    $temp = Join-Path $script:Root ('state.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
    try {
        if ([IO.File]::Exists($script:StatePath)) {
            # File.Replace keeps a recovery copy if the machine crashes mid-write.
            [IO.File]::Replace($temp, $script:StatePath, $script:BackupPath)
        } else {
            [IO.File]::Move($temp, $script:StatePath)
        }
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Read-JsonState {
    param([string]$Path)
    # FileShare.Delete permits atomic state replacement while a monitor reads it.
    $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
    try {
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        try { return ($reader.ReadToEnd() | ConvertFrom-Json) } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Get-State {
    if (-not (Test-Path -LiteralPath $script:StatePath)) { return $null }
    try {
        return (Read-JsonState $script:StatePath)
    } catch {
        if (Test-Path -LiteralPath $script:BackupPath) {
            Write-Warning 'Stato principale illeggibile: uso la copia precedente.'
            return (Read-JsonState $script:BackupPath)
        }
        throw
    }
}

function Set-Phase {
    param([object]$State, [string]$Phase, [string]$Message, [string]$Level = 'INFO')
    $State.Phase = $Phase
    $State.Message = $Message
    Write-Log $Message $Level
    Save-State $State
}

function Get-BootId {
    # Use the OS-reported boot time; event logs can roll over during a long uptime.
    try {
        $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -Property LastBootUpTime -ErrorAction Stop).LastBootUpTime
    } catch {
        throw ('Impossibile leggere l''ora di avvio di Windows da CIM: ' + $_.Exception.Message)
    }
    if ($boot -isnot [DateTime] -or $boot -eq [DateTime]::MinValue) {
        throw 'CIM non ha restituito un LastBootUpTime valido: avvio o ripresa non possono proseguire.'
    }
    return ('cimboot:{0}' -f $boot.ToUniversalTime().Ticks)
}

function Test-BootChanged {
    param([string]$Previous, [string]$Current)
    if ($Previous -notmatch '^cimboot:[1-9]\d{0,18}$' -or $Current -notmatch '^cimboot:[1-9]\d{0,18}$') {
        throw 'Identificativo di avvio assente o non valido: la ripresa richiede una verifica dell''operatore.'
    }
    foreach ($value in @($Previous, $Current)) {
        $ticks = 0L
        if (-not [long]::TryParse($value.Substring(8), [ref]$ticks) -or $ticks -gt [DateTime]::MaxValue.Ticks) {
            throw 'Identificativo di avvio non valido: la ripresa richiede una verifica dell''operatore.'
        }
    }
    return ($Previous -ne $Current)
}

function Format-HResult {
    param([long]$Value)
    return ('0x{0:X8}' -f ([uint32]($Value -band [long]4294967295)))
}

function Get-Failure {
    param([object]$State, [string]$Id)
    return @($State.Failures | Where-Object { $_.Id -eq $Id }) | Select-Object -First 1
}

function Add-Failure {
    param([object]$State, [string]$Id, [string]$Title, [string]$Stage, [string]$Reason)
    $old = Get-Failure $State $Id
    if ($null -eq $old) {
        $State.Failures = @($State.Failures) + @([pscustomobject]@{
            Id=$Id; Title=$Title; Stage=$Stage; Reason=$Reason; Attempts=1; Resolved=$false
        })
    } else {
        $old.Attempts = [int]$old.Attempts + 1
        $old.Stage = $Stage
        $old.Reason = $Reason
        $old.Resolved = $false
    }
    Write-Log ("{0}: {1}: {2}" -f $Stage, $Title, $Reason) 'ERROR'
    Save-State $State
}

function Resolve-Failure {
    param([object]$State, [string]$Id)
    $old = Get-Failure $State $Id
    if ($null -ne $old) { $old.Resolved = $true }
}

function Add-Skipped {
    param([object]$State, [string]$Id, [string]$Title, [string]$Reason)
    if (-not @($State.Skipped | Where-Object { $_.Id -eq $Id }).Count) {
        $State.Skipped = @($State.Skipped) + @([pscustomobject]@{ Id=$Id; Title=$Title; Reason=$Reason })
    }
}

function Test-RebootRequired {
    # WUA's own flag; DaScript does not force a restart that WUA does not request.
    return [bool](New-Object -ComObject 'Microsoft.Update.SystemInfo').RebootRequired
}

function Remove-TaskSafely {
    param([string]$Name = $script:TaskName, [switch]$Strict)
    try {
        $task = Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object { $_.TaskName -eq $Name }
        if ($null -ne $task) { Unregister-ScheduledTask -TaskName $Name -TaskPath '\' -Confirm:$false -ErrorAction Stop }
    } catch {
        if ($Strict) { throw }
        Write-Log ('Rimozione task non riuscita: ' + $_.Exception.Message) 'WARN'
    }
}

function Finish-Run {
    param([object]$State, [string]$Status, [string]$Message)
    $State.Status = $Status
    $level = if ($Status -in @('Completed', 'CompletedWithExclusions', 'Stopped')) { 'INFO' } else { 'ERROR' }
    Set-Phase $State $Status $Message $level
    Remove-TaskSafely
}

function Complete-UpdateRun {
    param([object]$State, [object]$Platform)
    $errors = @($State.Failures | Where-Object { -not $_.Resolved }).Count
    $excluded = @($State.Skipped).Count
    $status = if ($errors) { 'CompletedWithErrors' } elseif ($excluded) { 'CompletedWithExclusions' } else { 'Completed' }
    $message = "Due scansioni senza altri aggiornamenti idonei. Errori aperti: $errors, esclusi: $excluded."
    if ('Windows11' -in @($State.Categories) -and -not $Platform.IsWindows11) {
        $State.Windows11UpgradeStatus = if ($State.Windows11UpgradeOffered) { 'NotCompleted' } else { 'NotOffered' }
        $message += $(if ($State.Windows11UpgradeOffered) { ' Windows 11 offerto ma non completato.' } else { ' Windows 11 non offerto dalla sorgente configurata.' })
        # An unavailable offer is not an installation failure; an unfulfilled upgrade needs attention.
        if ($State.Windows11UpgradeOffered) { $status = 'CompletedWithErrors' }
        elseif (-not $errors) { $status = 'CompletedWithExclusions' }
    }
    Finish-Run $State $status $message
}

function Assert-RuntimeEntries {
    param([string]$Root)
    # Only names created by DaScript may be removed or overwritten.
    $names = @('WindowsUpdate.ps1', $script:ExeName, 'state.json', 'state.json.bak', 'stop.request')
    $entries = @(Get-ChildItem -LiteralPath $Root -Force)
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ($entry.Name -notin $names -and $entry.Name -notmatch '^state\.[a-f0-9]{32}\.tmp$')) {
            throw ('Elemento non riconosciuto nella cartella DaScript, nessuna modifica: ' + $entry.FullName)
        }
    }
    return $entries
}

function Remove-RunArtifacts {
    param([object]$State, [int]$ExeWaitSeconds = 60)
    # Called while holding the worker mutex; Start cannot race with directory removal.
    $control = Enter-RunLock $script:ControlLockName
    try {
        $current = Get-State
        if ($null -eq $current -or $current.RunId -ne $State.RunId) { return }
        if ($current.Status -notin $script:TerminalStates -or $current.ActiveOperation -or $current.RebootCommitted) { return }
        $State.CleanupError = ''
        $root = [IO.Path]::GetFullPath($script:Root).TrimEnd('\')
        $parent = [IO.Directory]::GetParent($root).FullName
        foreach ($path in @($parent, $root)) {
            if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Pulizia rifiutata: cartella runtime reindirizzata.'
            }
        }
        $entries = Assert-RuntimeEntries $root
        Remove-TaskSafely $script:MonitorTaskName -Strict
        Remove-TaskSafely $script:TaskName -Strict
        # A running monitor locks its executable: it exits on its own after showing the final state.
        $exe = Join-Path $root $script:ExeName
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while ([IO.File]::Exists($exe)) {
            try { [IO.File]::Delete($exe) }
            catch {
                if ($wait.Elapsed.TotalSeconds -ge $ExeWaitSeconds) { throw "$($script:ExeName) ancora in uso dopo $ExeWaitSeconds secondi (monitor aperto?)." }
                Start-Sleep -Seconds 1
            }
        }
        # Keep the recovery state until the other files are gone.
        foreach ($entry in $entries | Where-Object { $_.Name -notin @('state.json', 'state.json.bak', $script:ExeName) }) {
            if ([IO.File]::Exists($entry.FullName)) { [IO.File]::Delete($entry.FullName) }
        }
        foreach ($path in @($script:BackupPath, $script:StatePath)) {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
        [IO.Directory]::Delete($root, $false)
        if ($current.ParentCreated -and @(Get-ChildItem -LiteralPath $parent -Force).Count -eq 0) {
            [IO.Directory]::Delete($parent, $false)
        }
    } catch {
        $State.CleanupError = $_.Exception.Message
        if ([IO.File]::Exists($script:StatePath)) {
            Write-Log ('Pulizia incompleta: ' + $State.CleanupError) 'ERROR'
            Save-State $State
        }
        Write-Warning ('Pulizia incompleta: ' + $State.CleanupError)
    } finally { Exit-RunLock $control }
}

function Test-StopRequested {
    param([object]$State)
    if (Test-Path -LiteralPath $script:StopPath) {
        Finish-Run $State 'Stopped' 'Arrestato dall''operatore. Nessun altro riavvio verra'' richiesto.'
        return $true
    }
    return $false
}

function Invoke-SystemRestart {
    & "$env:SystemRoot\System32\shutdown.exe" /r /t 0 /f /d p:2:17 /c 'DaScript Windows Update: riavvio per proseguire con gli aggiornamenti.' | Out-Null
    return $LASTEXITCODE
}

function Request-Restart {
    param([object]$State, [string]$Reason)
    if ([bool]$State.IsServer -and -not [bool]$State.AllowServerReboot) {
        Finish-Run $State 'Blocked' 'Windows Server: riavvio automatico non autorizzato.'
        return
    }
    if ([int]$State.Reboots -ge $script:MaxReboots) {
        Finish-Run $State 'Blocked' "Raggiunto il limite di $($script:MaxReboots) riavvii."
        return
    }
    # Stop and the restart decision share this lock; state is saved before Windows is asked to restart.
    $control = Enter-RunLock $script:ControlLockName
    try {
        if (Test-StopRequested $State) { return }
        $State.Status = 'WaitingForReboot'
        $State.Reboots = [int]$State.Reboots + 1
        $State.RebootCommitted = $true
        $State.RebootBootId = Get-BootId
        $State.RebootRequestedUtc = [DateTime]::UtcNow.ToString('o')
        Set-Phase $State 'Restart' "Riavvio $($State.Reboots)/$($script:MaxReboots): $Reason"
        $exitCode = Invoke-SystemRestart
        if ($exitCode -ne 0) {
            $State.RebootCommitted = $false
            Finish-Run $State 'Blocked' "Windows ha rifiutato il riavvio (codice $exitCode)."
        }
    } finally { Exit-RunLock $control }
}

function Get-UpdateId {
    param([object]$Update)
    return ([string]$Update.Identity.UpdateID + ':' + [string]$Update.Identity.RevisionNumber)
}

function Test-FeatureUpgrade {
    param([object]$Update)
    # Microsoft Update 'Upgrades' classification GUID; language-independent.
    foreach ($cat in $Update.Categories) {
        if ([string]$cat.CategoryID -eq '3689bdc8-b205-4af4-8d4a-a63924c5e9d5') { return $true }
    }
    return $false
}

function Get-UpdateCategory {
    param([object]$Update, [object]$Platform)
    # One category per update, from documented WUA metadata only.
    if ([bool]$Update.IsBeta) { return 'Beta' }
    if ([int]$Update.Type -eq 2) {
        # Firmware packages use the INF class 'Firmware'; firmware inside other drivers stays 'Drivers'.
        $class = ''
        try { $class = [string]$Update.DriverClass } catch { }
        if ($class -eq 'Firmware') { return 'Firmware' }
        return 'Drivers'
    }
    if (Test-FeatureUpgrade $Update) {
        if ($Platform.IsServer) { return 'ServerUpgrade' }
        # WUA exposes no target-version property: require an explicit product name in the title.
        $title = [string]$Update.Title
        if ($Platform.IsWindows10 -and $title -match '\bWindows\s+11\b') { return 'Windows11' }
        $family = if ($Platform.IsWindows10) { '10' } else { '11' }
        if ($title -match "\bWindows\s+$family\b") { return 'FeatureUpdate' }
        return 'UnknownUpgrade'
    }
    try { if ([bool]$Update.BrowseOnly) { return 'Optional' } } catch { return 'Unknown' }
    return 'Ordinary'
}

function Get-Candidates {
    param([object]$State, [object]$SearchResult, [object]$Platform)
    # Report exclusions from the latest successful scan, not superseded offers.
    $State.Skipped = @()
    $reasons = @{
        Beta='Versione beta esclusa'; ServerUpgrade='Upgrade di Windows Server non autorizzato'
        UnknownUpgrade='Upgrade con versione di destinazione non identificabile'; Unknown='Classificazione non determinabile'
    }
    $regular = [Collections.Generic.List[object]]::new()
    $exclusive = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $SearchResult.Updates.Count; $index++) {
        $update = $SearchResult.Updates.Item($index)
        $id = Get-UpdateId $update
        $title = [string]$update.Title
        $category = Get-UpdateCategory $update $Platform
        if ($reasons.ContainsKey($category)) { Add-Skipped $State $id $title $reasons[$category]; continue }
        if ($category -notin @($State.Categories)) { Add-Skipped $State $id $title "Categoria non selezionata: $category"; continue }
        if ($category -eq 'Windows11') {
            $State.Windows11UpgradeOffered = $true
            $State.Windows11UpgradeStatus = 'Offered'
        }
        $previous = Get-Failure $State $id
        if ($null -ne $previous -and [int]$previous.Attempts -ge $script:MaxAttempts) { continue }
        if ([int]$update.InstallationBehavior.Impact -eq 2) { $exclusive.Add($update) } else { $regular.Add($update) }
    }
    # Exclusive updates cannot share an installation batch with other updates.
    if ($exclusive.Count -gt 0) { return @($exclusive[0]) }
    return @($regular.ToArray())
}

function Install-Batch {
    param([object]$State, [object]$Session, [object[]]$Candidates)
    $downloadCollection = New-Object -ComObject 'Microsoft.Update.UpdateColl'
    foreach ($update in $Candidates) {
        try {
            if ([bool]$update.InstallationBehavior.CanRequestUserInput) {
                Write-Log ("Potrebbe richiedere input, installazione non presidiata comunque tentata: $($update.Title)")
            }
            if (-not [bool]$update.EulaAccepted) { $update.AcceptEula() }
            [void]$downloadCollection.Add($update)
        } catch {
            Add-Failure $State (Get-UpdateId $update) ([string]$update.Title) 'EULA' $_.Exception.Message
        }
    }
    if ($downloadCollection.Count -eq 0) { return $false }

    Set-Phase $State 'Download' "Download di $($downloadCollection.Count) aggiornamenti."
    $downloader = $Session.CreateUpdateDownloader()
    $downloader.Updates = $downloadCollection
    $operation = Invoke-WuaOperation $State $downloader 'Download' $downloadCollection
    if ($operation.TimedOut) {
        Finish-Run $State 'Blocked' 'Download oltre il tempo massimo. L''operazione WUA e'' terminata; verificare prima di un nuovo avvio.'
        return $false
    }
    if (Test-StopRequested $State) { return $false }
    $downloadResult = $operation.Result
    $installCollection = New-Object -ComObject 'Microsoft.Update.UpdateColl'
    for ($i = 0; $i -lt $downloadCollection.Count; $i++) {
        $update = $downloadCollection.Item($i)
        $result = $downloadResult.GetUpdateResult($i)
        if ([bool]$update.IsDownloaded) {
            [void]$installCollection.Add($update)
        } else {
            Add-Failure $State (Get-UpdateId $update) ([string]$update.Title) 'Download' ("Result=$($result.ResultCode); HRESULT=$(Format-HResult $result.HResult)")
        }
    }
    if ($installCollection.Count -eq 0) { return $false }
    if (Test-StopRequested $State) { return $false }

    Set-Phase $State 'Install' "Installazione di $($installCollection.Count) aggiornamenti."
    $installer = $Session.CreateUpdateInstaller()
    $installer.Updates = $installCollection
    $installer.AllowSourcePrompts = $false
    $installer.ForceQuiet = $true
    if ($installer.IsBusy) { throw 'Un''altra installazione Windows Update e'' in corso; nuovo tentativo piu'' tardi.' }
    if ([bool]$installer.RebootRequiredBeforeInstallation) {
        Request-Restart $State 'WUA richiede un riavvio prima della prossima installazione.'
        return $false
    }
    $operation = Invoke-WuaOperation $State $installer 'Install' $installCollection
    $installResult = $operation.Result
    $anySucceeded = $false
    for ($i = 0; $i -lt $installCollection.Count; $i++) {
        $update = $installCollection.Item($i)
        $id = Get-UpdateId $update
        $title = [string]$update.Title
        $result = $installResult.GetUpdateResult($i)
        if ([int]$result.ResultCode -eq 2) {
            $anySucceeded = $true
            $State.Installed = @($State.Installed) + @([pscustomobject]@{ Id=$id; Title=$title })
            Resolve-Failure $State $id
            Write-Log "Installato: $title"
        } else {
            $hresult = Format-HResult $result.HResult
            $reason = "Result=$($result.ResultCode); HRESULT=$hresult"
            # Diagnose actual WUA results, never infer failure from CanRequestUserInput.
            switch ($hresult) {
                '0x8024200A' { $reason += '; WU_E_UH_CANREQUIREINPUT: intervento manuale necessario, l''aggiornamento richiede input utente.' }
                '0x80240020' { $reason += '; WU_E_NO_INTERACTIVE_USER: intervento manuale necessario, nessun utente interattivo connesso.' }
                '0x80242004' { $reason += '; WU_E_UH_DOESNOTSUPPORTACTION: azione rifiutata da WUA (anche per installazione silenziosa non supportata); verifica dell''operatore.' }
            }
            Add-Failure $State $id $title 'Install' $reason
        }
    }
    Save-State $State
    if ($operation.TimedOut) {
        Finish-Run $State 'Blocked' 'Installazione oltre il tempo massimo. L''operazione WUA e'' terminata ed esiti registrati; verificare un eventuale riavvio pendente.'
        return $false
    }
    if (Test-StopRequested $State) { return $false }
    if ([bool]$installResult.RebootRequired -or (Test-RebootRequired)) {
        Request-Restart $State 'Windows Update richiede un riavvio.'
    }
    return $anySucceeded
}

function Invoke-WorkerCore {
    $state = Get-State
    if ($null -eq $state) { throw 'File di stato assente.' }
    $script:State = $state
    if ($state.Status -in $script:TerminalStates) { return }
    try {
        $bootId = Get-BootId
        Write-Log "Worker avviato: PID=$PID; stato=$($state.Status)."
        if ($state.ActiveOperation) {
            if (-not (Test-BootChanged $state.OperationBootId $bootId)) {
                Finish-Run $state 'Blocked' 'Un''operazione WUA precedente si e'' interrotta con esito sconosciuto: nessuna nuova operazione in questo avvio.'
                return
            }
            Write-Log "$($state.ActiveOperation) precedente non concluso (PID=$($state.OperationProcessId), inizio=$($state.OperationStartedUtc)); nuovo avvio di Windows confermato: verifica dello stato reale." 'WARN'
            $state.ActiveOperation = ''
            $state.Progress = $null
            Save-State $state
        }
        if (-not $state.RebootCommitted -and (Test-StopRequested $state)) { return }
        if ($state.Status -eq 'WaitingForReboot') {
            if (-not (Test-BootChanged $state.RebootBootId $bootId)) {
                # Report an aborted or missed restart instead of waiting forever.
                $elapsed = ([DateTime]::UtcNow - [DateTime]::Parse([string]$state.RebootRequestedUtc).ToUniversalTime()).TotalMinutes
                if ($elapsed -gt 15) { Finish-Run $state 'Blocked' 'Il riavvio richiesto non e'' avvenuto entro 15 minuti.' }
                return
            }
            $state.Status = 'Running'
            $state.RebootCommitted = $false
            $state.ConsecutiveErrors = 0
            Set-Phase $state 'Resume' 'Riavvio completato: ripresa degli aggiornamenti.'
            if (Test-StopRequested $state) { return }
            # Give services started at boot time to settle before the first scan.
            Start-Sleep -Seconds 30
        }
        if (Test-StopRequested $state) { return }
        $platform = Get-SupportedPlatform
        if ('Windows11' -in @($state.Categories) -and $platform.IsWindows11) { $state.Windows11UpgradeStatus = 'Completed' }
        if (Test-UwfEnabled) {
            Finish-Run $state 'Blocked' 'Unified Write Filter attivo: usare la modalita'' di manutenzione UWF di Windows.'
            return
        }
        for ($pass = 1; $pass -le 30; $pass++) {
            if ([DateTime]::UtcNow -ge [DateTime]::Parse([string]$state.StartedUtc).ToUniversalTime().AddDays(7)) {
                Finish-Run $state 'Blocked' 'Superato il limite di 7 giorni per esecuzione.'
                return
            }
            if (Test-StopRequested $state) { return }
            if (Test-RebootRequired) {
                Request-Restart $state 'Riavvio Windows Update in sospeso.'
                return
            }
            $state.Scans = [int]$state.Scans + 1
            Set-Phase $state 'Scan' "Ricerca aggiornamenti (scansione $($state.Scans))."
            $session = New-Object -ComObject 'Microsoft.Update.Session'
            $session.ClientApplicationID = 'DaScript/WindowsUpdate'
            $searcher = $session.CreateUpdateSearcher()
            $searcher.Online = $true
            # Default service selection respects Windows Update / Microsoft Update / WSUS policy.
            $operation = Invoke-WuaOperation $state $searcher 'Scan'
            if ($operation.TimedOut) {
                Finish-Run $state 'Blocked' 'Ricerca oltre il tempo massimo. L''operazione WUA e'' terminata; verificare prima di un nuovo avvio.'
                return
            }
            if (Test-StopRequested $state) { return }
            $searchResult = $operation.Result
            if ([int]$searchResult.ResultCode -ne 2) { throw "La ricerca ha restituito ResultCode=$($searchResult.ResultCode)." }
            $candidates = @(Get-Candidates $state $searchResult $platform)
            if ($candidates.Count -eq 0) {
                $state.EmptyScans = [int]$state.EmptyScans + 1
                if ($state.EmptyScans -lt 2) {
                    Set-Phase $state 'Verify' 'Nessun aggiornamento idoneo: seconda scansione di verifica.'
                    Start-Sleep -Seconds 20
                    continue
                }
                Complete-UpdateRun $state $platform
                return
            }
            $state.EmptyScans = 0
            Write-Log "Trovati $($searchResult.Updates.Count) aggiornamenti; da elaborare: $($candidates.Count)."
            Save-State $state
            $progress = Install-Batch $state $session $candidates
            if ($state.Status -ne 'Running') { return }
            if (-not $progress) {
                Set-Phase $state 'Retry' 'Nessuna installazione riuscita: nuovo tentativo alla prossima esecuzione pianificata (entro 15 minuti).' 'WARN'
                return
            }
            $state.ConsecutiveErrors = 0
            Save-State $state
            Start-Sleep -Seconds 15
        }
        Finish-Run $state 'Blocked' 'Superati 30 passaggi senza convergenza.'
    } catch {
        $message = $_.Exception.Message
        $state.ConsecutiveErrors = [int]$state.ConsecutiveErrors + 1
        $state.LastError = $message
        Write-Log "Errore worker $($state.ConsecutiveErrors)/$($script:MaxAttempts): $message" 'ERROR'
        if ($state.RebootCommitted -and $state.Status -eq 'WaitingForReboot') {
            Finish-Run $state 'Blocked' "Esito del riavvio non confermabile: $message"
        } elseif ($state.ActiveOperation -or $state.Status -eq 'Blocked') {
            Finish-Run $state 'Blocked' "Esito WUA non confermabile: $message. Nessun altro aggiornamento o riavvio verra'' avviato."
        } elseif (Test-StopRequested $state) {
            return
        } elseif ([int]$state.ConsecutiveErrors -ge $script:MaxAttempts) {
            Finish-Run $state 'Blocked' "Errore Windows Update ripetuto: $message"
        } else {
            Set-Phase $state 'Retry' 'Errore temporaneo: nuovo tentativo entro 15 minuti.' 'WARN'
        }
    }
}

function Invoke-Worker {
    Assert-Administrator
    try { $workerLock = Enter-RunLock $script:WorkerLockName -TimeoutSeconds 0 }
    catch [TimeoutException] { return }
    try {
        Invoke-WorkerCore
        $state = Get-State
        if ($null -ne $state -and $state.Status -in $script:TerminalStates -and -not $state.ActiveOperation -and -not $state.RebootCommitted) {
            $script:State = $state
            Remove-RunArtifacts $state
        }
    } finally { Exit-RunLock $workerLock }
}

function Initialize-Directory {
    $parentCreated = -not (Test-Path -LiteralPath (Split-Path -Parent $script:Root))
    [void](New-Item -ItemType Directory -Path $script:Root -Force)
    # Remove inherited writable permissions so unprivileged users cannot replace SYSTEM code.
    & "$env:SystemRoot\System32\icacls.exe" $script:Root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Impossibile proteggere la cartella di stato.' }
    return $parentCreated
}

function Test-InteractiveConsole {
    return ($Host.Name -eq 'ConsoleHost' -and [Environment]::UserInteractive -and
        -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected -and
        [Diagnostics.Process]::GetCurrentProcess().SessionId -ne 0)
}

function Remove-SourceFiles {
    if (-not $RemoveSource) { return }
    $source = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
    if ($source -eq [IO.Path]::GetFullPath($script:Root).TrimEnd('\')) { return }
    foreach ($path in @($PSCommandPath, (Join-Path $source $script:ExeName))) {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    # The bootstrap's staging folder: gone even if Windows restarts before the bootstrap ends.
    if (-not @(Get-ChildItem -LiteralPath $source -Force).Count) { [IO.Directory]::Delete($source, $false) }
}

function Invoke-Selection {
    param([object]$Platform, [string]$Exe)
    $choice = Get-CategoryChoice $Platform
    $arguments = @('select', '--host', $env:COMPUTERNAME, '--os', "$($Platform.Caption) $($Platform.Version)",
        '--available', ($choice.Available -join ','), '--defaults', ($choice.Default -join ','))
    if ($Platform.IsServer) { $arguments += '--server' }
    # The TUI draws on the console device; stdout carries only the confirmed selection.
    $lines = @(& $Exe @arguments)
    switch ($LASTEXITCODE) {
        0 { }
        3 { return $null }
        4 { throw 'Terminale senza supporto per la TUI: avviare con -Categories (e -AllowServerReboot su Server).' }
        default { throw "Selezione non riuscita (codice $LASTEXITCODE)." }
    }
    if (-not $lines) { throw 'La TUI non ha restituito alcuna selezione: nessuna modifica.' }
    $selected = @(Resolve-Categories $Platform @($lines[0]))
    $consent = $lines -contains 'AllowServerReboot'
    if ($Platform.IsServer -and -not $consent) { throw 'Consenso ai riavvii del server non ricevuto: nessuna modifica.' }
    return [pscustomobject]@{ Categories=$selected; AllowServerReboot=$consent }
}

function Register-MonitorTask {
    param([string]$PowerShellExe)
    # Reopen the monitor at logon of the operator who started the run; no password is stored.
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action Monitor -PauseAtEnd' -f $script:WorkerPath
    $action = New-ScheduledTaskAction -Execute $PowerShellExe -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $sid
    $principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances Parallel -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $script:MonitorTaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
}

function Invoke-Start {
    Assert-Administrator
    $platform = Get-SupportedPlatform
    if (Test-UwfEnabled) { throw 'Unified Write Filter attivo: usare la modalita'' di manutenzione UWF prima di aggiornare.' }
    if (-not $PSCommandPath) { throw 'Start richiede un file .ps1 locale.' }
    $sourceExe = Join-Path $PSScriptRoot $script:ExeName
    $tui = (Test-InteractiveConsole) -and [IO.File]::Exists($sourceExe)
    $previous = Get-State
    if ($null -ne $previous -and ($previous.Status -notin $script:TerminalStates -or $previous.ActiveOperation -or $previous.RebootCommitted)) {
        if ($previous.Version -ne $script:StateVersion) {
            throw 'E'' attiva un''esecuzione di una versione precedente: attenderne la fine o usarne lo Stop.'
        }
        # Never overwrite the worker of an active run: attach to it instead.
        Write-Host 'Esecuzione DaScript Windows Update gia'' attiva su questo computer.'
        Remove-SourceFiles
        if ((Test-InteractiveConsole) -and [IO.File]::Exists($script:ExePath)) { Invoke-Monitor } else { Show-Status }
        return
    }
    if ($Categories) {
        $selection = [pscustomobject]@{ Categories=@(Resolve-Categories $platform $Categories); AllowServerReboot=[bool]$AllowServerReboot }
    } elseif ($tui) {
        $selection = Invoke-Selection $platform $sourceExe
        if ($null -eq $selection) { Write-Host 'Annullato: nessuna modifica al sistema.'; return }
    } else {
        throw 'Avvio non interattivo: specificare -Categories (es. -Categories Ordinary,Drivers) e, su Server, -AllowServerReboot.'
    }
    if ($platform.IsServer -and -not $selection.AllowServerReboot) {
        throw 'Windows Server: i riavvii automatici richiedono -AllowServerReboot. Nessuna modifica.'
    }
    Initialize-WuaCallback
    $null = Get-BootId
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $startupLock = Enter-RunLock $script:WorkerLockName -TimeoutSeconds 0
    $control = $null
    $state = $null
    try {
        if (Test-Path -LiteralPath $script:Root) { $null = Assert-RuntimeEntries $script:Root }
        $parentCreated = Initialize-Directory
        if ($null -ne $previous -and $previous.PSObject.Properties['ParentCreated']) { $parentCreated = $parentCreated -or [bool]$previous.ParentCreated }
        $control = Enter-RunLock $script:ControlLockName
        Remove-TaskSafely
        Remove-TaskSafely $script:MonitorTaskName
        foreach ($path in @($script:StopPath, $script:BackupPath, $script:StatePath)) {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
        $state = [pscustomobject]@{
            Version=$script:StateVersion; RunId=[Guid]::NewGuid().ToString('N'); Status='Running'
            Phase='Queued'; Message='In attesa del worker.'; UpdatedUtc=''; StartedUtc=[DateTime]::UtcNow.ToString('o')
            Host=$env:COMPUTERNAME; PlatformCaption=$platform.Caption; PlatformVersion=$platform.Version
            IsServer=[bool]$platform.IsServer; AllowServerReboot=[bool]$selection.AllowServerReboot
            Categories=@($selection.Categories); MaxReboots=$script:MaxReboots
            Scans=0; EmptyScans=0; Reboots=0; RebootBootId=''; RebootRequestedUtc=''; RebootCommitted=$false
            ConsecutiveErrors=0; LastError=''; ActiveOperation=''; OperationBootId=''; OperationStartedUtc=''; OperationProcessId=0
            Progress=$null; Windows11UpgradeOffered=$false
            Windows11UpgradeStatus=$(if ('Windows11' -in $selection.Categories) { 'Requested' } else { 'NotRequested' })
            Installed=@(); Skipped=@(); Failures=@(); Events=@()
            ParentCreated=[bool]$parentCreated; CleanupError=''
        }
        $script:State = $state
        Write-Log ("Avvio: $($platform.Caption) $($platform.Version); categorie: " + ($selection.Categories -join ', '))
        # Saved first, so any later failure is cleaned up by Remove-RunArtifacts.
        Save-State $state
        if ([IO.Path]::GetFullPath($PSCommandPath) -ne [IO.Path]::GetFullPath($script:WorkerPath)) {
            Copy-Item -LiteralPath $PSCommandPath -Destination $script:WorkerPath -Force
            if ([IO.File]::Exists($sourceExe)) { Copy-Item -LiteralPath $sourceExe -Destination $script:ExePath -Force }
            elseif ([IO.File]::Exists($script:ExePath)) { [IO.File]::Delete($script:ExePath) }
        }
        $arguments = '-NoProfile -NonInteractive -MTA -ExecutionPolicy Bypass -File "{0}" -Action Worker' -f $script:WorkerPath
        $taskAction = New-ScheduledTaskAction -Execute $psExe -Argument $arguments
        $startupTrigger = New-ScheduledTaskTrigger -AtStartup
        $retryTrigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) `
            -RepetitionInterval (New-TimeSpan -Minutes 15) -RepetitionDuration (New-TimeSpan -Days 8)
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
            -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        if ($tui) { Register-MonitorTask $psExe }
        Register-ScheduledTask -TaskName $script:TaskName -Action $taskAction `
            -Trigger @($startupTrigger, $retryTrigger) -Principal $principal -Settings $settings -Force | Out-Null
    } catch {
        if ($null -ne $state) {
            $state.Status = 'Blocked'
            Set-Phase $state 'Blocked' ('Avvio non riuscito: ' + $_.Exception.Message) 'ERROR'
            Exit-RunLock $control
            $control = $null
            Remove-RunArtifacts $state -ExeWaitSeconds 0
        }
        throw
    } finally {
        Exit-RunLock $control
        Exit-RunLock $startupLock
    }
    Start-ScheduledTask -TaskName $script:TaskName
    Remove-SourceFiles
    if ($tui) { Invoke-Monitor; return }
    Write-Host "DaScript Windows Update avviato come SYSTEM (run $($state.RunId)). Stato: -Action Status; stop: -Action Stop."
}

function Show-Status {
    $state = Get-State
    if ($null -eq $state) { Write-Host 'Nessuna esecuzione DaScript Windows Update trovata.'; return }
    [pscustomobject]@{
        Stato=$state.Status; Fase=$state.Phase; Dettaglio=$state.Message
        Categorie=(@($state.Categories) -join ', '); Scansioni=$state.Scans; Riavvii=$state.Reboots
        Installati=@($state.Installed).Count; Esclusi=@($state.Skipped).Count
        ErroriAperti=@($state.Failures | Where-Object { -not $_.Resolved }).Count
        OperazioneAttiva=$state.ActiveOperation; Avvio=$state.StartedUtc; Aggiornato=$state.UpdatedUtc
        ErrorePulizia=$state.CleanupError
    } | Format-List | Out-Host
    foreach ($entry in @($state.Events | Select-Object -Last 10)) {
        Write-Host ('{0} [{1}] {2}' -f ([DateTime]::Parse($entry.Time).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')), $entry.Level, $entry.Message)
    }
}

function Wait-RunCleanup {
    param([object]$LastState, [int]$TimeoutSeconds = 120)
    # Report cleanup only once verified: runtime folder and both tasks gone.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $state = $null
        try { $state = Get-State } catch { }
        if ($null -ne $state -and $state.RunId -eq $LastState.RunId) {
            if ($state.CleanupError) { Write-Warning ('Pulizia incompleta: ' + $state.CleanupError + ' Rilanciare il comando di avvio per ripulire.'); return }
            if ($state.ActiveOperation -or $state.RebootCommitted) { Write-Warning 'Stato conservato per sicurezza (operazione o riavvio di esito incerto). Verificare il sistema.'; return }
        }
        if (-not (Test-Path -LiteralPath $script:Root)) {
            $left = @(Get-ScheduledTask -TaskPath '\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -in @($script:TaskName, $script:MonitorTaskName) })
            if ($LastState.ParentCreated -and (Test-Path -LiteralPath (Split-Path -Parent $script:Root))) { $left += Split-Path -Parent $script:Root }
            if ($left) { Write-Warning ('Pulizia incompleta, residui: ' + (@($left | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.TaskName } }) -join ', ')); return }
            Write-Host 'Pulizia verificata: nessun file o task DaScript rimasto.' -ForegroundColor Green
            return
        }
        Start-Sleep -Seconds 1
    }
    Write-Warning 'Pulizia non confermata entro 2 minuti: controllare con -Action Status.'
}

function Invoke-Monitor {
    Assert-Administrator
    try {
        $state = Get-State
        if ($null -eq $state) { Write-Host 'Nessuna esecuzione DaScript Windows Update in corso.'; return }
        if ($state.Version -ne $script:StateVersion) { throw 'Lo stato appartiene a una versione diversa di DaScript.' }
        if (-not ((Test-InteractiveConsole) -and [IO.File]::Exists($script:ExePath))) { Show-Status; return }
        & $script:ExePath monitor --state $script:StatePath --worker $script:WorkerPath
        switch ($LASTEXITCODE) {
            0 {
                $last = $null
                try { $last = Get-State } catch { }
                if ($null -eq $last) { $last = $state }
                Wait-RunCleanup $last
            }
            5 { Write-Host "Monitor chiuso: gli aggiornamenti proseguono come SYSTEM. Per riaprirlo rilanciare il comando di avvio." }
            4 { Show-Status }
            default { throw "Monitor terminato con codice $LASTEXITCODE." }
        }
    } finally {
        if ($PauseAtEnd) { [void](Read-Host 'Premere Invio per chiudere') }
    }
}

function Invoke-Stop {
    Assert-Administrator
    $control = Enter-RunLock $script:ControlLockName
    try {
        $state = Get-State
        if ($null -eq $state) { throw 'Nessuna esecuzione attiva.' }
        if ($state.Status -in $script:TerminalStates) {
            if ($state.ActiveOperation) {
                Write-Warning 'Esecuzione bloccata, ma un''operazione WUA potrebbe essere ancora attiva. Nessun altro aggiornamento o riavvio verra'' avviato.'
            } else { Write-Host ('Gia'' concluso: ' + $state.Status) }
            return
        }
        [IO.File]::WriteAllText($script:StopPath, [DateTime]::UtcNow.ToString('o'))
        if ($state.RebootCommitted) {
            Write-Warning 'Riavvio gia'' confermato a Windows: lo stop verra'' applicato al prossimo avvio, prima di altro lavoro.'
        } else {
            Write-Host 'Stop richiesto: il worker si ferma prima della prossima operazione o riavvio; un''installazione in corso viene completata.'
        }
    } finally { Exit-RunLock $control }
    # Wake an idle worker; the task and mutex prevent concurrent execution.
    $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    if ($null -ne $task) { Start-ScheduledTask -TaskName $script:TaskName }
    else { Write-Warning 'Task del worker assente: stop registrato, arresto non confermabile.' }
}

switch ($Action) {
    'Start'   { Invoke-Start }
    'Worker'  { Invoke-Worker }
    'Monitor' { Invoke-Monitor }
    'Status'  { Show-Status }
    'Stop'    { Invoke-Stop }
}
