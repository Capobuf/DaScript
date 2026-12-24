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
    Interactive console: starts at once with the default categories and opens the monitor
    (DaScript-WindowsUpdate.exe next to the script); categories can be changed while it runs.
.EXAMPLE
    .\WindowsUpdate.ps1 -Categories Ordinary,Drivers -AllowServerReboot
    Explicit categories; without an interactive console this is the unattended mode.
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
    [switch]$RemoveSource
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:StateVersion = 8
# Release of this copy: tools/build.ps1 writes it into the packaged worker; empty when run from source.
$script:DaScriptVersion = ''
$script:TaskName = 'DaScript-WindowsUpdate'
$script:MonitorTaskName = 'DaScript-WindowsUpdate-Monitor'
$script:Root = Join-Path $env:ProgramData 'DaScript\WindowsUpdate'
$script:WorkerPath = Join-Path $script:Root 'WindowsUpdate.ps1'
$script:ExeName = 'DaScript-WindowsUpdate.exe'
$script:ExePath = Join-Path $script:Root $script:ExeName
$script:StatePath = Join-Path $script:Root 'state.json'
$script:BackupPath = Join-Path $script:Root 'state.json.bak'
$script:StopPath = Join-Path $script:Root 'stop.request'
# Written only by the monitor: the operator's latest category choice.
$script:CategoriesPath = Join-Path $script:Root 'categories.json'
# Held open by the running monitor; see Test-MonitorLost.
$script:MonitorLockPath = Join-Path $script:Root 'monitor.lock'
# Volatile registry key that identifies the current boot; see Get-BootId.
$script:BootHive = [Microsoft.Win32.RegistryHive]::LocalMachine
$script:BootKey = 'SOFTWARE\DaScript-WindowsUpdate-Boot'
$script:ControlLockName = 'Global\DaScript-WindowsUpdate-Control'
$script:WorkerLockName = 'Global\DaScript-WindowsUpdate-Worker'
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

function Assert-Administrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Aprire Windows PowerShell come amministratore.'
    }
}

function Assert-RuntimeFolder {
    # Files in the runtime folder run elevated and as SYSTEM: a folder that exists must belong to
    # SYSTEM or Administrators, and the runtime folder must grant nothing to anybody else.
    $trusted = @('S-1-5-18', 'S-1-5-32-544')
    $sid = [Security.Principal.SecurityIdentifier]
    foreach ($path in @((Split-Path -Parent $script:Root), $script:Root)) {
        if (-not [IO.Directory]::Exists($path)) { continue }
        $acl = [IO.Directory]::GetAccessControl($path, 'Owner, Access')
        $others = @()
        if ($path -eq $script:Root) {
            $others = @($acl.GetAccessRules($true, $true, $sid) | Where-Object { $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin $trusted })
        }
        if ($acl.GetOwner($sid).Value -notin $trusted -or $others) {
            throw "Cartella non riservata a SYSTEM e Administrators: $path. Potrebbe essere stata preparata da un altro account: verificarla e rimuoverla prima di usare DaScript. Nessuna modifica."
        }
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

function New-CategoryList {
    param([string[]]$Keys)
    # Labels travel in the state so the monitor shows exactly the worker's categories.
    return @($Keys | ForEach-Object { [pscustomobject]@{ Key=$_; Label=$script:CategoryLabels[$_] } })
}

function Get-CategoryLabel {
    param([object]$State, [string]$Key)
    $match = @($State.AvailableCategories | Where-Object { $_.Key -eq $Key }) | Select-Object -First 1
    if ($null -ne $match) { return [string]$match.Label }
    return $Key
}

function Get-MachineInfo {
    # Display only: a value that cannot be read stays empty and is shown as unavailable.
    $info = [pscustomobject]@{ Host=$env:COMPUTERNAME; IPv4=''; MAC=''; Edition=''; Release=''; Build='' }
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -Property Caption -ErrorAction Stop
        $info.Edition = [string]$os.Caption -replace '^Microsoft\s+', ''
    } catch { }
    try {
        $version = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        # DisplayVersion exists from 20H2; earlier releases only have ReleaseId.
        foreach ($name in @('DisplayVersion', 'ReleaseId')) {
            if ($version.PSObject.Properties[$name] -and $version.$name) { $info.Release = [string]$version.$name; break }
        }
        if ($version.PSObject.Properties['CurrentBuild']) {
            $info.Build = [string]$version.CurrentBuild
            if ($version.PSObject.Properties['UBR']) { $info.Build += '.' + [string]$version.UBR }
        }
    } catch { }
    try {
        # Address and MAC of the interface behind the preferred IPv4 default route, so they belong together.
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop |
            Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric } | Select-Object -First 1
        if ($null -ne $route) {
            $address = Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop |
                Where-Object { -not $_.SkipAsSource } | Select-Object -First 1
            if ($null -ne $address) { $info.IPv4 = [string]$address.IPAddress }
            $adapter = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -IncludeHidden -ErrorAction Stop
            $info.MAC = ([string]$adapter.MacAddress) -replace '-', ':'
        }
    } catch { }
    return $info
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

function Wait-WuaJob {
    param([object]$State, [object]$Job, [string]$Operation, [int]$AbortGraceSeconds = 300)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $deadline = [DateTime]::Parse([string]$State.StartedUtc).ToUniversalTime().AddDays(7)
    $abortAt = $null
    $timedOut = $false
    $blocked = $false
    $lastMessage = ''
    while (-not $Job.IsCompleted) {
        # Choices made now are recorded at once and honoured before the next update starts.
        Sync-Categories $State
        $stopRequested = Test-StopFile $State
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
        if ($Operation -ne 'Scan' -and $null -ne $State.Progress) {
            try {
                $progress = $Job.GetProgress()
                if ($null -eq $progress) { throw 'WUA non ha restituito dati di avanzamento.' }
            } catch {
                Write-Log ("Lettura avanzamento $Operation non riuscita: " + $_.Exception.Message) 'ERROR'
                throw
            }
            # Every job holds a single update: the job percentage is that update's percentage.
            $State.Progress.Percent = Get-WuaProgressNumber $progress 'PercentComplete' 100
        }
        $message = ''
        if ($blocked) {
            $message = 'WUA non ha concluso l''annullamento entro 5 minuti: l''operazione potrebbe essere ancora attiva. Nessun altro aggiornamento o riavvio automatico; verifica dell''operatore necessaria.'
        } elseif ($timedOut) {
            $message = 'Operazione oltre il tempo massimo: annullamento cooperativo di Windows Update.'
        }
        $State.Phase = $(if ($blocked) { 'OperationStillRunning' } elseif ($null -ne $abortAt) { 'Cancelling' } else { $Operation })
        $State.Message = $message
        if ($message -and $message -ne $lastMessage) {
            Write-Log $message $(if ($blocked) { 'ERROR' } else { 'WARN' })
            $lastMessage = $message
        }
        Save-State $State
        Start-Sleep -Seconds 2
    }
    return $timedOut
}

function Invoke-WuaOperation {
    param([object]$State, [object]$Agent, [ValidateSet('Scan', 'Download', 'Install')][string]$Operation, [object]$Progress)
    Initialize-WuaCallback
    $callback = New-Object DaScript.WindowsUpdate.Callback
    $State.ActiveOperation = $Operation
    $State.OperationBootId = Get-BootId
    $State.OperationStartedUtc = [DateTime]::UtcNow.ToString('o')
    $State.OperationProcessId = $PID
    $State.Phase = $Operation
    $State.Message = ''
    $State.Progress = $Progress
    Save-State $State
    $job = $null
    try {
        switch ($Operation) {
            'Scan' { $job = $Agent.BeginSearch('IsInstalled=0 and IsHidden=0', $callback, $null) }
            'Download' { $job = $Agent.BeginDownload($callback, $callback, $null) }
            'Install' { $job = $Agent.BeginInstall($callback, $callback, $null) }
        }
        $timedOut = Wait-WuaJob $State $job $Operation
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
    # Level is the tag shown in the monitor's activity list; a repeated event adds nothing.
    $last = @($script:State.Events) | Select-Object -Last 1
    if ($null -ne $last -and $last.Level -eq $Level -and $last.Message -eq $Message) { return }
    # The sequence number lets the monitor keep events that already left this bounded list.
    $script:State.EventSeq = [int]$script:State.EventSeq + 1
    $entry = [pscustomobject]@{ Seq=$script:State.EventSeq; Time=[DateTime]::UtcNow.ToString('o'); Level=$Level; Message=$Message }
    $script:State.Events = @(@($script:State.Events) + @($entry) | Select-Object -Last $script:MaxEvents)
}

function Save-State {
    param([object]$State)
    $State.UpdatedUtc = [DateTime]::UtcNow.ToString('o')
    $json = ConvertTo-Json -InputObject $State -Depth 6
    $temp = Join-Path $script:Root ('state.' + [Guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
    try {
        for ($attempt = 1; ; $attempt++) {
            try {
                if ([IO.File]::Exists($script:StatePath)) {
                    # File.Replace keeps a recovery copy if the machine crashes mid-write.
                    [IO.File]::Replace($temp, $script:StatePath, $script:BackupPath)
                } else {
                    [IO.File]::Move($temp, $script:StatePath)
                }
                break
            } catch [IO.IOException] {
                # A reader without delete sharing (antivirus, backup, an editor) holds the file for a moment.
                if ($attempt -ge 10) { throw }
                Start-Sleep -Milliseconds 200
            }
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
    param([object]$State, [string]$Phase, [string]$Message = '')
    $State.Phase = $Phase
    $State.Message = $Message
    Save-State $State
}

function Open-BootHive {
    # The 64-bit view also from a 32-bit PowerShell, so every process reads the same key.
    return [Microsoft.Win32.RegistryKey]::OpenBaseKey($script:BootHive, [Microsoft.Win32.RegistryView]::Registry64)
}

function Get-BootId {
    # A random id in a volatile registry key: Windows keeps such a key in memory and drops it only at
    # a full shutdown, whatever happens to the clock (boot times and event logs can shift or roll over).
    # A key that already exists keeps its own type: a permanent one would only ever read as the same boot.
    try {
        $hive = Open-BootHive
        try {
            $key = $hive.CreateSubKey($script:BootKey, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, [Microsoft.Win32.RegistryOptions]::Volatile)
            try {
                $id = [string]$key.GetValue('Id')
                if ($id -notmatch '^[0-9a-f]{32}$') {
                    $id = [Guid]::NewGuid().ToString('N')
                    $key.SetValue('Id', $id)
                }
            } finally { $key.Dispose() }
        } finally { $hive.Dispose() }
    } catch {
        throw ('Impossibile leggere o creare l''identificativo di avvio nel registro: ' + $_.Exception.Message)
    }
    return "boot:$id"
}

function Test-BootChanged {
    param([string]$Previous, [string]$Current)
    if ($Previous -notmatch '^boot:[0-9a-f]{32}$' -or $Current -notmatch '^boot:[0-9a-f]{32}$') {
        throw 'Identificativo di avvio assente o non valido: la ripresa richiede una verifica dell''operatore.'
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
    param([object]$State, [object]$Item, [string]$Stage, [string]$Reason)
    $old = Get-Failure $State $Item.Id
    if ($null -eq $old) {
        $State.Failures = @($State.Failures) + @([pscustomobject]@{
            Id=$Item.Id; Title=$Item.Title; KB=$Item.KB; Stage=$Stage; Reason=$Reason; Attempts=1; Resolved=$false
        })
    } else {
        $old.Attempts = [int]$old.Attempts + 1
        $old.Stage = $Stage
        $old.Reason = $Reason
        $old.Resolved = $false
    }
    $what = @{ EULA='Licenza non accettata'; Download='Download non riuscito'; Install='Installazione non riuscita' }[$Stage]
    Write-Log ('{0}: {1} - {2}' -f $what, $Item.Title, $Reason) 'ERROR'
    Save-State $State
}

function Resolve-Failure {
    param([object]$State, [string]$Id)
    $old = Get-Failure $State $Id
    if ($null -ne $old) { $old.Resolved = $true }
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
    $State.Progress = $null
    $tag = switch ($Status) { 'Completed' { 'OK' } 'CompletedWithExclusions' { 'OK' } 'Stopped' { 'STOP' } default { 'ERROR' } }
    Write-Log $Message $tag
    Set-Phase $State $Status $Message
    Remove-TaskSafely
}

function Complete-UpdateRun {
    param([object]$State, [object]$Platform)
    $errors = @($State.Failures | Where-Object { -not $_.Resolved }).Count
    $excluded = @($State.Skipped).Count
    $status = if ($errors) { 'CompletedWithErrors' } elseif ($excluded) { 'CompletedWithExclusions' } else { 'Completed' }
    # "Nothing left" describes the configured source only, not the security of the system.
    $message = if ($errors) { 'Alcuni aggiornamenti non sono stati installati: vedere gli errori.' }
        elseif ($excluded) { 'Nessun altro aggiornamento eleggibile. Gli aggiornamenti esclusi non sono stati installati.' }
        elseif (@($State.Installed).Count) { 'Tutti gli aggiornamenti eleggibili sono stati installati.' }
        else { 'Nessun aggiornamento eleggibile offerto dalla sorgente configurata.' }
    if ('Windows11' -in @($State.Categories) -and -not $Platform.IsWindows11) {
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
    $names = @('WindowsUpdate.ps1', $script:ExeName, 'state.json', 'state.json.bak', 'stop.request', 'categories.json', 'monitor.lock')
    $entries = @(Get-ChildItem -LiteralPath $Root -Force)
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ($entry.Name -notin $names -and $entry.Name -notmatch '^(state|categories)\.[a-f0-9]{32}\.tmp$')) {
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
        $null = Assert-RuntimeEntries $root
        Remove-TaskSafely $script:MonitorTaskName -Strict
        Remove-TaskSafely $script:TaskName -Strict
        # A running monitor locks its executable: it exits on its own once it has printed the final screen.
        $exe = Join-Path $root $script:ExeName
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while ([IO.File]::Exists($exe)) {
            try { [IO.File]::Delete($exe) }
            catch {
                if ($wait.Elapsed.TotalSeconds -ge $ExeWaitSeconds) { throw "$($script:ExeName) ancora in uso dopo $ExeWaitSeconds secondi (monitor aperto?)." }
                Start-Sleep -Seconds 1
            }
        }
        # Listed again: the monitor may have written its files until it exited.
        $entries = Assert-RuntimeEntries $root
        # Keep the recovery state until the other files are gone.
        foreach ($entry in $entries | Where-Object { $_.Name -notin @('state.json', 'state.json.bak') }) {
            if ([IO.File]::Exists($entry.FullName)) { [IO.File]::Delete($entry.FullName) }
        }
        foreach ($path in @($script:BackupPath, $script:StatePath)) {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
        [IO.Directory]::Delete($root, $false)
        if ($current.ParentCreated -and @(Get-ChildItem -LiteralPath $parent -Force).Count -eq 0) {
            [IO.Directory]::Delete($parent, $false)
        }
        # Nothing left refers to this boot: the next run makes a new id.
        $hive = Open-BootHive
        try { $hive.DeleteSubKey($script:BootKey, $false) } finally { $hive.Dispose() }
    } catch {
        $State.CleanupError = $_.Exception.Message
        if ([IO.File]::Exists($script:StatePath)) {
            Write-Log ('Pulizia incompleta: ' + $State.CleanupError) 'ERROR'
            Save-State $State
        }
        Write-Warning ('Pulizia incompleta: ' + $State.CleanupError)
    } finally { Exit-RunLock $control }
}

function Test-MonitorLost {
    # The monitor keeps monitor.lock open without sharing, and Windows closes that handle however
    # the process ends. If the file can be opened here, the monitor is gone; the file is then removed.
    try {
        [IO.FileStream]::new($script:MonitorLockPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose).Dispose()
        return $true
    } catch [IO.FileNotFoundException] {
        return $false
    } catch [IO.IOException] {
        # ERROR_SHARING_VIOLATION: the monitor is running.
        if (($_.Exception.GetBaseException().HResult -band 0xFFFF) -eq 32) { return $false }
        throw
    }
}

function Test-StopFile {
    param([object]$State)
    # Records a stop request once; a monitor lost while no restart is committed counts as one.
    if (-not [bool]$State.StopRequested) {
        if (Test-Path -LiteralPath $script:StopPath) {
            $State.StopRequested = $true
            $State.StopReason = 'Operator'
            Write-Log 'Arresto richiesto dall''operatore.' 'STOP'
        } elseif (-not [bool]$State.RebootCommitted -and (Test-MonitorLost)) {
            [IO.File]::WriteAllText($script:StopPath, [DateTime]::UtcNow.ToString('o'))
            $State.StopRequested = $true
            $State.StopReason = 'MonitorLost'
            Write-Log 'Monitor chiuso durante l''esecuzione: arresto cooperativo.' 'STOP'
        }
    }
    return [bool]$State.StopRequested
}

function Test-StopRequested {
    param([object]$State)
    if (Test-StopFile $State) {
        $message = if ($State.StopReason -eq 'MonitorLost') { 'Monitor chiuso durante l''esecuzione: nessun altro aggiornamento o riavvio.' }
            else { 'Arrestato dall''operatore: nessun altro aggiornamento o riavvio.' }
        # Informational only: an unreadable flag adds no note.
        $pending = $false
        try { $pending = Test-RebootRequired } catch { }
        if ($pending) { $message += ' Windows richiede un riavvio per completare gli aggiornamenti installati.' }
        Finish-Run $State 'Stopped' $message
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
    # Anti-loop limit on restarts requested by this run.
    if ([int]$State.RebootRequests -ge $script:MaxReboots) {
        Finish-Run $State 'Blocked' "Raggiunto il limite di $($script:MaxReboots) riavvii: verificare un possibile ciclo di aggiornamenti."
        return
    }
    # Stop and the restart decision share this lock; state is saved before Windows is asked to restart.
    $control = Enter-RunLock $script:ControlLockName
    try {
        if (Test-StopRequested $State) { return }
        $State.Status = 'WaitingForReboot'
        $State.RebootRequests = [int]$State.RebootRequests + 1
        $State.RebootCommitted = $true
        $State.RebootBootId = Get-BootId
        $State.RebootRequestedUtc = [DateTime]::UtcNow.ToString('o')
        $State.Progress = $null
        Write-Log "Riavvio richiesto: $Reason" 'BOOT'
        Set-Phase $State 'Restart' $Reason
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

function Get-UpdateKB {
    param([object]$Update)
    try { foreach ($id in $Update.KBArticleIDs) { if ($id) { return 'KB' + $id } } } catch { }
    return ''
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

function Set-QueueByCategory {
    param([object]$State)
    # Updates of a disabled category wait among the exclusions until it is enabled again.
    $enabled = @($State.Categories)
    $movable = @($State.Queue) + @($State.Skipped | Where-Object { $_.Category })
    $State.Queue = @($movable | Where-Object { $_.Category -in $enabled } | ForEach-Object { $_.Reason = ''; $_ })
    $State.Skipped = @($State.Skipped | Where-Object { -not $_.Category }) + @($movable | Where-Object { $_.Category -notin $enabled } |
        ForEach-Object { $_.Reason = 'Categoria disattivata: ' + (Get-CategoryLabel $State $_.Category); $_ })
}

function Sync-Categories {
    param([object]$State)
    # The monitor writes the operator's latest choice to categories.json; only the worker applies it.
    if (-not [IO.File]::Exists($script:CategoriesPath)) { return }
    try { $requested = @((Read-JsonState $script:CategoriesPath).Categories | ForEach-Object { [string]$_ }) }
    catch {
        Write-Log ('Scelta delle categorie non leggibile: ' + $_.Exception.Message) 'WARN'
        return
    }
    $wanted = @($State.AvailableCategories | Where-Object { $_.Key -in $requested } | ForEach-Object { [string]$_.Key })
    $changes = @($State.AvailableCategories | Where-Object { ($_.Key -in $wanted) -ne ($_.Key -in @($State.Categories)) })
    if (-not $changes) { return }
    foreach ($category in $changes) {
        Write-Log ('Categoria {0}: {1}' -f $(if ($category.Key -in $wanted) { 'attivata' } else { 'disattivata' }), $category.Label) 'INFO'
    }
    $State.Categories = $wanted
    Set-QueueByCategory $State
    Save-State $State
}

function Get-Candidates {
    param([object]$State, [object]$SearchResult, [object]$Platform)
    # Queue and exclusions reflect the latest successful scan only. The returned pass holds, in scan
    # order, every update a category can enable: Install-Queue installs those queued at their turn.
    $known = @($State.Skipped | ForEach-Object { $_.Id })
    $State.Queue = @()
    $State.Skipped = @()
    $reasons = @{
        Beta='Versione beta esclusa'; ServerUpgrade='Upgrade di Windows Server non autorizzato'
        UnknownUpgrade='Upgrade con versione di destinazione non identificabile'; Unknown='Classificazione non determinabile'
    }
    $pass = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $SearchResult.Updates.Count; $index++) {
        $update = $SearchResult.Updates.Item($index)
        $entry = [pscustomobject]@{ Id=(Get-UpdateId $update); Title=[string]$update.Title; KB=(Get-UpdateKB $update); Category=''; Reason='' }
        $category = Get-UpdateCategory $update $Platform
        if ($reasons.ContainsKey($category)) {
            $entry.Reason = $reasons[$category]
            $State.Skipped = @($State.Skipped) + @($entry)
            continue
        }
        if ($category -eq 'Windows11') { $State.Windows11UpgradeOffered = $true }
        $previous = Get-Failure $State $entry.Id
        if ($null -ne $previous -and [int]$previous.Attempts -ge $script:MaxAttempts) { continue }
        $entry.Category = $category
        $State.Queue = @($State.Queue) + @($entry)
        $pass.Add([pscustomobject]@{ Id=$entry.Id; Title=$entry.Title; KB=$entry.KB; Update=$update; Exclusive=([int]$update.InstallationBehavior.Impact -eq 2) })
    }
    Set-QueueByCategory $State
    foreach ($skipped in @($State.Skipped | Where-Object { $_.Id -notin $known })) {
        Write-Log ('{0} - {1}' -f $skipped.Title, $skipped.Reason) 'SKIP'
    }
    # Exclusive updates cannot share an installation with other updates.
    $queued = @($State.Queue | ForEach-Object { $_.Id })
    $exclusive = @($pass | Where-Object { $_.Exclusive -and $_.Id -in $queued }) | Select-Object -First 1
    if ($null -ne $exclusive) { return @($exclusive) }
    return $pass.ToArray()
}

function Install-Queue {
    param([object]$State, [object]$Session, [object[]]$Pass)
    # One WUA job per update: stop and category choices are honoured before each update starts.
    $outcome = [pscustomobject]@{ Attempted=0; Installed=0 }
    $reboot = $false
    foreach ($item in $Pass) {
        Sync-Categories $State
        if (Test-StopRequested $State) { return $outcome }
        $entry = @($State.Queue | Where-Object { $_.Id -eq $item.Id }) | Select-Object -First 1
        # No longer queued: its category was disabled while it waited.
        if ($null -eq $entry) { continue }
        $State.Queue = @($State.Queue | Where-Object { $_.Id -ne $item.Id })
        $outcome.Attempted++
        $update = $item.Update
        $progress = [pscustomobject]@{
            Title=$item.Title; KB=$item.KB; Index=$outcome.Attempted; Count=($outcome.Attempted + @($State.Queue).Count); Percent=$null
        }
        try {
            if ([bool]$update.InstallationBehavior.CanRequestUserInput) {
                Write-Log ("Potrebbe richiedere input, installazione non presidiata comunque tentata: $($item.Title)")
            }
            if (-not [bool]$update.EulaAccepted) { $update.AcceptEula() }
        } catch {
            Add-Failure $State $item 'EULA' $_.Exception.Message
            continue
        }
        $collection = New-Object -ComObject 'Microsoft.Update.UpdateColl'
        [void]$collection.Add($update)
        if (-not [bool]$update.IsDownloaded) {
            Write-Log "Download: $($item.Title)" 'DL'
            $downloader = $Session.CreateUpdateDownloader()
            $downloader.Updates = $collection
            $operation = Invoke-WuaOperation $State $downloader 'Download' $progress
            if ($operation.TimedOut) {
                Finish-Run $State 'Blocked' 'Download oltre il tempo massimo. L''operazione WUA e'' terminata; verificare prima di un nuovo avvio.'
                return $outcome
            }
            if (Test-StopRequested $State) { return $outcome }
            if (-not [bool]$update.IsDownloaded) {
                $result = $operation.Result.GetUpdateResult(0)
                Add-Failure $State $item 'Download' ("Result=$($result.ResultCode); HRESULT=$(Format-HResult $result.HResult)")
                continue
            }
            Write-Log "Scaricato: $($item.Title)" 'DL'
        }
        $installer = $Session.CreateUpdateInstaller()
        $installer.Updates = $collection
        $installer.AllowSourcePrompts = $false
        $installer.ForceQuiet = $true
        if ($installer.IsBusy) { throw 'Un''altra installazione Windows Update e'' in corso; nuovo tentativo piu'' tardi.' }
        if ([bool]$installer.RebootRequiredBeforeInstallation) {
            # Back to the queue: it is installed after the restart.
            $State.Queue = @($entry) + @($State.Queue)
            $outcome.Attempted--
            $reboot = $true
            break
        }
        Write-Log "Installazione: $($item.Title)" 'INST'
        $progress.Percent = $null
        $operation = Invoke-WuaOperation $State $installer 'Install' $progress
        $result = $operation.Result.GetUpdateResult(0)
        if ([int]$result.ResultCode -eq 2) {
            if (-not @($State.Installed | Where-Object { $_.Id -eq $item.Id }).Count) {
                $State.Installed = @($State.Installed) + @([pscustomobject]@{ Id=$item.Id; Title=$item.Title; KB=$item.KB })
            }
            Resolve-Failure $State $item.Id
            $outcome.Installed++
            Write-Log "Installato: $($item.Title)" 'OK'
        } else {
            $hresult = Format-HResult $result.HResult
            $reason = "Result=$($result.ResultCode); HRESULT=$hresult"
            # Diagnose actual WUA results, never infer failure from CanRequestUserInput.
            switch ($hresult) {
                '0x8024200A' { $reason += '; WU_E_UH_CANREQUIREINPUT: intervento manuale necessario, l''aggiornamento richiede input utente.' }
                '0x80240020' { $reason += '; WU_E_NO_INTERACTIVE_USER: intervento manuale necessario, nessun utente interattivo connesso.' }
                '0x80242004' { $reason += '; WU_E_UH_DOESNOTSUPPORTACTION: azione rifiutata da WUA (anche per installazione silenziosa non supportata); verifica dell''operatore.' }
            }
            Add-Failure $State $item 'Install' $reason
        }
        Save-State $State
        if ($operation.TimedOut) {
            Finish-Run $State 'Blocked' 'Installazione oltre il tempo massimo. L''operazione WUA e'' terminata ed esiti registrati; verificare un eventuale riavvio pendente.'
            return $outcome
        }
        if ([bool]$operation.Result.RebootRequired -or [bool]$result.RebootRequired) { $reboot = $true }
    }
    if (Test-StopRequested $State) { return $outcome }
    if ($reboot -or (Test-RebootRequired)) { Request-Restart $State 'Windows Update richiede un riavvio.' }
    return $outcome
}

function Invoke-WorkerCore {
    $state = Get-State
    if ($null -eq $state) { throw 'File di stato assente.' }
    $script:State = $state
    if ($state.Status -in $script:TerminalStates) { return }
    try {
        $bootId = Get-BootId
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
            # Counted only now that the new boot is confirmed.
            $state.Reboots = [int]$state.Reboots + 1
            # The planned restart ended the monitor: drop its stale lock instead of treating it as a stop.
            $null = Test-MonitorLost
            Write-Log 'Riavvio completato.' 'BOOT'
            Set-Phase $state 'Resume'
            if (Test-StopRequested $state) { return }
            # Give services started at boot time to settle before the first scan.
            Start-Sleep -Seconds 30
        }
        if (Test-StopRequested $state) { return }
        # Refreshed on every worker start: restarts and feature updates change build and network.
        $state.Machine = Get-MachineInfo
        Save-State $state
        $platform = Get-SupportedPlatform
        if (Test-UwfEnabled) {
            Finish-Run $state 'Blocked' 'Unified Write Filter attivo: usare la modalita'' di manutenzione UWF di Windows.'
            return
        }
        for ($round = 1; $round -le 30; $round++) {
            if ([DateTime]::UtcNow -ge [DateTime]::Parse([string]$state.StartedUtc).ToUniversalTime().AddDays(7)) {
                Finish-Run $state 'Blocked' 'Superato il limite di 7 giorni per esecuzione.'
                return
            }
            Sync-Categories $state
            if (Test-StopRequested $state) { return }
            if (Test-RebootRequired) {
                Request-Restart $state 'riavvio di Windows Update in sospeso.'
                return
            }
            Write-Log $(if ([int]$state.EmptyScans) { 'Ricerca di conferma.' } else { 'Ricerca aggiornamenti.' }) 'SCAN'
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
            Write-Log ('{0} aggiornamenti rilevati, {1} in coda.' -f $searchResult.Updates.Count, @($state.Queue).Count)
            if (-not @($state.Queue).Count) {
                $state.EmptyScans = [int]$state.EmptyScans + 1
                if ($state.EmptyScans -lt 2) {
                    Set-Phase $state 'Verify' 'Nessun aggiornamento eleggibile: nuova ricerca di conferma.'
                    Start-Sleep -Seconds 20
                    continue
                }
                Complete-UpdateRun $state $platform
                return
            }
            $state.EmptyScans = 0
            Save-State $state
            $outcome = Install-Queue $state $session $candidates
            if ($state.Status -ne 'Running') { return }
            if ($outcome.Attempted -and -not $outcome.Installed) {
                Write-Log 'Nessuna installazione riuscita: nuovo tentativo entro 15 minuti.' 'WARN'
                Set-Phase $state 'Retry' 'Nessuna installazione riuscita: nuovo tentativo entro 15 minuti.'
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
        Write-Log "Errore Windows Update: $message" 'ERROR'
        if ($state.RebootCommitted -and $state.Status -eq 'WaitingForReboot') {
            Finish-Run $state 'Blocked' "Esito del riavvio non confermabile: $message"
        } elseif ($state.ActiveOperation -or $state.Status -eq 'Blocked') {
            Finish-Run $state 'Blocked' "Esito WUA non confermabile: $message. Nessun altro aggiornamento o riavvio verra'' avviato."
        } elseif (Test-StopRequested $state) {
            return
        } elseif ([int]$state.ConsecutiveErrors -ge $script:MaxAttempts) {
            Finish-Run $state 'Blocked' "Errore Windows Update ripetuto: $message"
        } else {
            Write-Log 'Errore temporaneo: nuovo tentativo entro 15 minuti.' 'WARN'
            Set-Phase $state 'Retry' 'Errore temporaneo: nuovo tentativo entro 15 minuti.'
        }
    }
}

function Invoke-Worker {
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
    $parent = Split-Path -Parent $script:Root
    $parentCreated = -not (Test-Path -LiteralPath $parent)
    # Created already owned by Administrators and open to SYSTEM and Administrators only, with no
    # inheritance: unprivileged users never get a moment to replace SYSTEM code.
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetSecurityDescriptorSddlForm('O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)')
    foreach ($path in @($parent, $script:Root)) { [void][IO.Directory]::CreateDirectory($path, $acl) }
    # A folder that was already there got nothing from the lines above: checked, never trusted.
    Assert-RuntimeFolder
    return $parentCreated
}

function Test-InteractiveConsole {
    return ($Host.Name -eq 'ConsoleHost' -and [Environment]::UserInteractive -and
        -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected -and
        [Diagnostics.Process]::GetCurrentProcess().SessionId -ne 0)
}

function Test-MonitorAvailable {
    param([string]$Exe)
    if (-not ((Test-InteractiveConsole) -and [IO.File]::Exists($Exe))) { return $false }
    # The monitor needs console virtual terminal support: probed before anything changes.
    & $Exe check
    return ($LASTEXITCODE -eq 0)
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

function Register-MonitorTask {
    param([string]$PowerShellExe)
    # Reopen the monitor at logon of the operator who started the run; no password is stored.
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Action Monitor' -f $script:WorkerPath
    $action = New-ScheduledTaskAction -Execute $PowerShellExe -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $sid
    $principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances Parallel -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $script:MonitorTaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
}

function Invoke-Start {
    $platform = Get-SupportedPlatform
    if (Test-UwfEnabled) { throw 'Unified Write Filter attivo: usare la modalita'' di manutenzione UWF prima di aggiornare.' }
    if (-not $PSCommandPath) { throw 'Start richiede un file .ps1 locale.' }
    $sourceExe = Join-Path $PSScriptRoot $script:ExeName
    $previous = Get-State
    if ($null -ne $previous -and ($previous.Status -notin $script:TerminalStates -or $previous.ActiveOperation -or $previous.RebootCommitted)) {
        if ($previous.Version -ne $script:StateVersion) {
            throw "Resta lo stato di un'esecuzione di una versione precedente, attiva o di esito incerto: attenderne la fine o usarne lo Stop; se e' gia' conclusa, riavviare Windows, verificare il sistema e rimuovere $($script:Root)."
        }
        # An ended run keeps its state while an operation or a restart may still be in progress:
        # only a new boot of Windows proves they are over, and then a new run can start.
        $over = $previous.Status -in $script:TerminalStates
        if ($over -and $previous.ActiveOperation) { $over = Test-BootChanged $previous.OperationBootId (Get-BootId) }
        if ($over -and $previous.RebootCommitted) { $over = Test-BootChanged $previous.RebootBootId (Get-BootId) }
        if (-not $over) {
            # Never overwrite the worker of an active run: attach to it instead.
            if ($previous.Status -in $script:TerminalStates) {
                Write-Host 'Esecuzione precedente conclusa con esito incerto: lo stato resta finche'' Windows non viene riavviato. Verificare il sistema, riavviare e rilanciare.'
            } else {
                Write-Host 'Esecuzione DaScript Windows Update gia'' attiva su questo computer.'
            }
            Remove-SourceFiles
            Invoke-Monitor
            return
        }
    }
    $tui = Test-MonitorAvailable $sourceExe
    $choice = Get-CategoryChoice $platform
    # With a monitor the run starts at once with the defaults; categories change from the monitor.
    if ($Categories) { $selected = @(Resolve-Categories $platform $Categories) }
    elseif ($tui) { $selected = @($choice.Default) }
    else { throw 'Monitor non disponibile in questa console: per l''avvio senza monitor specificare -Categories (es. -Categories Ordinary,Drivers) e, su Server, -AllowServerReboot.' }
    if ($platform.IsServer -and -not $AllowServerReboot) {
        throw 'Windows Server: i riavvii automatici richiedono -AllowServerReboot. Nessuna modifica.'
    }
    $machine = Get-MachineInfo
    Initialize-WuaCallback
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
        foreach ($path in @($script:StopPath, $script:CategoriesPath, $script:MonitorLockPath, $script:BackupPath, $script:StatePath)) {
            if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
        $state = [pscustomobject]@{
            Version=$script:StateVersion; RunId=[Guid]::NewGuid().ToString('N'); Status='Running'
            Phase='Queued'; Message=''; UpdatedUtc=''; StartedUtc=[DateTime]::UtcNow.ToString('o'); Machine=$machine
            IsServer=[bool]$platform.IsServer; AllowServerReboot=[bool]$AllowServerReboot
            AvailableCategories=@(New-CategoryList $choice.Available); Categories=@($selected)
            EmptyScans=0; Reboots=0; RebootRequests=0; RebootBootId=''; RebootRequestedUtc=''; RebootCommitted=$false
            ConsecutiveErrors=0; ActiveOperation=''; OperationBootId=''; OperationStartedUtc=''; OperationProcessId=0
            Progress=$null; StopRequested=$false; StopReason=''; Windows11UpgradeOffered=$false
            Queue=@(); Installed=@(); Skipped=@(); Failures=@(); Events=@(); EventSeq=0
            ParentCreated=[bool]$parentCreated; CleanupError=''
        }
        $script:State = $state
        Write-Log ('Avvio' + $(if ($script:DaScriptVersion) { " DaScript v$($script:DaScriptVersion)" }) + '. Categorie: ' + (@($selected | ForEach-Object { $script:CategoryLabels[$_] }) -join ', ') + '.')
        # Saved first, so any later failure is cleaned up by Remove-RunArtifacts.
        Save-State $state
        # The worker needs the boot id: made now, so a start that fails leaves no registry key either.
        $null = Get-BootId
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
            Write-Log ('Avvio non riuscito: ' + $_.Exception.Message) 'ERROR'
            Set-Phase $state 'Blocked' ('Avvio non riuscito: ' + $_.Exception.Message)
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
    if ($state.Version -ne $script:StateVersion) {
        Write-Host ('Esecuzione di una versione diversa: stato {0}, fase {1}. {2}' -f $state.Status, $state.Phase, $state.Message)
        return
    }
    [pscustomobject]@{
        Stato=$state.Status; Fase=$state.Phase; Dettaglio=$state.Message
        Categorie=(@($state.Categories) -join ', '); Installati=@($state.Installed).Count; InCoda=@($state.Queue).Count
        Esclusi=@($state.Skipped).Count; ErroriAperti=@($state.Failures | Where-Object { -not $_.Resolved }).Count
        Riavvii=$state.Reboots; ArrestoRichiesto=[bool]$state.StopRequested; OperazioneAttiva=$state.ActiveOperation
        Avvio=$state.StartedUtc; Aggiornato=$state.UpdatedUtc; ErrorePulizia=$state.CleanupError
    } | Format-List | Out-Host
    foreach ($entry in @($state.Events | Select-Object -Last 10)) {
        Write-Host ('{0} {1,-5} {2}' -f ([DateTime]::Parse($entry.Time).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')), $entry.Level, $entry.Message)
    }
}

function Wait-RunCleanup {
    param([object]$LastState, [int]$TimeoutSeconds = 120)
    # Silent once the runtime folder and both tasks are verified gone; returns $true after a warning.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $state = $null
        try { $state = Get-State } catch { }
        if ($null -ne $state -and $state.RunId -eq $LastState.RunId) {
            if ($state.CleanupError) { Write-Warning ('Pulizia incompleta: ' + $state.CleanupError + ' Rilanciare il comando di avvio per ripulire.'); return $true }
            if ($state.ActiveOperation -or $state.RebootCommitted) { Write-Warning 'Stato conservato per sicurezza (operazione o riavvio di esito incerto). Verificare il sistema; dopo un riavvio di Windows il comando di avvio riparte.'; return $true }
        }
        if (-not (Test-Path -LiteralPath $script:Root)) {
            $left = @(Get-ScheduledTask -TaskPath '\' -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -in @($script:TaskName, $script:MonitorTaskName) })
            if ($LastState.ParentCreated -and (Test-Path -LiteralPath (Split-Path -Parent $script:Root))) { $left += Split-Path -Parent $script:Root }
            if ($left) { Write-Warning ('Pulizia incompleta, residui: ' + (@($left | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.TaskName } }) -join ', ')); return $true }
            return $false
        }
        Start-Sleep -Seconds 1
    }
    Write-Warning 'Pulizia non confermata entro 2 minuti: controllare con -Action Status.'
    return $true
}

function Wait-Close {
    param([bool]$Warned)
    # The final screen printed by the monitor stays on the console until the operator closes it.
    if ($Warned) { $Host.UI.RawUI.FlushInputBuffer() }
    while ([Console]::ReadKey($true).Key -ne [ConsoleKey]::Enter) { }
    [Console]::CursorVisible = $true
    Write-Host ''
}

function Invoke-Monitor {
    $state = Get-State
    if ($null -eq $state) { Write-Host 'Nessuna esecuzione DaScript Windows Update in corso.'; return }
    if ($state.Version -ne $script:StateVersion) { throw 'Lo stato appartiene a una versione diversa di DaScript.' }
    if (-not (Test-MonitorAvailable $script:ExePath)) { Show-Status; return }
    & $script:ExePath monitor --state $script:StatePath --worker $script:WorkerPath
    switch ($LASTEXITCODE) {
        0 { }
        6 { Write-Warning 'Monitor gia'' aperto in un''altra finestra: l''esecuzione prosegue.'; Show-Status; return }
        default { Write-Warning "Monitor terminato in modo anomalo (codice $LASTEXITCODE)."; Show-Status; return }
    }
    # The monitor has exited, so the worker can now remove its executable as well.
    $last = $null
    try { $last = Get-State } catch { }
    if ($null -eq $last) { $last = $state }
    Wait-Close (Wait-RunCleanup $last)
}

function Invoke-Stop {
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
        # Short texts: the monitor shows the last line in a single row.
        if ($state.RebootCommitted) {
            Write-Warning 'Riavvio gia'' in corso: arresto applicato dopo il riavvio.'
        } else {
            Write-Host 'Arresto richiesto: nessun nuovo aggiornamento o riavvio.'
        }
    } finally { Exit-RunLock $control }
    # Wake an idle worker; the task and mutex prevent concurrent execution.
    $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    if ($null -ne $task) { Start-ScheduledTask -TaskName $script:TaskName }
    else { Write-Warning 'Task del worker assente: stop registrato, arresto non confermabile.' }
}

# Every action reads or runs files of the runtime folder.
Assert-Administrator
Assert-RuntimeFolder
switch ($Action) {
    'Start'   { Invoke-Start }
    'Worker'  { Invoke-Worker }
    'Monitor' { Invoke-Monitor }
    'Status'  { Show-Status }
    'Stop'    { Invoke-Stop }
}
