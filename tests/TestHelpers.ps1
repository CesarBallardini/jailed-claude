# Shared helpers for jail.Tests.ps1. Dot-source this file in a BeforeAll block.
# $env:JAIL_UNDER_TEST names the built script to test (Invoke-Tests.ps1 sets it).

Set-StrictMode -Version Latest

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:JailPath = $env:JAIL_UNDER_TEST
if (-not $script:JailPath) { $script:JailPath = Join-Path $script:RepoRoot 'dist/jail.ps1' }
if (-not (Test-Path -LiteralPath $script:JailPath)) {
    throw "No built script at $($script:JailPath); run tests/Invoke-Tests.ps1, which builds it first."
}
$script:IsWindowsHost = ($env:OS -eq 'Windows_NT')
$script:PowerShellExe = (Get-Process -Id $PID).Path
$script:GeneratedNames = @(
    '.gitattributes', 'Dockerfile', 'allowed-domains.txt', 'devcontainer.json',
    'init-firewall.sh', 'verify-jail.sh', 'jail.config.json'
)
$script:JailFileNames = $script:GeneratedNames + @('jail.ps1')

function Get-QuotedArgument {
    # Quotes one argument for a Windows-style command line (the CommandLineToArgvW rules).
    param([string] $Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $quoted = $Value -replace '(\\*)"', '$1$1\"'
    $quoted = $quoted -replace '(\\+)$', '$1$1'
    return '"' + $quoted + '"'
}

function Invoke-Jail {
    # Runs a jail.ps1 in a child PowerShell (the same edition as the tests) and returns its
    # exit code and output. Standard error is kept apart, and also included in All.
    param(
        [string[]] $Arguments = @(),
        [string] $Script = $script:JailPath,
        [string] $WorkingDirectory = (Get-Location).ProviderPath
    )
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $script:PowerShellExe
    $all = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $Arguments
    $startInfo.Arguments = (@($all | ForEach-Object { Get-QuotedArgument -Value $_ }) -join ' ')
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($startInfo)
    $outputTask = $process.StandardOutput.ReadToEndAsync()
    $errorTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    # A process left behind by the script could hold these pipes open after it exits; fail
    # clearly instead of waiting for ever.
    if (-not [Threading.Tasks.Task]::WaitAll(@($outputTask, $errorTask), 30000)) {
        throw "jail.ps1 $($Arguments -join ' ') exited, but its output pipes were still open 30 s " +
            'later: a process it started is still holding them.'
    }
    $output = $outputTask.Result
    $errorText = $errorTask.Result
    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Output   = $output
        Error    = $errorText
        All      = $output + $errorText
    }
}

function New-TestProject {
    # A fresh, empty project folder under Pester's TestDrive; with -Git it gets a .git folder.
    param([switch] $Git, [string] $Name = ('p' + [guid]::NewGuid().ToString('N').Substring(0, 8)))
    $path = Join-Path $TestDrive $Name
    [void][IO.Directory]::CreateDirectory($path)
    if ($Git) { [void][IO.Directory]::CreateDirectory((Join-Path $path '.git')) }
    return (Resolve-Path -LiteralPath $path).ProviderPath
}

function New-InitializedProject {
    # A project on which init has already succeeded.
    param([switch] $Git, [string[]] $InitArguments = @())
    $project = New-TestProject -Git:$Git
    $result = Invoke-Jail -Arguments (@('init', '-Project', $project) + $InitArguments)
    if ($result.ExitCode -ne 0) { throw "init failed in the test setup: $($result.All)" }
    return $project
}

function Get-JailFile {
    param([string] $Project, [string] $Name)
    return (Join-Path (Join-Path $Project '.devcontainer') $Name)
}

function Get-FileText {
    param([string] $Path)
    return [IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false)))
}

function Set-FileText {
    # Writes exactly $Text (no BOM, no newline translation).
    param([string] $Path, [string] $Text)
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-CarriageReturnCount {
    param([string] $Path)
    return @([IO.File]::ReadAllBytes($Path) | Where-Object { $_ -eq 13 }).Count
}

function Get-JailFolderSnapshot {
    # Name -> SHA-256 of every file in a project's .devcontainer.
    param([string] $Project)
    $snapshot = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $Project '.devcontainer') -Force -File)) {
        $snapshot[$file.Name] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    return $snapshot
}

function Copy-JailWithVersion {
    # A copy of the script under test that claims another version (so its bytes differ).
    param([string] $Destination, [string] $Version)
    $text = Get-FileText -Path $script:JailPath
    $pattern = "(?m)^\`$script:JailVersion = '[^']+'$"
    if ([regex]::Matches($text, $pattern).Count -ne 1) { throw 'The version line was not found exactly once.' }
    $text = [regex]::Replace($text, $pattern, "`$script:JailVersion = '$Version'")
    Set-FileText -Path $Destination -Text $text
    return $Destination
}
