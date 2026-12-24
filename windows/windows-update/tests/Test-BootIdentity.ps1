#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$tokens = $null
$errors = $null
$source = Join-Path $PSScriptRoot '..\WindowsUpdate.ps1'
$ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($name in @('Open-BootHive', 'Get-BootId', 'Test-BootChanged')) {
    $node = $ast.Find({ param($n)
        $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name
    }, $false)
    if ($null -eq $node) { throw "Missing function: $name" }
    . ([scriptblock]::Create($node.Extent.Text))
}
$script:checks = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
    $script:checks++
}
function Assert-Throws {
    param([scriptblock]$Operation)
    try { & $Operation | Out-Null } catch { $script:checks++; return }
    throw 'Expected invalid or unavailable boot evidence to be rejected.'
}

# The real functions on a volatile key of this test under HKCU, removed at the end: HKLM is not touched.
$script:BootHive = [Microsoft.Win32.RegistryHive]::CurrentUser
$script:BootKey = 'Software\DaScript-tests-' + [Guid]::NewGuid().ToString('N')
try {
    $first = Get-BootId
    Assert-True ($first -match '^boot:[0-9a-f]{32}$') 'Boot identity is missing.'
    Assert-True (-not (Test-BootChanged $first (Get-BootId))) 'The same boot was treated as a restart.'
    # Windows drops a volatile key at a full shutdown: without it the boot is a new one.
    $hive = Open-BootHive
    try { $hive.DeleteSubKey($script:BootKey) } finally { $hive.Dispose() }
    $second = Get-BootId
    Assert-True (Test-BootChanged $first $second) 'A new boot was not detected.'
    # An unusable value is replaced, never returned.
    $hive = Open-BootHive
    try {
        $key = $hive.OpenSubKey($script:BootKey, $true)
        try { $key.SetValue('Id', 'not an id') } finally { $key.Dispose() }
    } finally { $hive.Dispose() }
    $third = Get-BootId
    Assert-True ($third -match '^boot:[0-9a-f]{32}$' -and $third -ne $second) 'An invalid stored identity was accepted.'
    foreach ($value in @('', 'legacy-ticks', 'cimboot:100', 'boot:', 'boot:XYZ', ('boot:' + ('a' * 31)), ('boot:' + ('a' * 33)))) {
        Assert-Throws { Test-BootChanged $value $first }
        Assert-Throws { Test-BootChanged $first $value }
    }
} finally {
    $hive = Open-BootHive
    try { $hive.DeleteSubKey($script:BootKey, $false) } finally { $hive.Dispose() }
}
Write-Output ("PASS: $script:checks boot identity checks (volatile key of this test under HKCU, removed). No system changes.")
