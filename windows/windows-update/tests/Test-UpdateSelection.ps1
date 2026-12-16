#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Load only platform/category functions; never execute the script's entry points.
$source = Join-Path $PSScriptRoot '..\WindowsUpdate.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$names = @('Get-SupportedPlatform', 'Get-CategoryChoice', 'Resolve-Categories', 'Get-UpdateId', 'Get-UpdateKB', 'Test-FeatureUpgrade',
    'Get-UpdateCategory', 'Get-Candidates', 'Set-QueueByCategory', 'New-CategoryList', 'Get-CategoryLabel', 'Get-Failure')
foreach ($node in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($node.Name -in $names) { . ([scriptblock]::Create($node.Extent.Text)) }
}
$script:AllCategories = @('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate', 'Windows11')
$script:CategoryLabels = @{
    Ordinary='Ordinari'; Optional='Facoltativi'; Drivers='Driver'; Firmware='Firmware / BIOS'
    FeatureUpdate='Feature update'; Windows11='Upgrade a Windows 11'
}
$script:MaxAttempts = 3
$script:log = [Collections.Generic.List[object]]::new()
function Write-Log { param($Message, $Level = 'INFO') $script:log.Add([pscustomobject]@{ Message=$Message; Level=$Level }) }

# Substitute only the OS read. Updates below are synthetic WUA metadata.
function Get-CimInstance { param($ClassName) return $script:testOS }
$script:checks = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function Assert-Throws {
    param([scriptblock]$Operation, [string]$Expected)
    try { & $Operation | Out-Null }
    catch {
        Assert-True ($_.Exception.Message -like $Expected) ('Unexpected error: ' + $_.Exception.Message)
        return
    }
    throw ('Expected rejection: ' + $Expected)
}

# Platforms: ProductType decides client/server, build decides Windows 10/11; edition names are not used.
$script:testOS = [pscustomobject]@{ ProductType=1; Version='10.0.19045'; Caption='Microsoft Windows 10 Enterprise LTSC' }
$win10 = Get-SupportedPlatform
Assert-True ($win10.IsWindows10 -and -not $win10.IsWindows11 -and -not $win10.IsServer) 'Windows 10 detection failed.'
Assert-True ($win10.Caption -eq 'Windows 10 Enterprise LTSC') 'Caption prefix not removed.'
$script:testOS = [pscustomobject]@{ ProductType=1; Version='10.0.26100'; Caption='Windows 11 IoT Enterprise' }
$win11 = Get-SupportedPlatform
Assert-True ($win11.IsWindows11 -and -not $win11.IsWindows10) 'Windows 11 detection failed.'
foreach ($case in @(@{ Type=3; Version='10.0.14393' }, @{ Type=2; Version='10.0.17763' }, @{ Type=3; Version='10.0.26100' })) {
    $script:testOS = [pscustomobject]@{ ProductType=$case.Type; Version=$case.Version; Caption='Server' }
    $server = Get-SupportedPlatform
    Assert-True ($server.IsServer -and -not $server.IsWindows10 -and -not $server.IsWindows11) 'Server detection failed.'
}
$script:testOS = [pscustomobject]@{ ProductType=3; Version='10.0.10240'; Caption='Server' }
Assert-Throws { Get-SupportedPlatform } '*Server 2016*'
$script:testOS = [pscustomobject]@{ ProductType=1; Version='6.3.9600'; Caption='Windows 8.1' }
Assert-Throws { Get-SupportedPlatform } '*Windows 10*'
$script:testOS = [pscustomobject]@{ ProductType=0; Version='10.0.19045'; Caption='?' }
Assert-Throws { Get-SupportedPlatform } '*client o server*'

# Applicable categories and defaults; Server never offers feature upgrades.
Assert-True (((Get-CategoryChoice $win10).Available -join ',') -eq 'Ordinary,Optional,Drivers,Firmware,FeatureUpdate,Windows11') 'Windows 10 categories.'
Assert-True (((Get-CategoryChoice $win10).Default -join ',') -eq 'Ordinary,Optional,Drivers,Firmware,FeatureUpdate') 'Windows 11 upgrade must be off by default.'
Assert-True ('Windows11' -notin (Get-CategoryChoice $win11).Available) 'Windows 11 upgrade offered on Windows 11.'
Assert-True (((Get-CategoryChoice $server).Available -join ',') -eq 'Ordinary,Optional,Drivers,Firmware') 'Server categories.'
Assert-True (((Get-CategoryChoice $server).Default -join ',') -eq 'Ordinary') 'Server defaults.'

# -Categories through powershell.exe -File arrives as one comma-separated string.
Assert-True (((Resolve-Categories $win10 @('Ordinary, Drivers,Ordinary')) -join ',') -eq 'Ordinary,Drivers') 'Comma list not split or not deduplicated.'
Assert-True (((Resolve-Categories $server @('Ordinary', 'FeatureUpdate') 3>$null) -join ',') -eq 'Ordinary') 'Non-applicable category was not ignored.'
Assert-Throws { Resolve-Categories $win10 @('Ordinario') } '*Categoria sconosciuta*'
Assert-Throws { Resolve-Categories $server @('Windows11') 3>$null } '*Nessuna categoria*'

$upgradeCategory = [pscustomobject]@{ CategoryID='3689bdc8-b205-4af4-8d4a-a63924c5e9d5' }
function New-TestUpdate {
    param([string]$Title, [int]$Type = 1, [bool]$BrowseOnly = $false, [bool]$Upgrade = $false, [string]$DriverClass = '')
    $update = [pscustomobject]@{
        Identity=[pscustomobject]@{ UpdateID=$Title; RevisionNumber=1 }
        Title=$Title; Type=$Type; IsBeta=$false; BrowseOnly=$BrowseOnly
        Categories=@($(if ($Upgrade) { $upgradeCategory }))
        InstallationBehavior=[pscustomobject]@{ CanRequestUserInput=$false; Impact=0 }
    }
    if ($Type -eq 2) { $update | Add-Member -NotePropertyName DriverClass -NotePropertyValue $DriverClass }
    return $update
}
function New-TestState {
    param([string[]]$Categories)
    return [pscustomobject]@{
        AvailableCategories=@(New-CategoryList $script:AllCategories); Categories=$Categories
        Queue=@(); Failures=@(); Skipped=@(); Windows11UpgradeOffered=$false; Windows11UpgradeStatus='Requested'
    }
}
function Select-TestUpdate {
    param($State, [object[]]$Updates, $Platform = $win10)
    $collection = [pscustomobject]@{ Entries=$Updates; Count=$Updates.Count }
    $collection | Add-Member -MemberType ScriptMethod -Name Item -Value { param($index) return $this.Entries[$index] }
    return @(Get-Candidates $State ([pscustomobject]@{ Updates=$collection }) $Platform)
}

# One category per update from documented metadata only.
$cumulative = New-TestUpdate 'Cumulative Update'
$preview = New-TestUpdate 'Cumulative Update Preview' -BrowseOnly $true
$driver = New-TestUpdate 'Network driver' -Type 2 -DriverClass 'Net'
$firmware = New-TestUpdate 'System firmware' -Type 2 -DriverClass 'Firmware'
$feature10 = New-TestUpdate 'Feature update to Windows 10, version 22H2' -Upgrade $true
$feature11 = New-TestUpdate 'Windows 11, version 25H2' -Upgrade $true
$unknown = New-TestUpdate 'Operating system upgrade' -Upgrade $true
Assert-True ((Get-UpdateCategory $cumulative $win10) -eq 'Ordinary') 'Ordinary.'
Assert-True ((Get-UpdateCategory $preview $win10) -eq 'Optional') 'BrowseOnly must be Optional.'
Assert-True ((Get-UpdateCategory $driver $win10) -eq 'Drivers') 'Driver.'
Assert-True ((Get-UpdateCategory $firmware $win10) -eq 'Firmware') 'Firmware INF class.'
Assert-True ((Get-UpdateCategory (New-TestUpdate 'Optional driver' -Type 2 -BrowseOnly $true) $win10) -eq 'Drivers') 'Optional drivers stay drivers.'
Assert-True ((Get-UpdateCategory $feature10 $win10) -eq 'FeatureUpdate') 'Windows 10 feature update.'
Assert-True ((Get-UpdateCategory $feature11 $win10) -eq 'Windows11') 'Windows 10 to 11 upgrade.'
Assert-True ((Get-UpdateCategory $feature11 $win11) -eq 'FeatureUpdate') 'Windows 11 feature update.'
Assert-True ((Get-UpdateCategory $feature10 $win11) -eq 'UnknownUpgrade') 'Cross-family upgrade on Windows 11.'
Assert-True ((Get-UpdateCategory $unknown $win10) -eq 'UnknownUpgrade') 'Upgrade without an identifiable target.'
Assert-True ((Get-UpdateCategory $feature10 $server) -eq 'ServerUpgrade') 'Server upgrades must never be categorized as allowed.'
$beta = New-TestUpdate 'Beta driver' -Type 2
$beta.IsBeta = $true
Assert-True ((Get-UpdateCategory $beta $win10) -eq 'Beta') 'Beta.'

# Filtering by the operator's choice; every exclusion is reported with a reason.
$all = @($cumulative, $preview, $driver, $firmware, $feature10, $feature11, $unknown, $beta)
$state = New-TestState @('Ordinary')
$pass = @(Select-TestUpdate $state $all)
Assert-True ((@($state.Queue | ForEach-Object { $_.Title }) -join ',') -eq 'Cumulative Update') 'Only ordinary updates must be queued.'
# The pass keeps updates of disabled categories in scan order: one enabled during the pass is installed in turn.
Assert-True ($pass.Count -eq 6) 'Pass does not hold every update a category can enable.'
Assert-True (@($state.Skipped).Count -eq 7) 'Excluded updates not reported.'
Assert-True (@($state.Skipped | Where-Object { $_.Reason -eq 'Categoria disattivata: Firmware / BIOS' }).Count -eq 1) 'Exclusion reason missing.'
Assert-True (@($state.Queue).Count -eq 1 -and $state.Queue[0].Category -eq 'Ordinary') 'Queue does not hold the selected update.'
Assert-True (@($script:log | Where-Object { $_.Level -eq 'SKIP' }).Count -eq 7) 'Exclusions not reported in the activity.'
$script:log.Clear()
$null = @(Select-TestUpdate $state $all)
Assert-True (@($script:log | Where-Object { $_.Level -eq 'SKIP' }).Count -eq 0) 'Unchanged exclusions reported again by a new scan.'

# A category changed during the run moves its updates between queue and exclusions; fixed exclusions stay.
$state.Categories = @('Firmware')
Set-QueueByCategory $state
Assert-True ((@($state.Queue | ForEach-Object { $_.Title }) -join ',') -eq 'System firmware' -and -not $state.Queue[0].Reason) 'Enabled category not queued.'
Assert-True (@($state.Skipped | Where-Object { $_.Title -eq 'Cumulative Update' -and $_.Reason -eq 'Categoria disattivata: Ordinari' }).Count -eq 1) 'Disabled category not excluded.'
Assert-True (@($state.Skipped | Where-Object { $_.Title -eq 'Beta driver' -and $_.Reason -eq 'Versione beta esclusa' }).Count -eq 1 -and @($state.Skipped).Count -eq 7) 'A fixed exclusion changed.'
$state.Categories = @()
Set-QueueByCategory $state
Assert-True (@($state.Queue).Count -eq 0 -and @($state.Skipped).Count -eq 8) 'No category left an update queued.'
$state = New-TestState @('Ordinary', 'Optional', 'Drivers', 'Firmware', 'FeatureUpdate', 'Windows11')
$selected = @(Select-TestUpdate $state $all)
Assert-True ($selected.Count -eq 6) 'All authorized categories must be selected.'
Assert-True ($state.Windows11UpgradeOffered -and $state.Windows11UpgradeStatus -eq 'Offered') 'Windows 11 offer not recorded.'
Assert-True (@($state.Skipped).Count -eq 2) 'Unknown upgrade and beta must stay excluded even with every category.'
$state = New-TestState @('Ordinary', 'Drivers')
$null = Select-TestUpdate $state @($firmware)
Assert-True (@($state.Queue).Count -eq 0) 'Firmware INF class must follow the Firmware choice, not Drivers.'
$state = New-TestState @('Ordinary', 'Optional', 'Drivers', 'Firmware')
Assert-True (@(Select-TestUpdate $state @($feature10, $cumulative) $server).Count -eq 1) 'A Server upgrade was selected.'
Assert-True (@($state.Skipped | Where-Object { $_.Reason -like '*Server*' }).Count -eq 1) 'Server upgrade exclusion not reported.'
$kb = New-TestUpdate 'Update with KB'
$kb | Add-Member -NotePropertyName KBArticleIDs -NotePropertyValue @('5000001')
$state = New-TestState @('Ordinary')
Assert-True ((@(Select-TestUpdate $state @($kb, $cumulative))[0].KB -eq 'KB5000001') -and $state.Queue[1].KB -eq '') 'KB not read, or invented when missing.'

# Exclusive updates run alone; possible user input does not exclude; failed updates stop after MaxAttempts.
$exclusive = New-TestUpdate 'Servicing stack'
$exclusive.InstallationBehavior.Impact = 2
$state = New-TestState @('Ordinary')
$selected = @(Select-TestUpdate $state @($cumulative, $exclusive))
Assert-True ($selected.Count -eq 1 -and $selected[0].Title -eq 'Servicing stack') 'Exclusive update must be installed alone.'
$cumulative.InstallationBehavior.CanRequestUserInput = $true
Assert-True (@(Select-TestUpdate $state @($cumulative)).Count -eq 1 -and -not @($state.Skipped).Count) 'Possible interaction excluded an update.'
$state.Failures = @([pscustomobject]@{ Id='Cumulative Update:1'; Attempts=3; Resolved=$false })
Assert-True (@(Select-TestUpdate $state @($cumulative)).Count -eq 0) 'MaxAttempts not enforced.'

# Choices survive the JSON state used across restarts; exclusions reflect only the latest scan.
$state = New-TestState @('Ordinary', 'Drivers')
$null = @(Select-TestUpdate $state @($preview))
Assert-True (@($state.Skipped).Count -eq 1) 'Preview not excluded.'
$state = $state | ConvertTo-Json -Depth 6 | ConvertFrom-Json
$null = Select-TestUpdate $state @($driver, $preview)
Assert-True ((@($state.Queue | ForEach-Object { $_.Title }) -join ',') -eq 'Network driver') 'Choices lost after a JSON round trip.'
$single = New-TestState @('Ordinary') | ConvertTo-Json -Depth 6 | ConvertFrom-Json
Assert-True (@(Select-TestUpdate $single @($cumulative)).Count -eq 1) 'A single persisted category was not honoured.'
$null = @(Select-TestUpdate $state @())
Assert-True (@($state.Skipped).Count -eq 0) 'An offer absent from the latest scan remained excluded.'
Write-Output ("PASS: $script:checks checks (synthetic platform/category/selection cases; no updates or system changes).")
