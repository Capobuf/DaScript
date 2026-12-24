#Requires -Version 5.1
# Loads only the functions of IPConfig.ps1; adapter, addresses and netsh are synthetic: no adapter is
# read or changed. The requests have the JSON form the UI sends. "set address" must run exactly when
# replacesAddress (tui/model.go) says so: that is when the UI asks before dropping extra addresses
# or a remote session.
$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\IPConfig.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($node in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    Set-Item -Path "Function:\$($node.Name)" -Value $node.Body.GetScriptBlock()
}
$script:checks = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}

function Test-Admin { $script:admin }
function Get-NetAdapter { $script:adapter }
function Get-NetIPInterface { param($InterfaceIndex, $AddressFamily) [pscustomobject]@{ Dhcp = $(if ($script:dhcp) { 'Enabled' } else { 'Disabled' }) } }
function Get-NetIPAddress {
    param($InterfaceIndex, $AddressFamily, $IPAddress, $ErrorAction)
    if ($IPAddress) { return [pscustomobject]@{ AddressState = $script:addressState } }
    foreach ($a in $script:addresses) { $ip, $prefix = $a -split '/'; [pscustomobject]@{ IPAddress = $ip; PrefixLength = [int]$prefix } }
}
function Get-NetRoute {
    param($InterfaceIndex, $AddressFamily, $ErrorAction)
    foreach ($g in $script:gateways) { [pscustomobject]@{ DestinationPrefix = '0.0.0.0/0'; NextHop = $g } }
    [pscustomobject]@{ DestinationPrefix = '192.0.2.0/24'; NextHop = '0.0.0.0' }
}
function Get-StaticDns { param($Guid) $script:staticDns }
function Get-DnsClient { param($InterfaceIndex) [pscustomobject]@{ RegisterThisConnectionsAddress = $script:register; UseSuffixWhenRegistering = $false } }
function Invoke-Netsh {
    $command = ($args -join ' ') -replace '^interface ipv4 ', ''
    $script:calls += $command
    if ($script:failOn -and $command -like $script:failOn) { throw 'netsh: synthetic failure' }
}

# The adapter as Windows reports it before each case: static, one address, one gateway, one DNS server.
function Reset-Adapter {
    $script:admin, $script:dhcp, $script:register, $script:addressState, $script:failOn = $true, $false, $true, 'Preferred', $null
    $script:adapter = [pscustomobject]@{ InterfaceGuid = '{11111111-2222-3333-4444-555555555555}'; MacAddress = '00-00-5E-00-53-01'; Status = 'Up'; ifIndex = 7 }
    $script:addresses, $script:gateways, $script:staticDns = @('192.0.2.10/24'), @('192.0.2.1'), @('192.0.2.53')
}
# Applies a request and returns the netsh commands run, or "ERROR: message | commands".
function Invoke-Apply([string]$Fields) {
    $script:calls = @()
    $request = ConvertFrom-Json ('{"op":"apply","id":"{11111111-2222-3333-4444-555555555555}","mac":"00-00-5E-00-53-01",' + $Fields + '}')
    try { Set-IPv4 $request } catch { return 'ERROR: ' + $_.Exception.Message + ' | ' + ($script:calls -join ' | ') }
    return $script:calls -join ' | '
}
$same = '"dhcp":false,"address":"192.0.2.10","prefix":24,"mask":"255.255.255.0","gateway":"192.0.2.1","dnsAuto":false,"dns":["192.0.2.53"]'
$auto = '"dhcp":true,"dnsAuto":true,"dns":[]'
$setSame = 'set address name=7 source=static address=192.0.2.10 mask=255.255.255.0 gateway=192.0.2.1'

# Manual adapter: nothing runs for the same values; each part changes alone.
Reset-Adapter
Assert-True ((Invoke-Apply $same) -eq '') 'Unchanged values ran netsh.'
$got = Invoke-Apply ($same -replace '\["192.0.2.53"\]', '["198.51.100.1","198.51.100.2"]')
Assert-True ($got -eq 'set dnsservers name=7 source=static address=198.51.100.1 register=primary validate=no | add dnsservers name=7 address=198.51.100.2 index=2 validate=no') "DNS only: $got"
$got = Invoke-Apply ($same -replace '\["192.0.2.53"\]', '[]')
Assert-True ($got -eq 'set dnsservers name=7 source=static address=none register=primary') "No DNS: $got"
$script:register = $false
$got = Invoke-Apply ($same -replace '\["192.0.2.53"\]', '[]')
Assert-True ($got -like '* register=none') "DNS registration not kept: $got"
Reset-Adapter
$got = Invoke-Apply ($same -replace '192.0.2.10', '192.0.2.20')
Assert-True ($got -eq 'set address name=7 source=static address=192.0.2.20 mask=255.255.255.0 gateway=192.0.2.1') "Address only: $got"
$got = Invoke-Apply ($same -replace '"gateway":"192.0.2.1",', '')
Assert-True ($got -eq 'set address name=7 source=static address=192.0.2.10 mask=255.255.255.0 gateway=none') "Gateway removed: $got"

# Extra addresses or gateways: the same request rewrites them (the UI has asked first).
$script:addresses = @('192.0.2.10/24', '192.0.2.99/24')
Assert-True ((Invoke-Apply $same) -eq $setSame) 'An extra address was kept.'
Reset-Adapter
$script:gateways = @('192.0.2.1', '192.0.2.254')
Assert-True ((Invoke-Apply $same) -eq $setSame) 'An extra gateway was kept.'

# Manual to DHCP and back; with DHCP already on only the DNS part can change.
Reset-Adapter
$got = Invoke-Apply $auto
Assert-True ($got -eq 'set address name=7 source=dhcp | set dnsservers name=7 source=dhcp register=primary') "To DHCP: $got"
$script:dhcp, $script:staticDns = $true, @()
Assert-True ((Invoke-Apply $auto) -eq '') 'DHCP already on ran netsh.'
$got = Invoke-Apply '"dhcp":true,"dnsAuto":false,"dns":["192.0.2.53"]'
Assert-True ($got -eq 'set dnsservers name=7 source=static address=192.0.2.53 register=primary validate=no') "DHCP with manual DNS: $got"
$got = Invoke-Apply ($same -replace '\["192.0.2.53"\]', '[]')
Assert-True ($got -eq $setSame) "DHCP to manual: $got"

# Failures: a conflict leaves the DNS alone; a DNS error after the address says what was applied.
Reset-Adapter
$script:addressState = 'Duplicate'
$got = Invoke-Apply ($same -replace '192.0.2.10', '192.0.2.20' -replace '\["192.0.2.53"\]', '[]')
Assert-True ($got -like 'ERROR: *Duplicate*DNS non modificati | set address *' -and $got -notlike '*dnsservers*') "Address conflict: $got"
Reset-Adapter
$script:failOn = '*dnsservers*'
$got = Invoke-Apply ($same -replace '192.0.2.10', '192.0.2.20' -replace '\["192.0.2.53"\]', '[]')
Assert-True ($got -like 'ERROR: indirizzo applicato, DNS non applicati*') "DNS failure after the address: $got"
$got = Invoke-Apply ($same -replace '\["192.0.2.53"\]', '[]')
Assert-True ($got -like 'ERROR: netsh: synthetic failure*') "DNS failure alone: $got"

# The adapter is checked again before any change: rights, presence, MAC, enabled.
foreach ($case in @(
        @{ Change = { $script:admin = $false }; Like = '*amministratore*' }
        @{ Change = { $script:adapter.MacAddress = '00-00-5E-00-53-FF' }; Like = '*non corrisponde*' }
        @{ Change = { $script:adapter.Status = 'Not Present' }; Like = '*non presente*' }
        @{ Change = { $script:adapter.InterfaceGuid = '{other}' }; Like = '*non presente*' }
        @{ Change = { $script:adapter.Status = 'Disabled' }; Like = '*disabilitata*' })) {
    Reset-Adapter
    & $case.Change
    $got = Invoke-Apply $auto
    Assert-True ($got -like "ERROR: $($case.Like) | ") "Change not refused ($($case.Like)): $got"
}
Write-Output ("PASS: $script:checks IPv4 apply checks (synthetic adapter and netsh; no adapter read or changed).")
