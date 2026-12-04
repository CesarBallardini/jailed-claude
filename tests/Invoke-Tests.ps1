<#
.SYNOPSIS
Builds dist/jail.ps1, then runs the Pester tests, PSScriptAnalyzer and ShellCheck on it.

.DESCRIPTION
Run it from Windows PowerShell 5.1 and from PowerShell 7: the tests run in the edition that
runs this script. Run tests/Install-TestTools.ps1 (with pwsh) once first. ShellCheck runs
from "shellcheck" on PATH, or else in a pinned container when Docker is available; it is
skipped with a warning otherwise, or with -SkipShellCheck.
Exits 0 when everything passes, 1 otherwise.
#>
[CmdletBinding()]
param(
    [string] $Version = '0.0.0-test',
    [switch] $SkipShellCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$pesterVersion = '5.9.1'
$analyzerVersion = '1.25.0'
$shellCheckImage = 'koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d'
$failures = New-Object System.Collections.Generic.List[string]

$toolsPath = Join-Path $root '.tools/Modules'
if (-not (Test-Path -LiteralPath (Join-Path $toolsPath "Pester/$pesterVersion"))) {
    throw 'Test tools are missing; run "pwsh tests/Install-TestTools.ps1" first.'
}
$separator = [IO.Path]::PathSeparator
$env:PSModulePath = "$toolsPath$separator$env:PSModulePath"
Import-Module Pester -RequiredVersion $pesterVersion -Force
Import-Module PSScriptAnalyzer -RequiredVersion $analyzerVersion -Force

Write-Host "== Build ($($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion))"
$distPath = Join-Path $root 'dist'
& (Join-Path $root 'build/build.ps1') -Version $Version -OutputDirectory $distPath
$env:JAIL_UNDER_TEST = Join-Path $distPath 'jail.ps1'

Write-Host '== Pester'
$configuration = New-PesterConfiguration
$configuration.Run.Path = Join-Path $PSScriptRoot 'jail.Tests.ps1'
$configuration.Run.PassThru = $true
$configuration.Output.Verbosity = 'Normal'
$result = Invoke-Pester -Configuration $configuration
if ($result.FailedCount -gt 0 -or $result.Result -ne 'Passed') {
    $failures.Add("Pester: $($result.FailedCount) failed")
}

Write-Host '== PSScriptAnalyzer'
$settings = Join-Path $PSScriptRoot 'PSScriptAnalyzerSettings.psd1'
$targets = @(
    (Join-Path $root 'src/jail.ps1'), (Join-Path $root 'build/build.ps1'), $env:JAIL_UNDER_TEST
) + @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' | ForEach-Object { $_.FullName })
$findings = @($targets | ForEach-Object { Invoke-ScriptAnalyzer -Path $_ -Settings $settings })
foreach ($finding in $findings) {
    Write-Host ("{0}:{1}: {2} {3}" -f $finding.ScriptName, $finding.Line, $finding.RuleName, $finding.Message)
}
if ($findings.Count -gt 0) { $failures.Add("PSScriptAnalyzer: $($findings.Count) finding(s)") }
else { Write-Host 'no findings' }

Write-Host '== ShellCheck'
$templates = Join-Path $root 'src/template/.devcontainer'
$scripts = @('init-firewall.sh', 'verify-jail.sh')
$shellCheck = Get-Command -Name 'shellcheck' -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1
$docker = Get-Command -Name 'docker' -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1
if ($SkipShellCheck) {
    Write-Host 'skipped (-SkipShellCheck)'
} elseif ($shellCheck) {
    & $shellCheck.Source --severity=style @($scripts | ForEach-Object { Join-Path $templates $_ })
    if ($LASTEXITCODE -ne 0) { $failures.Add('ShellCheck') } else { Write-Host 'no findings' }
} elseif ($docker) {
    & $docker.Source run --rm --network none -v "${templates}:/mnt:ro" $shellCheckImage `
        --severity=style @($scripts | ForEach-Object { "/mnt/$_" })
    if ($LASTEXITCODE -ne 0) { $failures.Add('ShellCheck') } else { Write-Host 'no findings' }
} else {
    Write-Warning 'ShellCheck skipped: neither shellcheck nor docker is available.'
}

Write-Host ''
if ($failures.Count -gt 0) {
    Write-Host "FAILED: $($failures -join '; ')"
    exit 1
}
Write-Host 'All tests passed.'
exit 0
