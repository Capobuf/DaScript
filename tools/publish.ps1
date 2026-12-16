#Requires -Version 5.1
<#
.SYNOPSIS
    Publishes dist\*.zip as GitHub release v<Version> and then deletes the older automatic releases.
.DESCRIPTION
    Called by .github/workflows/release.yml after tools\build.ps1 -Version; needs gh and GH_TOKEN.
    Automatic releases are the ones tagged v0.0.N: other releases and every git tag are kept.
    - A newer automatic release already exists (re-run of an old build): nothing is published.
    - The release already exists (re-run): it is not created again, only checked and cleaned up.
    - A draft left by a failed attempt is replaced.
    gh uploads the assets to a draft and publishes it only when all of them are there; older
    releases are deleted only once the new one is verified as the latest with all its packages.
#>
param(
    [Parameter(Mandatory)][ValidatePattern('^0\.0\.\d+$')][string]$Version,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Commit,
    [Parameter(Mandatory)][string]$Repository
)

$ErrorActionPreference = 'Stop'
$tag = "v$Version"
$number = [int]$Version.Split('.')[2]
$packages = @(Get-ChildItem -Path (Join-Path $PSScriptRoot '..\dist\*.zip') | Sort-Object Name)
# build.ps1 -Version ends with an error unless every package of every script is there.
if (-not $packages) { throw 'Nessun pacchetto in dist\: eseguire prima tools\build.ps1 -Version.' }

function Invoke-Gh {
    # Only the exit code decides: Windows PowerShell 5.1 may turn the stderr of gh into errors.
    $ErrorActionPreference = 'Continue'
    $out = & gh @args
    if ($LASTEXITCODE -ne 0) { throw "gh $($args -join ' ') non riuscito." }
    return $out
}

function Get-AutomaticReleases {
    $all = (Invoke-Gh release list --repo $Repository --limit 1000 --json 'tagName,isDraft') -join "`n" | ConvertFrom-Json
    foreach ($r in @($all)) {
        if ($r.tagName -match '^v0\.0\.(\d+)$') { [pscustomobject]@{ Tag = $r.tagName; Number = [int]$Matches[1]; Draft = [bool]$r.isDraft } }
    }
}

$releases = @(Get-AutomaticReleases)
$newer = @($releases | Where-Object { -not $_.Draft -and $_.Number -gt $number })
if ($newer) { throw "Esiste gia' la release piu' recente $($newer[0].Tag): $tag non viene pubblicata." }

$current = $releases | Where-Object Tag -eq $tag
if ($current -and $current.Draft) {
    Invoke-Gh release delete $tag --repo $Repository --yes | Out-Null
    $current = $null
}
if (-not $current) {
    Invoke-Gh release create $tag @($packages.FullName) --repo $Repository --target $Commit --latest `
        --title "DaScript $tag" --notes "Build automatica del commit $Commit." | Out-Null
}

# Verified before anything is deleted: all packages attached and served as the latest release.
$release = (Invoke-Gh release view $tag --repo $Repository --json 'isDraft,isPrerelease,assets') -join "`n" | ConvertFrom-Json
$attached = @($release.assets | Where-Object { $_.size -gt 0 } | ForEach-Object name | Sort-Object)
if ($release.isDraft -or $release.isPrerelease -or ($attached -join '|') -ne (@($packages.Name) -join '|')) {
    throw "Release $tag incompleta: allegati $($attached -join ', ')."
}
$latest = Invoke-Gh api "repos/$Repository/releases/latest" --jq .tag_name
if ($latest -ne $tag) { throw "La release piu' recente risulta $latest, non $tag." }
Write-Host "Pubblicata $tag con $($attached.Count) pacchetti."

foreach ($old in @(Get-AutomaticReleases | Where-Object Number -lt $number)) {
    # Without --cleanup-tag the git tag stays, to find the sources of every build.
    Invoke-Gh release delete $old.Tag --repo $Repository --yes | Out-Null
    Write-Host "Eliminata la release precedente $($old.Tag) (tag conservato)."
}
