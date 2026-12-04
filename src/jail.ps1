<#
.SYNOPSIS
Puts Claude Code and VS Code in a jail that sees only this project and allow-listed hosts.

.DESCRIPTION
Run "jail.ps1 help" for step-by-step instructions, or "jail.ps1 help <command>" for one
command. Commands: help, setup-host, init, check, test.

.LINK
https://github.com/CesarBallardini/jailed-claude
#>
# The functions below read these parameters through the script scope.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
    Justification = 'Read by Invoke-Main through the script scope.')]
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Position = 0)]
    [string] $Command,

    [Parameter(Position = 1)]
    [string] $Topic,

    [string] $Project,

    # One value per call: "powershell -File" passes arguments as plain strings, so a list
    # cannot be given. init adds to the existing configuration; run it once per value.
    [string] $Mount,

    [string] $AllowDomain,

    [switch] $Force,

    [switch] $DisableSshAgent,

    [switch] $Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:JailVersion = '0.0.0-dev'
$script:RepoUrl = 'https://github.com/CesarBallardini/jailed-claude'
$script:SelfPath = $PSCommandPath
$script:DryRun = [bool]$WhatIfPreference
# Invoke-Change alone honours -WhatIf. Left on, it would also stop read-only cmdlets that
# support ShouldProcess (Get-FileHash in Windows PowerShell 5.1) from returning anything.
$WhatIfPreference = $false
$script:OnWindows = ($env:OS -eq 'Windows_NT')
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:TemplateNames = @(
    '.gitattributes', 'Dockerfile', 'allowed-domains.txt', 'devcontainer.json',
    'init-firewall.sh', 'verify-jail.sh'
)
$script:DomainPattern = '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'
$script:MountTargetPattern = '^/mnt/extra/[a-z0-9][a-z0-9._-]*$'
$script:VSCodeSettings = [ordered]@{
    'dev.containers.copyGitConfig'                    = 'false'
    'dev.containers.gitCredentialHelperConfigLocation' = '"none"'
    'dev.containers.dockerCredentialHelper'           = 'false'
    'dev.containers.githubCLILoginWithToken'          = 'false'
    'dev.containers.forwardWSLServices'               = 'false'
    'remote.downloadExtensionsLocally'                = 'true'
}

#region embedded-templates (build/build.ps1 replaces this region)
$script:EmbeddedTemplates = $null
#endregion embedded-templates

# ---------------------------------------------------------------------------------------
# Output and small helpers
# ---------------------------------------------------------------------------------------

function Write-Info {
    param([string] $Message = '')
    Write-Host $Message
}

function Write-Step {
    param([string] $Message)
    Write-Host ''
    Write-Host "== $Message"
}

function Write-Warn {
    param([string] $Message)
    Write-Host "WARNING: $Message"
}

function Invoke-Change {
    # Runs $Action unless -WhatIf was given; always says what it does.
    param([string] $Description, [scriptblock] $Action)
    if ($script:DryRun) {
        Write-Info "What if: $Description"
        return
    }
    Write-Info $Description
    & $Action
}

function Read-TextFile {
    param([string] $Path)
    return [IO.File]::ReadAllText($Path, $script:Utf8NoBom)
}

function Write-LfFile {
    # The only way this script writes a text file: LF line endings, UTF-8 without BOM.
    param([string] $Path, [string] $Content)
    if ($Content.Contains("`r")) {
        throw "Refusing to write a carriage return into $Path"
    }
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        [void][IO.Directory]::CreateDirectory($directory)
    }
    [IO.File]::WriteAllText($Path, $Content, $script:Utf8NoBom)
}

function Test-FileExists {
    param([string] $Path)
    return [bool](Test-Path -LiteralPath $Path -PathType Leaf)
}

function Get-FileProductVersion {
    param([string] $Path)
    return [string](Get-Item -LiteralPath $Path).VersionInfo.ProductVersion
}

function Get-ScriptVersionFromText {
    param([string] $Text)
    if ($Text -match "(?m)^\`$script:JailVersion = '([^']+)'$") {
        return $Matches[1]
    }
    return 'unknown'
}

function Invoke-Native {
    # Runs a program and captures its standard output. Standard error is discarded when
    # -Quiet, shown otherwise. Windows PowerShell 5.1 turns redirected standard error into
    # terminating errors under 'Stop', so the preference is relaxed around the call.
    param([string] $FilePath, [string[]] $Arguments = @(), [switch] $Quiet)
    $savedPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Quiet) {
            $output = & $FilePath @Arguments 2>$null
        } else {
            $output = & $FilePath @Arguments
        }
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $savedPreference
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = @($output | ForEach-Object { "$_" })
    }
}

function ConvertTo-CommandLineArgument {
    # Quotes one argument for a Windows command line (the CommandLineToArgvW rules).
    param([string] $Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') {
        return $Value
    }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') {
            $backslashes++
            continue
        }
        if ($character -eq '"') {
            [void]$builder.Append('\', 2 * $backslashes + 1)
        } elseif ($backslashes -gt 0) {
            [void]$builder.Append('\', $backslashes)
        }
        $backslashes = 0
        [void]$builder.Append($character)
    }
    [void]$builder.Append('\', 2 * $backslashes)
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-DesktopUser {
    # The account signed in to this Windows session's desktop, as DOMAIN\user: the owner of
    # the session's explorer.exe. $null when there is none (SSH, a service, CI).
    $sessionId = (Get-Process -Id $PID).SessionId
    $explorer = Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue `
        -Filter "Name = 'explorer.exe' AND SessionId = $sessionId" | Select-Object -First 1
    if (-not $explorer) { return $null }
    $owner = Invoke-CimMethod -InputObject $explorer -MethodName 'GetOwner' -ErrorAction SilentlyContinue
    if (-not $owner -or $owner.ReturnValue -ne 0 -or -not $owner.User) { return $null }
    return "$($owner.Domain)\$($owner.User)"
}

function Get-AccountMismatchWarning {
    # The warning setup-host gives when it runs as another account than the one signed in to
    # the desktop (UAC asked for another administrator's password): what it writes per user
    # would then go to that other profile. $null when they match or the desktop user is
    # unknown.
    param([string] $CurrentUser, [string] $DesktopUser)
    if (-not $DesktopUser -or -not $CurrentUser -or $CurrentUser -ieq $DesktopUser) { return $null }
    return ("setup-host is running as $CurrentUser, but $DesktopUser is signed in to this " +
        "desktop. The VS Code settings, the Dev Containers extension and a VS Code installed " +
        "for one user go to ${CurrentUser}'s profile, so they will not apply when $DesktopUser " +
        'uses VS Code. Run setup-host from a normal PowerShell as ' + $DesktopUser +
        '; use an administrator PowerShell only for -DisableSshAgent.')
}

function Get-ScriptReference {
    # How the user should type this script's path in the help text.
    if ((Split-Path -Leaf (Split-Path -Parent $script:SelfPath)) -eq '.devcontainer') {
        return '.devcontainer\jail.ps1'
    }
    return '.\jail.ps1'
}

# ---------------------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------------------

$script:CommandHelp = [ordered]@{
    'help'       = @{
        Summary = 'Shows these instructions, or the details of one command. Changes nothing.'
        Usage   = 'help [<command>]'
        Details = @'
Prints the step-by-step instructions, or with a command name, that command's details.
Also shown by -Help, by -?, and when no command is given. It changes nothing and needs
neither Docker nor VS Code.

Examples:
    {JAIL} help
    {JAIL} help init
'@
    }
    'setup-host' = @{
        Summary = 'Installs what is missing and secures VS Code''s container settings. Once per machine.'
        Usage   = 'setup-host [-DisableSshAgent] [-WhatIf]'
        Details = @'
Prepares this Windows machine. Safe to run again: anything already in place is left alone.
Run it from a normal PowerShell, not "Run as administrator": the settings, the extension
and VS Code go to the profile of the account running it. It warns when that account is not
the one signed in to the desktop.

1. Checks that WSL2 works (Docker Desktop needs it).
2. Looks for Docker Desktop and VS Code, on PATH and in their usual install folders.
   Installs one with winget only when it is not found; never upgrades one that is.
3. Installs the VS Code extension "Dev Containers" if it is missing.
4. Sets these keys in %APPDATA%\Code\User\settings.json, so VS Code does not pass your
   git credentials, git config, Docker login or GitHub CLI token into containers, and
   installs extensions through Windows instead of from inside the jail:
{SETTINGS}
   The file is backed up first, and only those keys change; comments are kept.
5. Reports whether an SSH agent could be forwarded into the jail. With -DisableSshAgent
   (from an administrator PowerShell) it stops the Windows ssh-agent service and sets it
   to Disabled.
6. Starts Docker Desktop if it is not running.

Changes on disk: programs installed by winget, settings.json (with a backup next to it).
If it fails: read the message; fix what it names and run it again. Use -WhatIf to see
what it would do without doing it.

Examples:
    {JAIL} setup-host -WhatIf
    {JAIL} setup-host
'@
    }
    'init'       = @{
        Summary = 'Writes or updates the jail in the project.'
        Usage   = 'init [-Mount <folder>[:rw]] [-AllowDomain <host>] [-Force] [-Project <path>]'
        Details = @'
Writes the jail into <project>\.devcontainer\ and moves this script there, where the jail
cannot change it. Run it again at any time; files already right are left alone.

-Mount <folder>     Also mounts a folder into the jail, at /mnt/extra/<name>, read-only.
                    Add :rw to make it writable. A writable mount may not contain the
                    project, since that would make the jail's own files writable.
-AllowDomain <host> Lets the jail reach one more host name (no wildcards).
                    Each takes one value per run; run init again to add another. Every
                    value is kept in jail.config.json.
-Force              Replaces a different version of jail.ps1 already in .devcontainer
                    (that is how you upgrade).
-Project <path>     The project folder. Default: the current folder, or the parent of
                    .devcontainer when the script runs from there.

What it writes in .devcontainer\: jail.config.json (your mounts and hosts; the one file
you may edit), Dockerfile, devcontainer.json, init-firewall.sh, verify-jail.sh,
allowed-domains.txt, .gitattributes and jail.ps1. Every one is generated from
jail.config.json and this script, with LF line endings.

If it refuses because .devcontainer\ already holds a configuration it did not write, move
that folder away first; this script does not merge with it.

Examples:
    {JAIL} init
    {JAIL} init `
        -Mount 'C:\data\fixtures' -AllowDomain proxy.golang.org
    {JAIL} init -Mount 'C:\data\scratch:rw'
    {JAIL} init -Force
'@
    }
    'check'      = @{
        Summary = 'Fails if any jail file differs from what this script generates.'
        Usage   = 'check [-Project <path>]'
        Details = @'
Regenerates every jail file in memory from jail.config.json and compares it, byte for
byte, with what is in .devcontainer\. Reports each difference, any extra file, and any
carriage return, and exits with code 1 if there is one. It also prints this script's
version and SHA-256, to compare with the release page. Changes nothing.

Run it before every "Rebuild Container" in VS Code. If it fails and you did not make the
change yourself, find out who did before rebuilding. To accept a change you made to
jail.config.json, run init.

Example:
    {JAIL} check
'@
    }
    'test'       = @{
        Summary = 'Builds and starts the jail, then verifies it from inside.'
        Usage   = 'test [-Project <path>]'
        Details = @'
1. Runs check, and stops if it fails.
2. Builds the image and starts the container with the Dev Containers CLI that the VS Code
   extension bundles, run by VS Code itself; no Node.js is needed on Windows.
   An existing container for this project is replaced; close VS Code's container window
   for this project first.
3. Runs verify-jail.sh inside the container: mounts, read-only configuration, absence of
   credentials, firewall, tools. Every line must say PASS.

Changes on disk: Docker images, a container and two Docker volumes for this project.
If it fails: the FAIL lines say which check broke. A build error usually means the
network was down or a pinned download moved; run it again, then report it.

Example:
    {JAIL} test
'@
    }
}

$script:OverviewHelp = @'
jail.ps1 {VERSION} - a jail for Claude Code and VS Code

Claude Code, VS Code's server, its extensions and terminals run in a Docker container.
The container sees only this project (plus folders you add), cannot change its own
configuration or .git, has no access to your credentials, and reaches only allow-listed
hosts. The VS Code window stays on Windows.

Run each command below in PowerShell, from your project's folder. A downloaded script is
blocked by PowerShell's execution policy, so each one starts with
"powershell -NoProfile -ExecutionPolicy Bypass -File" to allow this one script, once.

Step 1. Check the download (skip if you already did).
    (Get-FileHash .\jail.ps1 -Algorithm SHA256).Hash
    Compare it with jail.ps1.sha256 and with the release notes. If you have the GitHub CLI:
    gh attestation verify .\jail.ps1 --repo CesarBallardini/jailed-claude

Step 2. Prepare this machine (once per machine). Preview first, then run it:
    {JAIL} setup-host -WhatIf
    {JAIL} setup-host
    It installs Docker Desktop and VS Code only if they are missing, adds the Dev
    Containers extension, and stops VS Code from passing your credentials into containers.

Step 3. Add the jail to the project:
    {JAIL} init
    This writes .devcontainer\ and moves the script to .devcontainer\jail.ps1. From then
    on, run it from there:
    {JAILMOVED} help
    To mount another folder (read-only; add :rw for writable) or allow another host:
    {JAILMOVED} init `
        -Mount 'C:\data\fixtures' -AllowDomain proxy.golang.org

Step 4. Test the jail. Every line must say PASS:
    {JAILMOVED} test

Step 5. Work in the jail.
    Open the project folder in VS Code, press Ctrl+Shift+P, and run
    "Dev Containers: Reopen in Container". In VS Code's terminal, run "claude" and log in;
    each project asks once. Permission prompts stay on; "yolo" starts Claude Code without
    them, relying on the jail instead.

Step 6. Every day.
    Commit and push from a Windows terminal: the jail has no git credentials and its .git
    is read-only. Before every "Rebuild Container", run:
    {JAILMOVED} check

Step 7. Change or upgrade the jail.
    Change: edit .devcontainer\jail.config.json, or pass -Mount/-AllowDomain, run init,
    then rebuild the container. Upgrade: download a newer jail.ps1 and run it with
    "init -Force", then rebuild the container.

Commands:
{COMMANDS}

Every command can be run again safely, and takes -WhatIf to preview its changes.
Details of one command: {JAILSHORT} help <command>

The jail does not protect what is inside the project folder (keep secrets out of it), data
sent to allow-listed hosts, or against an exploit that escapes Docker's virtual machine.

Problems and new versions: {REPO}
'@

function Get-HelpText {
    param([string] $Name)
    $reference = Get-ScriptReference
    $prefix = 'powershell -NoProfile -ExecutionPolicy Bypass -File '
    $replacements = [ordered]@{
        '{JAILMOVED}' = $prefix + '.devcontainer\jail.ps1'
        '{JAILSHORT}' = $reference
        '{JAIL}'      = $prefix + $reference
        '{VERSION}'   = $script:JailVersion
        '{REPO}'      = $script:RepoUrl
    }
    if (-not $Name) {
        $text = $script:OverviewHelp
        $lines = foreach ($commandName in $script:CommandHelp.Keys) {
            '    {0,-11} {1}' -f $commandName, $script:CommandHelp[$commandName].Summary
        }
        $text = $text.Replace('{COMMANDS}', ($lines -join "`n"))
    } else {
        $entry = $script:CommandHelp[$Name]
        $settingsLines = foreach ($key in $script:VSCodeSettings.Keys) {
            '       "{0}": {1}' -f $key, $script:VSCodeSettings[$key]
        }
        $text = "jail.ps1 $($script:JailVersion) - $Name`n`n" +
            "Usage: {JAILSHORT} $($entry.Usage)`n`n$($entry.Summary)`n`n" + $entry.Details
        $text = $text.Replace('{SETTINGS}', ($settingsLines -join "`n"))
    }
    foreach ($token in $replacements.Keys) {
        $text = $text.Replace($token, $replacements[$token])
    }
    return ($text -replace "`r", '').TrimEnd() + "`n"
}

function Show-Help {
    param([string] $Name)
    if ($Name -and -not $script:CommandHelp.Contains($Name)) {
        throw "No help for '$Name'. Commands: $(@($script:CommandHelp.Keys) -join ', ')"
    }
    Write-Host -NoNewline (Get-HelpText -Name $Name)
}

# ---------------------------------------------------------------------------------------
# Templates and generated files
# ---------------------------------------------------------------------------------------

function Get-JailTemplates {
    $embedded = $null -ne $script:EmbeddedTemplates
    $templates = [ordered]@{}
    foreach ($name in $script:TemplateNames) {
        if ($embedded) {
            # A here-string drops the final newline of the file it holds; add it back.
            $text = [string]$script:EmbeddedTemplates[$name] + "`n"
            if ($text.Contains("`r")) {
                throw 'This jail.ps1 has CR line endings, so it was converted after download. ' +
                    'Download it again and keep it as it is.'
            }
        } else {
            $path = Join-Path (Join-Path $PSScriptRoot 'template/.devcontainer') $name
            $text = Read-TextFile -Path $path
            if ($text.Contains("`r")) {
                throw "Template $path contains CR line endings."
            }
        }
        $templates[$name] = $text
    }
    return $templates
}

function ConvertTo-JsonString {
    param([string] $Value)
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    foreach ($character in $Value.ToCharArray()) {
        $code = [int]$character
        if ($character -eq '"') {
            [void]$builder.Append('\"')
        } elseif ($character -eq '\') {
            [void]$builder.Append('\\')
        } elseif ($code -lt 0x20) {
            [void]$builder.Append(('\u{0:x4}' -f $code))
        } else {
            [void]$builder.Append($character)
        }
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function New-JailConfig {
    return [ordered]@{
        jailVersion  = $script:JailVersion
        mounts       = @()
        allowDomains = @()
    }
}

function Test-PathContains {
    # True when $Inner is $Outer or a folder below it. Paths use forward slashes.
    param([string] $Outer, [string] $Inner)
    $comparison = [StringComparison]::Ordinal
    if ($script:OnWindows) {
        $comparison = [StringComparison]::OrdinalIgnoreCase
    }
    $outerTrimmed = $Outer.TrimEnd('/')
    if ([string]::Equals($outerTrimmed, $Inner.TrimEnd('/'), $comparison)) {
        return $true
    }
    return $Inner.StartsWith($outerTrimmed + '/', $comparison)
}

function ConvertTo-ForwardSlashPath {
    param([string] $Path)
    return ($Path -replace '\\', '/')
}

function Assert-JailConfig {
    # Rejects a configuration that would weaken the jail, whoever wrote it.
    param($Config, [string] $ProjectPath)
    $projectForward = ConvertTo-ForwardSlashPath -Path $ProjectPath
    $targets = @{}
    foreach ($mountEntry in @($Config.mounts)) {
        $source = [string]$mountEntry.source
        $target = [string]$mountEntry.target
        if ($source -notmatch '^([A-Za-z]:)?/') {
            throw "jail.config.json: mount source '$source' is not an absolute path."
        }
        if ($source -match '[,"]') {
            throw "jail.config.json: mount source '$source' contains a comma or a quote."
        }
        if ($target -cnotmatch $script:MountTargetPattern) {
            throw "jail.config.json: mount target '$target' must look like /mnt/extra/<name>."
        }
        if ($targets.ContainsKey($target)) {
            throw "jail.config.json: mount target '$target' is used twice."
        }
        $targets[$target] = $true
        if (-not $mountEntry.readonly -and (Test-PathContains -Outer $source -Inner $projectForward)) {
            throw "jail.config.json: '$source' contains the project, so it can only be mounted " +
                'read-only; a writable mount would make the jail''s own files writable.'
        }
    }
    foreach ($domain in @($Config.allowDomains)) {
        if ([string]$domain -cnotmatch $script:DomainPattern) {
            throw "jail.config.json: '$domain' is not a lowercase host name."
        }
    }
}

function Read-JailConfig {
    param([string] $Path, [string] $ProjectPath)
    try {
        $raw = Read-TextFile -Path $Path | ConvertFrom-Json
    } catch {
        throw "Cannot read $Path as JSON: $($_.Exception.Message)"
    }
    $config = New-JailConfig
    $properties = $raw.PSObject.Properties
    if ($properties['jailVersion']) {
        $config.jailVersion = [string]$raw.jailVersion
    }
    if ($properties['mounts']) {
        $config.mounts = @(foreach ($item in @($raw.mounts)) {
                if ($null -eq $item) { continue }
                $itemProperties = $item.PSObject.Properties
                foreach ($required in 'source', 'target', 'readonly') {
                    if (-not $itemProperties[$required]) {
                        throw "${Path}: every mount needs source, target and readonly."
                    }
                }
                [ordered]@{
                    source   = [string]$item.source
                    target   = [string]$item.target
                    readonly = [bool]$item.readonly
                }
            })
    }
    if ($properties['allowDomains']) {
        $config.allowDomains = @(@($raw.allowDomains) | Where-Object { $null -ne $_ } |
                ForEach-Object { [string]$_ })
    }
    Assert-JailConfig -Config $config -ProjectPath $ProjectPath
    return $config
}

function ConvertTo-JailConfigJson {
    # Deterministic output, identical on Windows PowerShell 5.1 and PowerShell 7.
    param($Config)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('{')
    $lines.Add('  "jailVersion": ' + (ConvertTo-JsonString -Value $Config.jailVersion) + ',')
    $mounts = @($Config.mounts)
    if ($mounts.Count -eq 0) {
        $lines.Add('  "mounts": [],')
    } else {
        $lines.Add('  "mounts": [')
        for ($index = 0; $index -lt $mounts.Count; $index++) {
            $entry = $mounts[$index]
            $line = '    { "source": ' + (ConvertTo-JsonString -Value $entry.source) +
                ', "target": ' + (ConvertTo-JsonString -Value $entry.target) +
                ', "readonly": ' + ([string]$entry.readonly).ToLowerInvariant() + ' }'
            if ($index -lt $mounts.Count - 1) { $line += ',' }
            $lines.Add($line)
        }
        $lines.Add('  ],')
    }
    $domains = @($Config.allowDomains)
    if ($domains.Count -eq 0) {
        $lines.Add('  "allowDomains": []')
    } else {
        $lines.Add('  "allowDomains": [')
        for ($index = 0; $index -lt $domains.Count; $index++) {
            $line = '    ' + (ConvertTo-JsonString -Value $domains[$index])
            if ($index -lt $domains.Count - 1) { $line += ',' }
            $lines.Add($line)
        }
        $lines.Add('  ]')
    }
    $lines.Add('}')
    return ($lines -join "`n") + "`n"
}

function Add-JailMount {
    # Parses "<folder>[:rw|:ro]" and adds or updates that folder in $Config.mounts.
    # Assert-JailConfig checks the result against the project afterwards.
    param($Config, [string] $Spec)
    $readonly = $true
    $path = $Spec
    if ($Spec -match '^(.+):(rw|ro)$') {
        $path = $Matches[1]
        $readonly = ($Matches[2] -eq 'ro')
    }
    if (-not (Test-Path -LiteralPath $path -PathType Container)) {
        throw "-Mount: folder not found: $path"
    }
    $fullPath = (Resolve-Path -LiteralPath $path).ProviderPath
    $source = ConvertTo-ForwardSlashPath -Path $fullPath
    if ($source.Length -gt 3) { $source = $source.TrimEnd('/') }

    $comparison = [StringComparison]::Ordinal
    if ($script:OnWindows) { $comparison = [StringComparison]::OrdinalIgnoreCase }
    $mounts = @($Config.mounts)
    foreach ($existing in $mounts) {
        if ([string]::Equals($existing.source, $source, $comparison)) {
            $existing.readonly = $readonly
            return
        }
    }

    $leaf = Split-Path -Leaf $fullPath
    $name = ($leaf.ToLowerInvariant() -replace '[^a-z0-9._-]', '-').Trim('-', '.')
    if (-not $name -or $name -notmatch '^[a-z0-9]') { $name = 'mount' }
    $usedTargets = @($mounts | ForEach-Object { $_.target })
    $target = "/mnt/extra/$name"
    $suffix = 2
    while ($usedTargets -contains $target) {
        $target = "/mnt/extra/$name-$suffix"
        $suffix++
    }
    if ($source -match '^[A-Za-z]:/?$' -or $source -eq '/') {
        Write-Warn "-Mount: $source is a whole drive; everything on it will be visible in the jail."
    }
    $Config.mounts = @($mounts) + @([ordered]@{ source = $source; target = $target; readonly = $readonly })
}

function Add-JailDomain {
    param($Config, [string] $Domain)
    $name = $Domain.Trim().ToLowerInvariant()
    if ($name -cnotmatch $script:DomainPattern) {
        throw "-AllowDomain: '$Domain' is not a host name like example.org (no wildcards, no URLs)."
    }
    if (@($Config.allowDomains) -notcontains $name) {
        $Config.allowDomains = @($Config.allowDomains) + @($name)
    }
}

function New-JailFiles {
    # Everything in .devcontainer except jail.ps1, as file name -> exact content.
    param([string] $ProjectPath, $Config, $Templates)
    $files = [ordered]@{}
    foreach ($name in $script:TemplateNames) {
        $files[$name] = $Templates[$name]
    }

    $domains = @($Config.allowDomains)
    if ($domains.Count -gt 0) {
        $files['allowed-domains.txt'] += "`n# This project (from jail.config.json)`n" +
            (($domains | ForEach-Object { "$_`n" }) -join '')
    }

    $mountSpecs = New-Object System.Collections.Generic.List[string]
    $mountSpecs.Add('source=claude-config-${devcontainerId},target=/home/node/.claude,type=volume')
    $mountSpecs.Add('source=history-${devcontainerId},target=/commandhistory,type=volume')
    $mountSpecs.Add('source=${localWorkspaceFolder}/.devcontainer,target=/workspace/.devcontainer,type=bind,readonly')
    if (Test-Path -LiteralPath (Join-Path $ProjectPath '.git')) {
        $mountSpecs.Add('source=${localWorkspaceFolder}/.git,target=/workspace/.git,type=bind,readonly')
    }
    foreach ($entry in @($Config.mounts)) {
        $spec = "source=$($entry.source),target=$($entry.target),type=bind"
        if ($entry.readonly) { $spec += ',readonly' }
        $mountSpecs.Add($spec)
    }
    $mountLines = @($mountSpecs | ForEach-Object { '    ' + (ConvertTo-JsonString -Value $_) }) -join ",`n"
    $devcontainer = [string]$files['devcontainer.json']
    if ($devcontainer.IndexOf("@@MOUNTS@@`n") -lt 0) {
        throw 'Template devcontainer.json lacks its @@MOUNTS@@ line.'
    }
    $files['devcontainer.json'] = $devcontainer.Replace('@@MOUNTS@@', $mountLines)

    $files['jail.config.json'] = ConvertTo-JailConfigJson -Config $Config
    return $files
}

function Show-TextDifference {
    param([string] $Expected, [string] $Actual, [int] $Limit = 5)
    if ($Actual.Contains("`r")) {
        Write-Info '    it contains CR line endings'
    }
    $expectedLines = $Expected -split "`n"
    $actualLines = ($Actual -replace "`r", '') -split "`n"
    $count = [Math]::Max($expectedLines.Count, $actualLines.Count)
    $shown = 0
    for ($index = 0; $index -lt $count -and $shown -lt $Limit; $index++) {
        $expectedLine = '<no line>'
        $actualLine = '<no line>'
        if ($index -lt $expectedLines.Count) { $expectedLine = $expectedLines[$index] }
        if ($index -lt $actualLines.Count) { $actualLine = $actualLines[$index] }
        if ($expectedLine -cne $actualLine) {
            Write-Info ("    line {0}, expected: {1}" -f ($index + 1), $expectedLine)
            Write-Info ("    line {0}, found:    {1}" -f ($index + 1), $actualLine)
            $shown++
        }
    }
}

function Get-JailDirectory {
    param([string] $ProjectPath)
    return (Join-Path $ProjectPath '.devcontainer')
}

function Resolve-ProjectPath {
    param([string] $Path)
    if (-not $Path) {
        $scriptDirectory = Split-Path -Parent $script:SelfPath
        if ((Split-Path -Leaf $scriptDirectory) -eq '.devcontainer') {
            $Path = Split-Path -Parent $scriptDirectory
        } else {
            $Path = (Get-Location).ProviderPath
        }
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "Project folder not found: $Path"
    }
    return (Resolve-Path -LiteralPath $Path).ProviderPath
}

function Get-SelfBytes {
    $bytes = [IO.File]::ReadAllBytes($script:SelfPath)
    if ([Array]::IndexOf($bytes, [byte]13) -ge 0) {
        throw 'This jail.ps1 has CR line endings, so it was converted after download. ' +
            'Download it again and keep it as it is.'
    }
    return , $bytes
}

function Test-BytesEqual {
    param([byte[]] $Left, [byte[]] $Right)
    if ($Left.Length -ne $Right.Length) { return $false }
    return ([Convert]::ToBase64String($Left) -ceq [Convert]::ToBase64String($Right))
}

# ---------------------------------------------------------------------------------------
# init and check
# ---------------------------------------------------------------------------------------

function Invoke-Init {
    param(
        [string] $ProjectPath,
        [string[]] $Mounts = @(),
        [string[]] $Domains = @(),
        [switch] $ForceReplace
    )
    $jailDirectory = Get-JailDirectory -ProjectPath $ProjectPath
    $configPath = Join-Path $jailDirectory 'jail.config.json'
    Write-Step "Jail for $ProjectPath"

    if ((Test-Path -LiteralPath $jailDirectory) -and -not (Test-FileExists -Path $configPath)) {
        $foreign = @(Get-ChildItem -LiteralPath $jailDirectory -Force |
                Where-Object { @('jail.ps1', 'jail.ps1.sha256') -notcontains $_.Name })
        if ($foreign.Count -gt 0) {
            throw "$jailDirectory already holds a configuration that jail.ps1 did not write " +
                "($($foreign[0].Name), ...). Move that folder away, then run init again."
        }
    }

    $config = New-JailConfig
    if (Test-FileExists -Path $configPath) {
        $config = Read-JailConfig -Path $configPath -ProjectPath $ProjectPath
    }
    foreach ($spec in @($Mounts)) {
        if ($spec) { Add-JailMount -Config $config -Spec $spec }
    }
    foreach ($domain in @($Domains)) {
        if ($domain) { Add-JailDomain -Config $config -Domain $domain }
    }
    $config.jailVersion = $script:JailVersion
    Assert-JailConfig -Config $config -ProjectPath $ProjectPath

    $selfBytes = Get-SelfBytes
    $installedScript = Join-Path $jailDirectory 'jail.ps1'
    $runningInstalled = [string]::Equals(
        [IO.Path]::GetFullPath($script:SelfPath), [IO.Path]::GetFullPath($installedScript),
        [StringComparison]::OrdinalIgnoreCase)
    if (-not $runningInstalled -and (Test-FileExists -Path $installedScript)) {
        $installedBytes = [IO.File]::ReadAllBytes($installedScript)
        if (-not (Test-BytesEqual -Left $installedBytes -Right $selfBytes) -and -not $ForceReplace) {
            $installedVersion = Get-ScriptVersionFromText -Text ([Text.Encoding]::UTF8.GetString($installedBytes))
            throw "$installedScript is a different jail.ps1 (version $installedVersion; this one is " +
                "$($script:JailVersion)). Run init again with -Force to replace it."
        }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $ProjectPath '.git'))) {
        Write-Info 'The project has no .git folder; the read-only .git mount is left out.'
    }

    $files = New-JailFiles -ProjectPath $ProjectPath -Config $config -Templates (Get-JailTemplates)
    $changed = 0
    foreach ($name in $files.Keys) {
        $path = Join-Path $jailDirectory $name
        $content = [string]$files[$name]
        if (Test-FileExists -Path $path) {
            $current = Read-TextFile -Path $path
            if ($current -ceq $content) {
                Write-Info "unchanged  $name"
                continue
            }
            Show-TextDifference -Expected $content -Actual $current
            Invoke-Change "updated    $name" { Write-LfFile -Path $path -Content $content }
        } else {
            Invoke-Change "created    $name" { Write-LfFile -Path $path -Content $content }
        }
        $changed++
    }

    if ($runningInstalled) {
        Write-Info 'unchanged  jail.ps1 (running from it)'
    } elseif ((Test-FileExists -Path $installedScript) -and
        (Test-BytesEqual -Left ([IO.File]::ReadAllBytes($installedScript)) -Right $selfBytes)) {
        Write-Info 'unchanged  jail.ps1'
    } else {
        Invoke-Change "installed  jail.ps1 ($($script:JailVersion))" {
            [void][IO.Directory]::CreateDirectory($jailDirectory)
            [IO.File]::WriteAllBytes($installedScript, $selfBytes)
        }
        $changed++
    }

    # A copy of the script left elsewhere in the project would be writable from the jail.
    $projectForward = ConvertTo-ForwardSlashPath -Path $ProjectPath
    $selfForward = ConvertTo-ForwardSlashPath -Path ([IO.Path]::GetFullPath($script:SelfPath))
    if (-not $runningInstalled -and (Test-PathContains -Outer $projectForward -Inner $selfForward)) {
        $selfCopy = $script:SelfPath
        $hashCopy = "$selfCopy.sha256"
        Invoke-Change "removed    $selfCopy (the copy in .devcontainer is the one to use)" {
            Remove-Item -LiteralPath $selfCopy -Force
            if (Test-FileExists -Path $hashCopy) { Remove-Item -LiteralPath $hashCopy -Force }
        }
    }

    Write-Info ''
    if ($changed -eq 0) {
        Write-Info 'The jail is up to date.'
    } else {
        Write-Info 'Next: test the jail, then rebuild or reopen the container in VS Code:'
        Write-Info '    powershell -NoProfile -ExecutionPolicy Bypass -File .devcontainer\jail.ps1 test'
    }
}

function Invoke-Check {
    # Returns $true when every jail file is exactly what this script generates.
    param([string] $ProjectPath)
    $jailDirectory = Get-JailDirectory -ProjectPath $ProjectPath
    $configPath = Join-Path $jailDirectory 'jail.config.json'
    $selfBytes = Get-SelfBytes
    $hash = (Get-FileHash -LiteralPath $script:SelfPath -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-Step "Checking $jailDirectory"
    Write-Info "jail.ps1 $($script:JailVersion), SHA-256 $hash"

    if (-not (Test-FileExists -Path $configPath)) {
        Write-Info "FAIL  $configPath is missing; run init first."
        return $false
    }
    $config = Read-JailConfig -Path $configPath -ProjectPath $ProjectPath
    $files = New-JailFiles -ProjectPath $ProjectPath -Config $config -Templates (Get-JailTemplates)
    $failures = 0
    foreach ($name in $files.Keys) {
        $path = Join-Path $jailDirectory $name
        if (-not (Test-FileExists -Path $path)) {
            Write-Info "FAIL  $name is missing"
            $failures++
            continue
        }
        $current = Read-TextFile -Path $path
        if ($current -ceq [string]$files[$name]) {
            Write-Info "ok    $name"
        } else {
            Write-Info "FAIL  $name differs from what this script generates"
            Show-TextDifference -Expected ([string]$files[$name]) -Actual $current
            $failures++
        }
    }

    $installedScript = Join-Path $jailDirectory 'jail.ps1'
    if (-not (Test-FileExists -Path $installedScript)) {
        Write-Info 'FAIL  jail.ps1 is missing'
        $failures++
    } elseif (Test-BytesEqual -Left ([IO.File]::ReadAllBytes($installedScript)) -Right $selfBytes) {
        Write-Info 'ok    jail.ps1'
    } else {
        $installedText = [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($installedScript))
        Write-Info ("FAIL  jail.ps1 differs from the running script (it says version {0})" -f
            (Get-ScriptVersionFromText -Text $installedText))
        $failures++
    }

    $known = @($files.Keys) + @('jail.ps1')
    foreach ($item in @(Get-ChildItem -LiteralPath $jailDirectory -Force)) {
        if ($known -notcontains $item.Name) {
            Write-Info "FAIL  unexpected $($item.Name) in .devcontainer"
            $failures++
        }
    }

    Write-Info ''
    if ($failures -eq 0) {
        Write-Info 'check: every jail file is as generated.'
        return $true
    }
    Write-Info "check: $failures problem(s). If you changed jail.config.json yourself, run init."
    return $false
}

# ---------------------------------------------------------------------------------------
# Host programs
# ---------------------------------------------------------------------------------------

function Find-DockerDesktop {
    $desktopExe = Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe'
    $command = Get-Command -Name 'docker.exe' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $hasDesktop = Test-FileExists -Path $desktopExe
    if (-not $command -and -not $hasDesktop) {
        return $null
    }
    $version = 'unknown'
    if ($hasDesktop) { $version = Get-FileProductVersion -Path $desktopExe }
    $path = $desktopExe
    if (-not $hasDesktop) { $path = $command.Source }
    return [pscustomobject]@{
        Name       = 'Docker Desktop'
        Path       = $path
        Version    = $version
        OnPath     = [bool]$command
        BinDir     = Join-Path $env:ProgramFiles 'Docker\Docker\resources\bin'
        DesktopExe = $desktopExe
    }
}

function Find-VSCode {
    $candidates = New-Object System.Collections.Generic.List[string]
    $command = Get-Command -Name 'code.cmd' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) {
        $candidates.Add((Join-Path (Split-Path -Parent (Split-Path -Parent $command.Source)) 'Code.exe'))
    }
    if ($env:LOCALAPPDATA) {
        $candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\Microsoft VS Code\Code.exe'))
    }
    if ($env:ProgramFiles) {
        $candidates.Add((Join-Path $env:ProgramFiles 'Microsoft VS Code\Code.exe'))
    }
    foreach ($codeExe in $candidates) {
        if (Test-FileExists -Path $codeExe) {
            $binDir = Join-Path (Split-Path -Parent $codeExe) 'bin'
            return [pscustomobject]@{
                Name    = 'VS Code'
                Path    = $codeExe
                Version = Get-FileProductVersion -Path $codeExe
                OnPath  = [bool]$command
                BinDir  = $binDir
                CodeExe = $codeExe
                CodeCmd = Join-Path $binDir 'code.cmd'
            }
        }
    }
    return $null
}

function Add-SessionPath {
    # Adds a folder to PATH for this script's run only.
    param([string] $Directory)
    $entries = @($env:Path -split ';' | Where-Object { $_ })
    if ($entries -notcontains $Directory) {
        $env:Path = "$Directory;$env:Path"
    }
}

function Update-SessionPathFromRegistry {
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machine, $user) | Where-Object { $_ }) -join ';'
}

function Install-WithWinget {
    param([string] $Id)
    $winget = Get-Command -Name 'winget.exe' -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $winget) {
        throw "winget is not available, so $Id cannot be installed. Install 'App Installer' " +
            'from the Microsoft Store (or install the program by hand), then run setup-host again.'
    }
    & $winget.Source install --exact --id $Id --silent --accept-package-agreements `
        --accept-source-agreements --disable-interactivity
    if ($LASTEXITCODE -ne 0) {
        throw "winget could not install $Id (exit code $LASTEXITCODE)."
    }
}

function Confirm-Program {
    # Finds a program; installs it with winget only when it is not found.
    param([string] $Name, [string] $WingetId, [scriptblock] $Finder)
    $found = & $Finder
    if ($found) {
        Write-Info "found      $Name $($found.Version) at $($found.Path)"
        if (-not $found.OnPath) {
            Add-SessionPath -Directory $found.BinDir
            Write-Info "           (not on PATH; added $($found.BinDir) for this run only)"
        }
        return $found
    }
    if ($script:DryRun) {
        Write-Info "What if: install $Name with winget ($WingetId)"
        return $null
    }
    Write-Info "missing    $Name; installing $WingetId with winget"
    Install-WithWinget -Id $WingetId
    Update-SessionPathFromRegistry
    $found = & $Finder
    if (-not $found) {
        throw "$Name is still not found after winget installed it. Open a new PowerShell " +
            'window (or sign out and in) and run setup-host again.'
    }
    if (-not $found.OnPath) { Add-SessionPath -Directory $found.BinDir }
    Write-Info "installed  $Name $($found.Version) at $($found.Path)"
    return $found
}

function Find-DevContainersExtension {
    param([string] $ExtensionsRoot = (Join-Path $HOME '.vscode/extensions'))
    if (-not (Test-Path -LiteralPath $ExtensionsRoot)) { return $null }
    $best = $null
    $bestVersion = $null
    foreach ($directory in @(Get-ChildItem -LiteralPath $ExtensionsRoot -Directory `
                -Filter 'ms-vscode-remote.remote-containers-*' -ErrorAction SilentlyContinue)) {
        $versionText = $directory.Name.Substring('ms-vscode-remote.remote-containers-'.Length)
        $parsed = $null
        if (-not [version]::TryParse(($versionText -replace '[^0-9.].*$', ''), [ref]$parsed)) { continue }
        $cli = Join-Path $directory.FullName 'dist/spec-node/devContainersSpecCLI.js'
        if (-not (Test-FileExists -Path $cli)) { continue }
        if ($null -eq $bestVersion -or $parsed -gt $bestVersion) {
            $bestVersion = $parsed
            $best = [pscustomobject]@{ Version = $versionText; Cli = $cli }
        }
    }
    return $best
}

# ---------------------------------------------------------------------------------------
# VS Code settings.json, edited in place so comments and formatting survive
# ---------------------------------------------------------------------------------------

function Remove-JsonComments {
    # Replaces // and /* */ comments with spaces, keeping every other character in place.
    param([string] $Text)
    $builder = New-Object System.Text.StringBuilder($Text)
    $length = $Text.Length
    $index = 0
    $inString = $false
    while ($index -lt $length) {
        $character = $Text[$index]
        if ($inString) {
            if ($character -eq '\') { $index += 2; continue }
            if ($character -eq '"') { $inString = $false }
            $index++
            continue
        }
        if ($character -eq '"') { $inString = $true; $index++; continue }
        if ($character -eq '/' -and $index + 1 -lt $length -and $Text[$index + 1] -eq '/') {
            while ($index -lt $length -and $Text[$index] -ne "`n") {
                if ($Text[$index] -ne "`r") { $builder[$index] = ' ' }
                $index++
            }
            continue
        }
        if ($character -eq '/' -and $index + 1 -lt $length -and $Text[$index + 1] -eq '*') {
            $end = $Text.IndexOf('*/', $index + 2)
            if ($end -lt 0) { throw 'settings.json has an unterminated /* comment.' }
            for ($position = $index; $position -lt $end + 2; $position++) {
                if ($Text[$position] -ne "`n" -and $Text[$position] -ne "`r") { $builder[$position] = ' ' }
            }
            $index = $end + 2
            continue
        }
        $index++
    }
    return $builder.ToString()
}

function Get-JsonTopLevelMembers {
    # Finds the top-level keys of a JSON object (comments already blanked out) and the
    # span of each scalar value; also the position of the object's closing brace.
    param([string] $Text)
    $members = @{}
    $length = $Text.Length
    $depth = 0
    $index = 0
    $openBrace = -1
    $closeBrace = -1
    $pendingKey = $null
    while ($index -lt $length) {
        $character = $Text[$index]
        if ($character -eq '"') {
            $start = $index
            $index++
            while ($index -lt $length -and $Text[$index] -ne '"') {
                if ($Text[$index] -eq '\') { $index++ }
                $index++
            }
            $stringText = $Text.Substring($start, $index - $start + 1)
            $index++
            if ($depth -eq 1 -and $null -eq $pendingKey) {
                $after = $index
                while ($after -lt $length -and [char]::IsWhiteSpace($Text[$after])) { $after++ }
                if ($after -lt $length -and $Text[$after] -eq ':') {
                    $pendingKey = ($stringText | ConvertFrom-Json)
                    $index = $after + 1
                    $valueStart = $index
                    while ($valueStart -lt $length -and [char]::IsWhiteSpace($Text[$valueStart])) { $valueStart++ }
                    $first = $Text[$valueStart]
                    if ($first -eq '{' -or $first -eq '[') {
                        $members[$pendingKey] = [pscustomobject]@{ Start = $valueStart; End = -1; Scalar = $false }
                        $pendingKey = $null
                        $index = $valueStart
                        continue
                    }
                    $valueEnd = $valueStart
                    if ($first -eq '"') {
                        $valueEnd++
                        while ($valueEnd -lt $length -and $Text[$valueEnd] -ne '"') {
                            if ($Text[$valueEnd] -eq '\') { $valueEnd++ }
                            $valueEnd++
                        }
                        $valueEnd++
                    } else {
                        while ($valueEnd -lt $length -and $Text[$valueEnd] -notmatch '[\s,}\]]') { $valueEnd++ }
                    }
                    $members[$pendingKey] = [pscustomobject]@{ Start = $valueStart; End = $valueEnd; Scalar = $true }
                    $pendingKey = $null
                    $index = $valueEnd
                }
            }
            continue
        }
        if ($character -eq '{' -or $character -eq '[') {
            $depth++
            if ($depth -eq 1 -and $character -eq '{' -and $openBrace -lt 0) { $openBrace = $index }
        } elseif ($character -eq '}' -or $character -eq ']') {
            if ($depth -eq 1 -and $character -eq '}') { $closeBrace = $index }
            $depth--
        }
        $index++
    }
    if ($openBrace -lt 0 -or $closeBrace -lt 0) {
        throw 'settings.json is not a JSON object.'
    }
    return [pscustomobject]@{ Members = $members; OpenBrace = $openBrace; CloseBrace = $closeBrace }
}

function Test-SettingsValues {
    param([string] $Text, $Desired)
    $plain = Remove-JsonComments -Text $Text
    $plain = [regex]::Replace($plain, ',(\s*[}\]])', '$1')
    $parsed = $plain | ConvertFrom-Json
    foreach ($key in $Desired.Keys) {
        $property = $parsed.PSObject.Properties[$key]
        if (-not $property) { return $false }
        $expected = $Desired[$key] | ConvertFrom-Json
        if ($property.Value -ne $expected) { return $false }
    }
    return $true
}

function Update-JsoncSettingsText {
    # Returns the new text of a settings.json with each $Desired key set to its JSON literal.
    param([string] $Text, $Desired)
    $newline = "`n"
    if ($Text.Contains("`r`n")) { $newline = "`r`n" }
    $structure = Get-JsonTopLevelMembers -Text (Remove-JsonComments -Text $Text)

    $replacements = New-Object System.Collections.Generic.List[object]
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($key in $Desired.Keys) {
        if ($structure.Members.ContainsKey($key)) {
            $member = $structure.Members[$key]
            if (-not $member.Scalar) {
                throw "settings.json: '$key' holds an object or a list; set it to $($Desired[$key]) by hand."
            }
            $current = $Text.Substring($member.Start, $member.End - $member.Start)
            if ($current -cne $Desired[$key]) {
                $replacements.Add([pscustomobject]@{ Start = $member.Start; End = $member.End; Value = $Desired[$key] })
            }
        } else {
            $missing.Add($key)
        }
    }

    $result = $Text
    if ($missing.Count -gt 0) {
        $plain = Remove-JsonComments -Text $Text
        $indent = '    '
        $indentMatch = [regex]::Match($plain, '(?m)^([ \t]+)"')
        if ($indentMatch.Success) { $indent = $indentMatch.Groups[1].Value }
        $lastSignificant = $structure.CloseBrace - 1
        while ($lastSignificant -gt $structure.OpenBrace -and [char]::IsWhiteSpace($plain[$lastSignificant])) {
            $lastSignificant--
        }
        $newMembers = @($missing | ForEach-Object { $indent + (ConvertTo-JsonString -Value $_) + ': ' + $Desired[$_] })
        $block = ($newMembers | ForEach-Object { $newline + $_ }) -join ','
        if ($lastSignificant -eq $structure.OpenBrace) {
            $insertAt = $structure.OpenBrace + 1
            $block = $block + $newline
            $replacements.Add([pscustomobject]@{ Start = $insertAt; End = $insertAt; Value = $block })
        } elseif ($plain[$lastSignificant] -eq ',') {
            $replacements.Add([pscustomobject]@{ Start = $lastSignificant + 1; End = $lastSignificant + 1; Value = $block })
        } else {
            $replacements.Add([pscustomobject]@{ Start = $lastSignificant + 1; End = $lastSignificant + 1; Value = ',' + $block })
        }
    }

    foreach ($change in @($replacements | Sort-Object -Property Start -Descending)) {
        $result = $result.Substring(0, $change.Start) + $change.Value + $result.Substring($change.End)
    }
    return $result
}

function Update-VSCodeSettingsFile {
    # Returns the keys it changed (none when the file is already right).
    param([string] $Path, $Desired)
    if (-not (Test-FileExists -Path $Path)) {
        $lines = @($Desired.Keys | ForEach-Object { '    ' + (ConvertTo-JsonString -Value $_) + ': ' + $Desired[$_] })
        $content = "{`n" + ($lines -join ",`n") + "`n}`n"
        Invoke-Change "created    $Path" { Write-LfFile -Path $Path -Content $content }
        return @($Desired.Keys)
    }
    $text = Read-TextFile -Path $Path
    if ($text.Trim().Length -eq 0) { $text = '{}' }
    $structure = Get-JsonTopLevelMembers -Text (Remove-JsonComments -Text $text)
    $changedKeys = @($Desired.Keys | Where-Object {
            -not $structure.Members.ContainsKey($_) -or
            -not $structure.Members[$_].Scalar -or
            $text.Substring($structure.Members[$_].Start, $structure.Members[$_].End - $structure.Members[$_].Start) -cne $Desired[$_]
        })
    if ($changedKeys.Count -eq 0) {
        return @()
    }
    $newText = Update-JsoncSettingsText -Text $text -Desired $Desired
    if (-not (Test-SettingsValues -Text $newText -Desired $Desired)) {
        throw "Could not update $Path safely. Add these keys by hand:`n" +
            (($Desired.Keys | ForEach-Object { "    `"$_`": $($Desired[$_])" }) -join "`n")
    }
    $backup = '{0}.jail-backup-{1}' -f $Path, (Get-Date).ToString('yyyyMMdd-HHmmss')
    Invoke-Change "backed up  $Path to $backup" { Copy-Item -LiteralPath $Path -Destination $backup }
    # settings.json is the user's own file: keep its line endings as they are.
    Invoke-Change "updated    $Path ($($changedKeys -join ', '))" {
        [IO.File]::WriteAllText($Path, $newText, $script:Utf8NoBom)
    }
    return $changedKeys
}

# ---------------------------------------------------------------------------------------
# setup-host
# ---------------------------------------------------------------------------------------

function Test-DockerReady {
    $result = Invoke-Native -FilePath 'docker' -Arguments @('info', '--format', '{{.ServerVersion}}') -Quiet
    return ($result.ExitCode -eq 0)
}

function Invoke-SetupHost {
    param([switch] $DisableAgent)
    if (-not $script:OnWindows) {
        throw 'setup-host prepares a Windows machine; this is not Windows.'
    }
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $accountWarning = Get-AccountMismatchWarning -CurrentUser $currentUser -DesktopUser (Get-DesktopUser)
    if ($accountWarning) { Write-Warn $accountWarning }

    Write-Step 'WSL2'
    $wsl = Invoke-Native -FilePath 'wsl.exe' -Arguments @('--status') -Quiet
    if ($wsl.ExitCode -ne 0) {
        throw 'WSL2 is not ready. From an administrator PowerShell run "wsl --install --no-distribution", ' +
            'restart Windows, then run setup-host again.'
    }
    Write-Info 'ok         WSL2 answers'

    Write-Step 'Programs'
    $docker = Confirm-Program -Name 'Docker Desktop' -WingetId 'Docker.DockerDesktop' -Finder { Find-DockerDesktop }
    $vscode = Confirm-Program -Name 'VS Code' -WingetId 'Microsoft.VisualStudioCode' -Finder { Find-VSCode }

    Write-Step 'VS Code extension'
    if ($vscode) {
        $list = Invoke-Native -FilePath $vscode.CodeCmd -Arguments @('--list-extensions') -Quiet
        $installed = @($list.Output | Where-Object { $_ -ieq 'ms-vscode-remote.remote-containers' }).Count -gt 0
        if ($installed) {
            Write-Info 'found      Dev Containers (ms-vscode-remote.remote-containers)'
        } else {
            Invoke-Change 'installing Dev Containers (ms-vscode-remote.remote-containers)' {
                $result = Invoke-Native -FilePath $vscode.CodeCmd -Arguments @(
                    '--install-extension', 'ms-vscode-remote.remote-containers')
                if ($result.ExitCode -ne 0) { throw 'VS Code could not install the Dev Containers extension.' }
            }
        }
        $extension = Find-DevContainersExtension
        if ($extension) {
            $version = Invoke-DevContainerCli -Arguments @('--version') -Quiet
            if ($version.ExitCode -eq 0) {
                Write-Info "ok         its Dev Containers CLI $($version.Output | Select-Object -Last 1) runs"
            } else {
                Write-Warn 'the Dev Containers CLI bundled with the extension did not run; "test" will not work.'
            }
        } elseif (-not $script:DryRun) {
            Write-Warn 'the Dev Containers extension files were not found; "test" will not work.'
        }
    } else {
        Write-Info 'What if: install Dev Containers once VS Code is installed'
    }

    Write-Step 'VS Code settings'
    $settingsPath = Join-Path $env:APPDATA 'Code\User\settings.json'
    $changedKeys = @(Update-VSCodeSettingsFile -Path $settingsPath -Desired $script:VSCodeSettings)
    if ($changedKeys.Count -eq 0) {
        Write-Info "ok         $settingsPath already has every setting"
    }

    Write-Step 'SSH agent'
    $service = Get-Service -Name 'ssh-agent' -ErrorAction SilentlyContinue
    if (-not $service) {
        Write-Info 'ok         the Windows ssh-agent service is not installed'
    } else {
        Write-Info "status     ssh-agent service: $($service.Status), start type $($service.StartType)"
        $disabled = ($service.Status -eq 'Stopped' -and "$($service.StartType)" -eq 'Disabled')
        if ($disabled) {
            Write-Info 'ok         it cannot be forwarded into the jail'
        } elseif ($DisableAgent) {
            if (-not (Test-IsAdministrator)) {
                throw '-DisableSshAgent needs an administrator PowerShell.'
            }
            Invoke-Change 'stopping and disabling the ssh-agent service' {
                Stop-Service -Name 'ssh-agent' -Force
                Set-Service -Name 'ssh-agent' -StartupType Disabled
            }
        } else {
            Write-Warn ('VS Code forwards a running ssh-agent into every container. Run setup-host ' +
                '-DisableSshAgent from an administrator PowerShell, or stop the service while you work.')
        }
    }
    foreach ($scope in 'User', 'Machine') {
        if ([Environment]::GetEnvironmentVariable('SSH_AUTH_SOCK', $scope)) {
            Write-Warn "SSH_AUTH_SOCK is set in the $scope environment; VS Code would forward that agent."
        }
    }

    Write-Step 'Docker'
    if (-not $docker) {
        Write-Info 'What if: start Docker Desktop once it is installed'
    } elseif (Test-DockerReady) {
        Write-Info 'ok         Docker is running'
    } else {
        Invoke-Change 'starting Docker Desktop (this can take a minute)' {
            Start-Process -FilePath $docker.DesktopExe
            $deadline = (Get-Date).AddMinutes(4)
            while (-not (Test-DockerReady)) {
                if ((Get-Date) -gt $deadline) {
                    throw 'Docker Desktop did not start within 4 minutes. Start it by hand, then run setup-host again.'
                }
                Start-Sleep -Seconds 3
            }
            Write-Info 'ok         Docker is running'
        }
    }

    Write-Info ''
    Write-Info 'setup-host: done. Next, add the jail to the project with "init".'
}

# ---------------------------------------------------------------------------------------
# test
# ---------------------------------------------------------------------------------------

function Invoke-DevContainerCli {
    # Runs the Dev Containers CLI and returns its exit code and standard output lines.
    # On Windows it is the copy bundled with the VS Code extension, run by Code.exe with
    # ELECTRON_RUN_AS_NODE=1 set for that child process only. Elsewhere it is
    # "devcontainer" on PATH (CI).
    param([string[]] $Arguments, [switch] $Quiet)
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $allArguments = @($Arguments)
    if ($script:OnWindows) {
        $vscode = Find-VSCode
        if (-not $vscode) { throw 'VS Code was not found; run setup-host first.' }
        $extension = Find-DevContainersExtension
        if (-not $extension) {
            throw 'The Dev Containers extension (or its bundled CLI) was not found; run setup-host first.'
        }
        $startInfo.FileName = $vscode.CodeExe
        $startInfo.EnvironmentVariables['ELECTRON_RUN_AS_NODE'] = '1'
        $allArguments = @($extension.Cli) + $allArguments
    } else {
        $command = Get-Command -Name 'devcontainer' -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $command) { throw 'The devcontainer CLI is not on PATH.' }
        $startInfo.FileName = $command.Source
    }
    $startInfo.Arguments = (@($allArguments | ForEach-Object { ConvertTo-CommandLineArgument -Value $_ }) -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $started = Start-ProcessInJob -StartInfo $startInfo
    try {
        $started.Process.StandardInput.Close()
        $lines = Receive-ProcessOutput -Process $started.Process -Quiet:$Quiet
    } finally {
        # Ends what the CLI left running; see Start-ProcessInJob.
        Stop-ProcessJob -Job $started.Job
    }
    return [pscustomobject]@{ ExitCode = $started.Process.ExitCode; Output = $lines }
}

function Start-ProcessInJob {
    # Starts a process and, on Windows, puts it in a new job object; returns the process and
    # the job (IntPtr.Zero when there is none). Processes it starts join the job too, so
    # Stop-ProcessJob can end them all, even those whose parent has already exited.
    # Why: the Dev Containers CLI leaves "docker run --sig-proxy=false -a STDOUT -a STDERR"
    # (and sometimes "docker events") running, and where docker.exe is a shim (Chocolatey,
    # Scoop) it ends only the shim, orphaning the real docker.exe. On Windows those processes
    # inherit the output pipes of whoever started this script, so a caller capturing its
    # output (Tee-Object, CI, a test) would wait for as long as the container runs.
    # The process joins the job just after it starts; a process it started in that instant
    # would escape. So everything slow (compiling the helper type, creating the job) happens
    # first; the CLI starts nothing until Node has loaded it, which takes far longer.
    param([Diagnostics.ProcessStartInfo] $StartInfo)
    if (-not $script:OnWindows) {
        return [pscustomobject]@{ Process = [Diagnostics.Process]::Start($StartInfo); Job = [IntPtr]::Zero }
    }
    if (-not ('JailNative.Job' -as [type])) {
        Add-Type -Namespace 'JailNative' -Name 'Job' -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern System.IntPtr CreateJobObject(System.IntPtr lpJobAttributes, string lpName);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern bool AssignProcessToJobObject(System.IntPtr hJob, System.IntPtr hProcess);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern bool TerminateJobObject(System.IntPtr hJob, uint uExitCode);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
public static extern bool CloseHandle(System.IntPtr hObject);
'@
    }
    $failure = $null
    $job = [JailNative.Job]::CreateJobObject([IntPtr]::Zero, $null)
    if ($job -eq [IntPtr]::Zero) {
        $failure = "creating a job failed (Windows error $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))"
    }
    $process = [Diagnostics.Process]::Start($StartInfo)
    if ($job -ne [IntPtr]::Zero -and -not [JailNative.Job]::AssignProcessToJobObject($job, $process.Handle)) {
        $failure = "joining the job failed (Windows error $([Runtime.InteropServices.Marshal]::GetLastWin32Error()))"
        [void][JailNative.Job]::CloseHandle($job)
        $job = [IntPtr]::Zero
    }
    if ($failure) {
        Write-Warn ("Could not track the processes the Dev Containers CLI starts: $failure. If a " +
            'caller capturing this output does not return, end its docker.exe processes.')
    }
    return [pscustomobject]@{ Process = $process; Job = $job }
}

function Stop-ProcessJob {
    # Ends every process still in a job from Start-ProcessInJob, and closes the job. Ending
    # the CLI's leftover "docker run" leaves the container running: it ignores that client.
    param([IntPtr] $Job)
    if ($Job -eq [IntPtr]::Zero) { return }
    [void][JailNative.Job]::TerminateJobObject($Job, 0)
    [void][JailNative.Job]::CloseHandle($Job)
}

function Receive-ProcessOutput {
    # Returns a process's standard output lines, echoing them (and its standard error) unless
    # -Quiet. It stops once the process has exited and both pipes have been silent for two
    # seconds, rather than waiting for them to close: "devcontainer up" leaves a
    # "docker run" attached to the container, which inherits the pipes and keeps them open
    # for as long as the container runs.
    param([Diagnostics.Process] $Process, [switch] $Quiet)
    $lines = New-Object System.Collections.Generic.List[string]
    $streams = @(
        @{ Reader = $Process.StandardOutput; Pending = $null; Open = $true; IsError = $false }
        @{ Reader = $Process.StandardError; Pending = $null; Open = $true; IsError = $true }
    )
    $silence = $null
    while (@($streams | Where-Object { $_.Open }).Count -gt 0) {
        $received = $false
        foreach ($stream in $streams) {
            if (-not $stream.Open) { continue }
            if ($null -eq $stream.Pending) { $stream.Pending = $stream.Reader.ReadLineAsync() }
            if (-not $stream.Pending.Wait(50)) { continue }
            $line = $stream.Pending.Result
            $stream.Pending = $null
            $received = $true
            if ($null -eq $line) {
                $stream.Open = $false
            } elseif ($stream.IsError) {
                if (-not $Quiet) { [Console]::Error.WriteLine($line) }
            } else {
                $lines.Add($line)
                if (-not $Quiet) { Write-Host $line }
            }
        }
        if ($received) {
            $silence = $null
        } elseif ($Process.HasExited) {
            if ($null -eq $silence) {
                $silence = [Diagnostics.Stopwatch]::StartNew()
            } elseif ($silence.Elapsed.TotalSeconds -ge 2) {
                break
            }
        }
    }
    $Process.WaitForExit()
    return $lines.ToArray()
}

function Invoke-Test {
    param([string] $ProjectPath)
    if (-not (Invoke-Check -ProjectPath $ProjectPath)) {
        throw 'check failed, so the jail is not tested. Fix what it reports (or run init), then test again.'
    }
    if ($script:DryRun) {
        Write-Info 'What if: build and start the jail, then run verify-jail.sh inside it'
        return 0
    }
    if (-not (Test-DockerReady)) {
        throw 'Docker is not running. Start Docker Desktop (or run setup-host), then test again.'
    }
    $version = Invoke-DevContainerCli -Arguments @('--version') -Quiet
    Write-Step "Building and starting the jail (Dev Containers CLI $($version.Output | Select-Object -Last 1))"
    $up = Invoke-DevContainerCli -Arguments @(
        'up', '--workspace-folder', $ProjectPath, '--remove-existing-container')
    $outcome = $null
    foreach ($line in @($up.Output | Where-Object { $_ -match '^\s*\{.*"outcome"' })) {
        $outcome = $line | ConvertFrom-Json
    }
    if ($up.ExitCode -ne 0 -or -not $outcome -or $outcome.outcome -ne 'success') {
        throw 'The jail did not start; the messages above say why.'
    }
    Write-Info "container  $($outcome.containerId)"

    Write-Step 'Verifying the jail from inside'
    $verify = Invoke-DevContainerCli -Arguments @(
        'exec', '--workspace-folder', $ProjectPath, 'bash', '/usr/local/bin/verify-jail.sh')
    Write-Info ''
    if ($verify.ExitCode -eq 0) {
        Write-Info "test: the jail holds. Container $($outcome.containerId) is left running."
        return 0
    }
    Write-Info "test: the jail does NOT hold; see the FAIL lines above. Container $($outcome.containerId)."
    return 1
}

# ---------------------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------------------

function Invoke-Main {
    if ($Help -or -not $Command -or $Command -eq 'help') {
        $name = $Topic
        if ($Help -and $Command -and $Command -ne 'help') { $name = $Command }
        Show-Help -Name $name
        return 0
    }
    if (-not $script:CommandHelp.Contains($Command)) {
        [Console]::Error.WriteLine("jail: unknown command '$Command'.")
        Show-Help
        return 1
    }
    if ($Topic) {
        throw "Unexpected argument '$Topic'. See: jail.ps1 help $Command"
    }
    if (($Mount -or $AllowDomain) -and $Command -ne 'init') {
        throw '-Mount and -AllowDomain go with init only.'
    }
    if ($DisableSshAgent -and $Command -ne 'setup-host') {
        throw '-DisableSshAgent goes with setup-host only.'
    }
    switch ($Command) {
        'setup-host' {
            Invoke-SetupHost -DisableAgent:$DisableSshAgent
            return 0
        }
        'init' {
            $projectPath = Resolve-ProjectPath -Path $Project
            Invoke-Init -ProjectPath $projectPath -Mounts $Mount -Domains $AllowDomain -ForceReplace:$Force
            return 0
        }
        'check' {
            $projectPath = Resolve-ProjectPath -Path $Project
            if (Invoke-Check -ProjectPath $projectPath) { return 0 }
            return 1
        }
        'test' {
            $projectPath = Resolve-ProjectPath -Path $Project
            return (Invoke-Test -ProjectPath $projectPath)
        }
    }
    return 1
}

# Dot-sourcing (". .\jail.ps1") loads the functions without running a command; tests use it.
if ($MyInvocation.InvocationName -ne '.') {
    $exitCode = 1
    try {
        $exitCode = [int](Invoke-Main)
    } catch {
        [Console]::Error.WriteLine("jail: error: $($_.Exception.Message)")
        $exitCode = 1
    }
    exit $exitCode
}
