<#
.SYNOPSIS
End-to-end test on a Windows machine with Docker Desktop and VS Code: builds jail.ps1 and
runs it like a user would, in two throwaway projects.

.DESCRIPTION
Project A has a git repository; jail.ps1 is copied into it as if downloaded, and init moves
it. Project B has no git, an extra read-only folder and an extra host. For each: init,
check, test (the real image, firewall and verify-jail.sh). Then tampering must make check
and test fail, init must repair it, and the two projects must have separate Claude
volumes. Finally it removes the containers, images and volumes it created, and only those
(-Keep leaves them for inspection).

-CleanupOnly removes what any earlier run left behind (an interrupted run, or -Keep):
containers whose project folder is under %TEMP%\jail-e2e-*, their images and volumes, and
those folders. It runs no test.

Takes several minutes; the first image build takes longest. The log goes to tests/out/.
Exits 0 when every check passes, 1 otherwise.
#>
[CmdletBinding()]
param([switch] $Keep, [switch] $CleanupOnly)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:OS -ne 'Windows_NT') { throw 'This end-to-end test needs Windows with Docker Desktop.' }

$root = Split-Path -Parent $PSScriptRoot
$runName = 'jail-e2e-' + (Get-Date).ToString('yyyyMMdd-HHmmss')
$outDirectory = Join-Path $root 'tests/out'
[void][IO.Directory]::CreateDirectory($outDirectory)
Start-Transcript -LiteralPath (Join-Path $outDirectory "$runName.log") | Out-Null

$script:Failures = New-Object System.Collections.Generic.List[string]

function Write-Step {
    param([string] $Message)
    Write-Host ''
    Write-Host "== $Message"
}

function Assert-That {
    param([bool] $Condition, [string] $Description, [string] $Detail = '')
    if ($Condition) {
        Write-Host "PASS  $Description"
    } else {
        Write-Host "FAIL  $Description"
        if ($Detail) { Write-Host ($Detail.TrimEnd() -replace '(?m)^', '      ') }
        $script:Failures.Add($Description)
    }
}

function Invoke-Docker {
    # Runs docker and returns its standard output lines; standard error is shown.
    param([string[]] $Arguments)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & docker @Arguments } finally { $ErrorActionPreference = $saved }
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($output | ForEach-Object { "$_" }) }
}

function Invoke-Git {
    param([string] $Directory, [string[]] $Arguments)
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & git -C $Directory @Arguments 2>&1 | Out-Null } finally { $ErrorActionPreference = $saved }
    if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') failed in $Directory" }
}

function Get-DevContainer {
    # Containers the Dev Containers CLI created whose project folder matches a wildcard
    # pattern. Its label may spell the drive letter in lower case (c:\...), so the match
    # ignores case.
    # Docker templates here use no double quotes: Windows PowerShell 5.1 strips them from
    # arguments to programs. JSON output is parsed instead.
    param([string] $FolderPattern)
    $ids = @((Invoke-Docker -Arguments @('ps', '-a', '-q', '--filter', 'label=devcontainer.local_folder')).Output |
            Where-Object { $_ })
    return @(foreach ($id in $ids) {
            $labels = ((Invoke-Docker -Arguments @('inspect', '--format', '{{json .Config.Labels}}', $id)).Output -join '') |
                ConvertFrom-Json
            if ([string]$labels.'devcontainer.local_folder' -ilike $FolderPattern) { $id }
        })
}

function Get-JailContainer {
    param([string] $Project)
    return @(Get-DevContainer -FolderPattern ([WildcardPattern]::Escape($Project)))
}

function Get-ContainerVolumes {
    param([string] $ContainerId)
    $mounts = ((Invoke-Docker -Arguments @('inspect', '--format', '{{json .Mounts}}', $ContainerId)).Output -join '') |
        ConvertFrom-Json
    return @(@($mounts) | Where-Object { $_.Type -eq 'volume' } | ForEach-Object { [string]$_.Name })
}

function Remove-JailResources {
    # Removes containers, with their images and their volumes.
    param([string[]] $ContainerIds)
    foreach ($id in @($ContainerIds | Where-Object { $_ })) {
        $volumes = Get-ContainerVolumes -ContainerId $id
        $image = ((Invoke-Docker -Arguments @('inspect', '-f', '{{.Config.Image}}', $id)).Output | Select-Object -First 1)
        [void](Invoke-Docker -Arguments @('rm', '-f', $id))
        foreach ($volume in $volumes) { [void](Invoke-Docker -Arguments @('volume', 'rm', $volume)) }
        if ($image -match '^vsc-') {
            # The CLI builds vsc-<folder>-<hash> and derives vsc-<folder>-<hash>-uid from it.
            $base = $image -replace '-uid$', ''
            foreach ($reference in @($image, $base) | Select-Object -Unique) {
                [void](Invoke-Docker -Arguments @('image', 'rm', $reference))
            }
        }
        Write-Host "removed    container $id, its image and volumes ($($volumes -join ', '))"
    }
}

$tempRoot = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).ProviderPath.TrimEnd('\')
if ($CleanupOnly) {
    Write-Step 'Removing what earlier runs left behind'
    Remove-JailResources -ContainerIds (Get-DevContainer -FolderPattern "$([WildcardPattern]::Escape($tempRoot))\jail-e2e-*")
    foreach ($folder in @(Get-ChildItem -LiteralPath $tempRoot -Directory -Filter 'jail-e2e-*')) {
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
        Write-Host "removed    $($folder.FullName)"
    }
    Stop-Transcript | Out-Null
    exit 0
}

$projects = @()
try {
    Write-Host "== Build"
    & (Join-Path $root 'build/build.ps1') -Version '0.0.0-local' -OutputDirectory (Join-Path $root 'dist')
    $env:JAIL_UNDER_TEST = Join-Path $root 'dist/jail.ps1'
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')

    if ((Invoke-Docker -Arguments @('info', '--format', '{{.ServerVersion}}')).ExitCode -ne 0) {
        throw 'Docker is not running.'
    }

    $work = Join-Path $tempRoot $runName
    [void][IO.Directory]::CreateDirectory($work)
    # The same spelling jail.ps1 resolves to, so the container labels match it.
    $work = (Resolve-Path -LiteralPath $work).ProviderPath
    $projectA = Join-Path $work 'project-a'
    $projectB = Join-Path $work 'project-b'
    $extraFolder = Join-Path $work 'extra folder'
    foreach ($folder in $projectA, $projectB, $extraFolder) { [void][IO.Directory]::CreateDirectory($folder) }
    $projects = @($projectA, $projectB)
    Set-FileText -Path (Join-Path $extraFolder 'fixture.txt') -Text "fixture`n"
    Invoke-Git -Directory $projectA -Arguments @('init', '-q')
    Set-FileText -Path (Join-Path $projectA 'README.md') -Text "project a`n"

    Write-Step "Project A: downloaded into the project, then init"
    Copy-Item -LiteralPath $env:JAIL_UNDER_TEST -Destination (Join-Path $projectA 'jail.ps1')
    Copy-Item -LiteralPath (Join-Path $root 'dist/jail.ps1.sha256') -Destination (Join-Path $projectA 'jail.ps1.sha256')
    $result = Invoke-Jail -Script (Join-Path $projectA 'jail.ps1') -Arguments @('init') -WorkingDirectory $projectA
    Assert-That -Condition ($result.ExitCode -eq 0) -Description 'A: init succeeds' -Detail $result.All
    Assert-That -Condition (-not (Test-Path -LiteralPath (Join-Path $projectA 'jail.ps1'))) -Description 'A: the downloaded copy is removed'
    $jailA = Join-Path $projectA '.devcontainer/jail.ps1'
    Assert-That -Condition (Test-Path -LiteralPath $jailA) -Description 'A: jail.ps1 is in .devcontainer'

    Write-Step "Project B: extra folder and host"
    $result = Invoke-Jail -Arguments @('init', '-Project', $projectB, '-Mount', $extraFolder, '-AllowDomain', 'proxy.golang.org')
    Assert-That -Condition ($result.ExitCode -eq 0) -Description 'B: init with -Mount and -AllowDomain succeeds' -Detail $result.All
    $jailB = Join-Path $projectB '.devcontainer/jail.ps1'

    foreach ($pair in @(@('A', $jailA), @('B', $jailB))) {
        $label, $jail = $pair
        Write-Step "Project ${label}: check and test"
        $result = Invoke-Jail -Script $jail -Arguments @('check')
        Assert-That -Condition ($result.ExitCode -eq 0) -Description "${label}: check passes" -Detail $result.All
        $result = Invoke-Jail -Script $jail -Arguments @('test')
        Write-Host ($result.Output -split "`r?`n" | Where-Object { $_ -match '^(PASS|FAIL|INFO)  ' } | Out-String)
        Assert-That -Condition ($result.ExitCode -eq 0) -Description "${label}: test passes (image, firewall, verify-jail.sh)" -Detail $result.All
    }

    Write-Step 'Inside project B'
    $containerB = @(Get-JailContainer -Project $projectB)[0]
    $probe = Invoke-Docker -Arguments @('exec', $containerB, 'cat', '/mnt/extra/extra-folder/fixture.txt')
    Assert-That -Condition ($probe.ExitCode -eq 0 -and ($probe.Output -join '') -eq 'fixture') -Description 'B: the extra folder is visible'
    $probe = Invoke-Docker -Arguments @('exec', $containerB, 'touch', '/mnt/extra/extra-folder/x')
    Assert-That -Condition ($probe.ExitCode -ne 0) -Description 'B: the extra folder is read-only'
    $probe = Invoke-Docker -Arguments @('exec', $containerB, 'curl', '-sS', '-m', '8', '-o', '/dev/null', 'https://proxy.golang.org')
    Assert-That -Condition ($probe.ExitCode -eq 0) -Description 'B: the extra host is reachable'

    Write-Step 'Separate Claude logins'
    $containerA = @(Get-JailContainer -Project $projectA)[0]
    $configA = @(Get-ContainerVolumes -ContainerId $containerA | Where-Object { $_ -like 'claude-config-*' })
    $configB = @(Get-ContainerVolumes -ContainerId $containerB | Where-Object { $_ -like 'claude-config-*' })
    Assert-That -Condition ($configA.Count -eq 1 -and $configB.Count -eq 1 -and $configA[0] -ne $configB[0]) `
        -Description "each project has its own Claude volume ($($configA -join ',') / $($configB -join ','))"

    Write-Step 'Tampering with project A'
    Add-Content -LiteralPath (Join-Path $projectA '.devcontainer/allowed-domains.txt') -Value 'evil.example'
    $result = Invoke-Jail -Script $jailA -Arguments @('check')
    Assert-That -Condition ($result.ExitCode -eq 1) -Description 'A: check fails after tampering' -Detail $result.All
    $result = Invoke-Jail -Script $jailA -Arguments @('test')
    Assert-That -Condition ($result.ExitCode -eq 1 -and $result.Error -match 'check failed') -Description 'A: test refuses to run after tampering' -Detail $result.All
    $result = Invoke-Jail -Script $jailA -Arguments @('init')
    Assert-That -Condition ($result.ExitCode -eq 0) -Description 'A: init repairs it' -Detail $result.All
    $result = Invoke-Jail -Script $jailA -Arguments @('check')
    Assert-That -Condition ($result.ExitCode -eq 0) -Description 'A: check passes again' -Detail $result.All
} catch {
    $script:Failures.Add("error: $($_.Exception.Message)")
    Write-Host "ERROR $($_.Exception.Message)"
} finally {
    if ($Keep) {
        Write-Host "Kept for inspection: $($projects -join ', ')"
    } else {
        Write-Step 'Cleaning up'
        foreach ($project in $projects) { Remove-JailResources -ContainerIds (Get-JailContainer -Project $project) }
        if ($projects.Count -gt 0) {
            Remove-Item -LiteralPath (Split-Path -Parent $projects[0]) -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host ''
    if ($script:Failures.Count -gt 0) {
        Write-Host "local test: $($script:Failures.Count) failure(s): $($script:Failures -join '; ')"
    } else {
        Write-Host 'local test: everything passed.'
    }
    Stop-Transcript | Out-Null
}
if ($script:Failures.Count -gt 0) { exit 1 }
exit 0
