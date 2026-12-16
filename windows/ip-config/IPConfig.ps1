#Requires -Version 5.1
<#
.SYNOPSIS
    DaScript IP Config: IPv4 profiles, DHCP/static switch and DHCP diagnostics for one network adapter.
.DESCRIPTION
    Starts DaScript-IPConfig.exe from the same folder. The console UI runs this script again with
    -Serve as its worker: one JSON request per line on standard input, one JSON answer per line on
    standard output. Reading needs no elevation; every change requires administrator rights and
    touches only the IPv4 settings of the adapter named in the request.
.EXAMPLE
    .\IPConfig.ps1
.EXAMPLE
    .\IPConfig.ps1 -Preview
#>
[CmdletBinding()]
param(
    # Simulated adapters only: no elevation, network changes or saved settings.
    [switch]$Preview,
    # Worker mode, started by DaScript-IPConfig.exe.
    [switch]$Serve
)

$ErrorActionPreference = 'Stop'
# Release of this copy: tools/build.ps1 writes it into the packaged worker; empty when run from source.
$DaScriptVersion = ''

if (-not $Serve) {
    $exe = Join-Path $PSScriptRoot 'DaScript-IPConfig.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'DaScript-IPConfig.exe non trovato accanto a IPConfig.ps1: eseguire tools\build.ps1 oppure avviare bootstrap.ps1.' }
    if ($Preview) { & $exe preview } else { & $exe }
    if ($LASTEXITCODE -ne 0) { throw "DaScript IP Config terminato con codice $LASTEXITCODE." }
    return
}

# Worker. Anything written to the success stream would reach the UI: commands that can produce
# output are assigned to $null.
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$netsh = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
$tcpip = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Static DNS servers of the adapter: the NameServer value is empty when DNS come from DHCP.
function Get-StaticDns([string]$Guid) {
    $reg = Get-ItemProperty -LiteralPath (Join-Path $tcpip $Guid) -ErrorAction SilentlyContinue
    if ($reg -and $reg.PSObject.Properties['NameServer']) { $reg.NameServer -split '[,\s]+' | Where-Object { $_ } }
}

# Inbound RDP and SSH sessions over IPv4, by local address: changing that adapter can cut them.
function Get-RemoteSessions {
    $rdp = 3389
    $key = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -ErrorAction SilentlyContinue
    if ($key -and $key.PSObject.Properties['PortNumber']) { $rdp = [int]$key.PortNumber }
    $sessions = @{}
    # Same data as Get-NetTCPConnection, which takes about 40 times longer on every read.
    foreach ($c in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections()) {
        $port = $c.LocalEndPoint.Port
        if ([string]$c.State -ne 'Established' -or $c.LocalEndPoint.AddressFamily -ne 'InterNetwork' -or ($port -ne $rdp -and $port -ne 22)) { continue }
        $kind = if ($port -eq $rdp) { 'RDP' } else { 'SSH' }
        $sessions[$c.LocalEndPoint.Address.ToString()] += @("$kind $($c.RemoteEndPoint.Address)")
    }
    $sessions
}

function Get-Entry([hashtable]$Table, $Key) { if ($Table.ContainsKey($Key)) { $Table[$Key] } }

function Get-State {
    $ipv4 = @{}
    foreach ($i in @(Get-NetIPInterface -AddressFamily IPv4)) { $ipv4[[int]$i.InterfaceIndex] = $i }
    $addresses = @{}
    $owner = @{}
    foreach ($a in @(Get-NetIPAddress -AddressFamily IPv4)) {
        $owner[$a.IPAddress] = [int]$a.InterfaceIndex
        $addresses[[int]$a.InterfaceIndex] += @(@{ cidr = "$($a.IPAddress)/$($a.PrefixLength)"; origin = [string]$a.PrefixOrigin })
    }
    $gateways = @{}
    foreach ($r in @(Get-NetRoute -AddressFamily IPv4)) {
        if ($r.DestinationPrefix -eq '0.0.0.0/0' -and $r.NextHop -ne '0.0.0.0') { $gateways[[int]$r.InterfaceIndex] += @($r.NextHop) }
    }
    $dns = @{}
    foreach ($d in @(Get-DnsClientServerAddress -AddressFamily IPv4)) { $dns[[int]$d.InterfaceIndex] = @($d.ServerAddresses) }
    $leases = @{}
    foreach ($c in @(Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = TRUE')) { $leases[[int]$c.InterfaceIndex] = $c }
    $remote = @{}
    foreach ($s in (Get-RemoteSessions).GetEnumerator()) {
        if ($owner.ContainsKey($s.Key)) { $remote[$owner[$s.Key]] += $s.Value }
    }

    # Adapters whose hardware is gone (Not Present) cannot be configured: they count as absent.
    $adapters = @(foreach ($n in @(Get-NetAdapter | Where-Object { [string]$_.Status -ne 'Not Present' } | Sort-Object Name)) {
        $i = [int]$n.ifIndex
        $guid = [string]$n.InterfaceGuid
        # A disabled adapter has no IP interface: its DHCP setting is read from the registry.
        if ($ipv4.ContainsKey($i)) { $dhcp = [string]$ipv4[$i].Dhcp -eq 'Enabled' }
        else {
            $reg = Get-ItemProperty -LiteralPath (Join-Path $tcpip $guid) -ErrorAction SilentlyContinue
            $dhcp = [bool]($reg -and $reg.PSObject.Properties['EnableDHCP'] -and $reg.EnableDHCP -eq 1)
        }
        $own = @(Get-Entry $addresses $i)
        $lease = Get-Entry $leases $i
        $server = $null; $obtained = $null; $expires = $null
        if ($dhcp -and $lease -and @($own | Where-Object { $_.origin -eq 'Dhcp' }).Count -and $lease.DHCPServer -and $lease.DHCPServer -ne '255.255.255.255') {
            $server = $lease.DHCPServer
            if ($lease.DHCPLeaseObtained) { $obtained = $lease.DHCPLeaseObtained.ToUniversalTime().ToString('o') }
            if ($lease.DHCPLeaseExpires) { $expires = $lease.DHCPLeaseExpires.ToUniversalTime().ToString('o') }
        }
        [ordered]@{
            id            = $guid
            name          = $n.Name
            description   = $n.InterfaceDescription
            mac           = [string]$n.MacAddress
            speed         = [string]$n.LinkSpeed
            status        = [string]$n.Status
            virtual       = [bool]$n.Virtual
            # NDIS_PHYSICAL_MEDIUM: 1 wireless LAN, 9 native 802.11.
            wireless      = [int]$n.NdisPhysicalMedium -in 1, 9
            dhcp          = $dhcp
            addresses     = $own
            gateways      = @(Get-Entry $gateways $i | Select-Object -Unique)
            dnsAuto       = $dhcp -and @(Get-StaticDns $guid).Count -eq 0
            dns           = @(Get-Entry $dns $i)
            dhcpServer    = $server
            leaseObtained = $obtained
            leaseExpires  = $expires
            remote        = @(Get-Entry $remote $i)
        }
    })
    [ordered]@{ host = $env:COMPUTERNAME; elevated = Test-Admin; adapters = $adapters }
}

function Invoke-Netsh {
    $out = & $netsh @args 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw ('netsh: ' + ((($out -split '\r?\n') | Where-Object { $_.Trim() }) -join ' ')) }
}

# The adapter of the request, checked again before any change: same GUID, same MAC, administrator.
function Get-Target($Request) {
    if (-not (Test-Admin)) { throw 'servono privilegi di amministratore: nessuna modifica' }
    $n = @(Get-NetAdapter | Where-Object { [string]$_.InterfaceGuid -eq $Request.id })
    if ($n.Count -ne 1 -or [string]$n[0].Status -eq 'Not Present') { throw 'scheda non presente: nessuna modifica' }
    if ([string]$n[0].MacAddress -ne [string]$Request.mac) { throw "la scheda non corrisponde piu' (MAC $($n[0].MacAddress)): nessuna modifica" }
    $n[0]
}

# Applies IPv4 mode, address, gateway and DNS; a part already as requested is left untouched.
function Set-IPv4($Request) {
    $n = Get-Target $Request
    if ([string]$n.Status -eq 'Disabled') { throw 'scheda disabilitata: abilitarla prima. Nessuna modifica' }
    $i = [int]$n.ifIndex
    $dhcpOn = [string](Get-NetIPInterface -InterfaceIndex $i -AddressFamily IPv4).Dhcp -eq 'Enabled'
    $have = @(Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" })
    $gateways = @(Get-NetRoute -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.DestinationPrefix -eq '0.0.0.0/0' -and $_.NextHop -ne '0.0.0.0' } | ForEach-Object NextHop | Select-Object -Unique)
    $address = $false
    # netsh "set address" replaces the static addresses and default gateways of this interface only.
    if ($Request.dhcp) {
        if (-not $dhcpOn) { Invoke-Netsh interface ipv4 set address "name=$i" source=dhcp; $address = $true }
    } elseif ($dhcpOn -or $have.Count -ne 1 -or $have[0] -ne "$($Request.address)/$($Request.prefix)" -or ($gateways -join ',') -ne [string]$Request.gateway) {
        $gw = if ($Request.gateway) { $Request.gateway } else { 'none' }
        Invoke-Netsh interface ipv4 set address "name=$i" source=static "address=$($Request.address)" "mask=$($Request.mask)" "gateway=$gw"
        $address = $true
    }
    # With link up Windows checks a static address for duplicates (Tentative until done): a conflict leaves it unusable.
    if (-not $Request.dhcp -and [string]$n.Status -eq 'Up') {
        # Bounded wait: Windows does not report how long the IPv4 check lasts.
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        do {
            $state = [string](Get-NetIPAddress -InterfaceIndex $i -IPAddress $Request.address -ErrorAction SilentlyContinue).AddressState
            if ($state -ne 'Tentative') { break }
            Start-Sleep -Milliseconds 250
        } while ([DateTime]::UtcNow -lt $deadline)
        if ($state -eq 'Duplicate') { throw "indirizzo $($Request.address) applicato ma in conflitto con un altro dispositivo in rete (Duplicate): DNS non modificati" }
    }

    $static = @(Get-StaticDns $n.InterfaceGuid)
    $want = @($Request.dns | Where-Object { $_ })
    if ($Request.dnsAuto) { $same = $static.Count -eq 0 } else { $same = ($static -join ',') -eq ($want -join ',') }
    if ($same) { return }
    # Passing the current registration keeps it: netsh does not state what it sets when omitted.
    $client = Get-DnsClient -InterfaceIndex $i
    $register = if (-not $client.RegisterThisConnectionsAddress) { 'none' } elseif ($client.UseSuffixWhenRegistering) { 'both' } else { 'primary' }
    try {
        if ($Request.dnsAuto) { Invoke-Netsh interface ipv4 set dnsservers "name=$i" source=dhcp "register=$register" }
        elseif (-not $want.Count) { Invoke-Netsh interface ipv4 set dnsservers "name=$i" source=static address=none "register=$register" }
        else {
            Invoke-Netsh interface ipv4 set dnsservers "name=$i" source=static "address=$($want[0])" "register=$register" validate=no
            for ($k = 1; $k -lt $want.Count; $k++) { Invoke-Netsh interface ipv4 add dnsservers "name=$i" "address=$($want[$k])" "index=$($k + 1)" validate=no }
        }
    } catch {
        if ($address) { throw "indirizzo applicato, DNS non applicati: $($_.Exception.Message)" }
        throw
    }
}

function Invoke-Lease($Request, [string]$Method) {
    $n = Get-Target $Request
    $config = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter "InterfaceIndex = $([int]$n.ifIndex)"
    if (-not $config) { throw 'configurazione IP della scheda non disponibile' }
    $code = [int](Invoke-CimMethod -InputObject $config -MethodName $Method).ReturnValue
    # Documented results: 0 done, 1 done with restart required, any other value an error.
    if ($code -gt 1) {
        $text = @{ 82 = 'rinnovo del lease non riuscito'; 83 = 'rilascio del lease non riuscito'; 84 = 'IP non abilitato sulla scheda'; 91 = 'accesso negato'; 100 = 'DHCP non abilitato sulla scheda' }[$code]
        if (-not $text) { $text = 'errore' }
        throw "$text (Win32_NetworkAdapterConfiguration.$Method, codice $code)"
    }
}

$utf8 = [Text.UTF8Encoding]::new($false)
$in = [IO.StreamReader]::new([Console]::OpenStandardInput(), $utf8)
$out = [IO.StreamWriter]::new([Console]::OpenStandardOutput(), $utf8)
$out.AutoFlush = $true
while ($null -ne ($line = $in.ReadLine())) {
    $answer = [ordered]@{ ok = $true }
    try {
        $request = ConvertFrom-Json $line
        switch ($request.op) {
            'read' { $answer.state = Get-State }
            'apply' { $null = Set-IPv4 $request }
            'release' { $null = Invoke-Lease $request 'ReleaseDHCPLease' }
            'renew' { $null = Invoke-Lease $request 'RenewDHCPLease' }
            'enable' { $null = Get-Target $request | Enable-NetAdapter -Confirm:$false }
            'disable' { $null = Get-Target $request | Disable-NetAdapter -Confirm:$false }
            default { throw "richiesta sconosciuta: $($request.op)" }
        }
    } catch { $answer = [ordered]@{ ok = $false; error = $_.Exception.Message } }
    $out.WriteLine((ConvertTo-Json $answer -Compress -Depth 6))
}
