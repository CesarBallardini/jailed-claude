<#
.SYNOPSIS
Saves the pinned test modules into .tools/Modules (git-ignored). Installs nothing globally.

.DESCRIPTION
Needs PowerShell 7.4 or newer (for Save-PSResource). The saved modules work from Windows
PowerShell 5.1 too. Does nothing when the pinned versions are already there.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$pinned = [ordered]@{
    'Pester'           = '5.9.1'
    'PSScriptAnalyzer' = '1.25.0'
}
$modulesPath = Join-Path (Split-Path -Parent $PSScriptRoot) '.tools/Modules'

if (-not (Get-Command -Name Save-PSResource -ErrorAction SilentlyContinue)) {
    throw 'Save-PSResource is missing; run this script with PowerShell 7.4 or newer (pwsh).'
}
[void][IO.Directory]::CreateDirectory($modulesPath)

foreach ($name in $pinned.Keys) {
    $version = $pinned[$name]
    $target = Join-Path (Join-Path $modulesPath $name) $version
    if (Test-Path -LiteralPath (Join-Path $target "$name.psd1")) {
        Write-Host "present  $name $version"
        continue
    }
    Write-Host "saving   $name $version"
    Save-PSResource -Name $name -Version $version -Repository PSGallery -Path $modulesPath `
        -TrustRepository -SkipDependencyCheck
}
