# How to install by hand

`jail.ps1 setup-host` does everything in this manual for you. Follow it by hand when you
cannot or prefer not to run the script: on a locked-down machine, for an audit, or to see
exactly what changes. Each step below does what `setup-host` does, and shows how to check it.

The manual has two parts:

- **[Section 1, per-user install](#1-per-user-install)**: **every person** who will use
  the jail does these steps **in their own Windows account**, from a normal PowerShell. They
  need no administrator rights, and they change only that person's profile.
- **[Section 2, per-machine install](#2-per-machine-install-administrator)**: an
  administrator does these steps **once per machine**, from an administrator PowerShell. They
  install what every user of the machine shares: WSL2 and Docker Desktop.

On a new machine, section 2 comes first: section 1 assumes WSL2 and Docker Desktop are
already installed. On a machine that is already prepared, a new user needs only section 1.

When both are done, go on with
[step 4 of the README, "Add the jail to the project"](README.md#4-add-the-jail-to-the-project).

If `winget` is not found in either section, install "App Installer" from the Microsoft
Store, or use the installers from the official sites listed under [Reference](#reference).

## 1. Per-user install

Run every command from a **normal** PowerShell (not "Run as administrator"), signed in as
the person who will use the jail. Everything here goes to the profile of the account that
runs it, so running it as another account sets up the wrong person.

### 1.1 Check that the machine is ready

```powershell
wsl --status
Test-Path "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
[Security.Principal.WindowsIdentity]::GetCurrent().Groups |
    ForEach-Object { $_.Translate([Security.Principal.NTAccount]).Value } |
    Select-String -SimpleMatch 'docker-users'
```

- `wsl --status` must succeed, and `Test-Path` must print `True`. If not, an administrator
  has to do [section 2](#2-per-machine-install-administrator) first.
- The last command must print a line. If it prints nothing, you are not in the
  `docker-users` group: ask an administrator for [step 2.3](#23-let-each-user-run-docker),
  then sign out of Windows and back in.

### 1.2 Install VS Code, if it is missing

`setup-host` looks for VS Code in the per-user and the per-machine install folders:

```powershell
Test-Path "$env:LOCALAPPDATA\Programs\Microsoft VS Code\Code.exe"
Test-Path "$env:ProgramFiles\Microsoft VS Code\Code.exe"
```

If both print `False`, install it for your account only:

```powershell
winget install --exact --id Microsoft.VisualStudioCode --scope user --silent `
    --accept-package-agreements --accept-source-agreements
```

Then open a new PowerShell window, so that the `code` command is on your PATH.

### 1.3 Install the Dev Containers extension

```powershell
code --list-extensions | Select-String -SimpleMatch 'ms-vscode-remote.remote-containers'
```

If that prints nothing, install it:

```powershell
code --install-extension ms-vscode-remote.remote-containers
```

`jail.ps1 test` uses the Dev Containers CLI that comes with this extension, so Windows needs
no Node.js. Check that it is there:

```powershell
Get-ChildItem "$HOME\.vscode\extensions\ms-vscode-remote.remote-containers-*" |
    ForEach-Object { Test-Path "$($_.FullName)\dist\spec-node\devContainersSpecCLI.js" }
```

It must print `True` at least once.

### 1.4 Stop VS Code from passing your credentials into containers

By default, VS Code passes your git configuration, git credentials, Docker logins and GitHub
CLI login into every container it opens. These six settings turn that off.

First back up your settings file, if you have one:

```powershell
$settings = "$env:APPDATA\Code\User\settings.json"
if (Test-Path $settings) { Copy-Item $settings "$settings.backup" }
```

Open the file in VS Code: Command Palette (`Ctrl+Shift+P`), **Preferences: Open User
Settings (JSON)**. Add these lines inside the outermost `{ }`, keeping everything already
there. If a key is already in the file, change its value rather than adding it twice.

```jsonc
"dev.containers.copyGitConfig": false,
"dev.containers.gitCredentialHelperConfigLocation": "none",
"dev.containers.dockerCredentialHelper": false,
"dev.containers.githubCLILoginWithToken": false,
"dev.containers.forwardWSLServices": false,
"remote.downloadExtensionsLocally": true
```

| Setting | What it stops or changes |
|---------|--------------------------|
| `dev.containers.copyGitConfig` | Your `.gitconfig` is not copied into the container. |
| `dev.containers.gitCredentialHelperConfigLocation` | No git credential helper is set up in the container, so git there cannot use your Windows credentials. |
| `dev.containers.dockerCredentialHelper` | Your Docker registry logins are not forwarded. |
| `dev.containers.githubCLILoginWithToken` | Your GitHub CLI (`gh`) login is not passed in. |
| `dev.containers.forwardWSLServices` | Agents running in WSL (SSH, GPG) are not forwarded. |
| `remote.downloadExtensionsLocally` | The VS Code window on Windows downloads extensions and copies them in, so the jail's firewall does not need to allow the marketplace. |

Save the file, then check that all six are there:

```powershell
Select-String -Path "$env:APPDATA\Code\User\settings.json" `
    -Pattern 'dev\.containers\.|remote\.downloadExtensionsLocally'
```

### 1.5 Make sure no SSH agent can be forwarded

VS Code forwards a running SSH agent into every container, and no setting turns this off.
Check the Windows ssh-agent service and your own environment:

```powershell
Get-Service -Name ssh-agent -ErrorAction SilentlyContinue | Select-Object Status, StartType
[Environment]::GetEnvironmentVariable('SSH_AUTH_SOCK', 'User')
```

- The service is safe if it is missing, or both `Stopped` and `Disabled`. Otherwise, ask an
  administrator for [step 2.4](#24-turn-off-the-windows-ssh-agent-service), or stop the
  service yourself while you work in the jail.
- The variable must print nothing. If it prints a path, remove it from your environment,
  then open a new PowerShell window:

  ```powershell
  [Environment]::SetEnvironmentVariable('SSH_AUTH_SOCK', $null, 'User')
  ```

### 1.6 Start Docker Desktop

```powershell
docker info --format '{{.ServerVersion}}'
```

If that prints an error instead of a version number, start Docker Desktop and run the
command again once it is up (the first start can take a minute):

```powershell
Start-Process "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
```

### 1.7 Check your work

If you have `jail.ps1`, preview `setup-host`. After a complete manual install it finds
everything already in place and has nothing left to do:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\jail.ps1 setup-host -WhatIf
```

## 2. Per-machine install (administrator)

Do these steps **once per machine**, from an **administrator** PowerShell: right-click
PowerShell in the Start menu and choose **Run as administrator**. They affect every user of
the machine.

### 2.1 Turn on WSL2

Docker Desktop runs its Linux virtual machine on WSL2. It brings its own Linux, so you do not
need to install a distribution.

```powershell
wsl --status
```

If that fails, install WSL2, restart Windows, then check again:

```powershell
wsl --install --no-distribution
Restart-Computer
```

### 2.2 Install Docker Desktop

```powershell
Test-Path "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
```

If that prints `False`, install it:

```powershell
winget install --exact --id Docker.DockerDesktop --silent `
    --accept-package-agreements --accept-source-agreements
```

Keep the default "Use WSL 2 instead of Hyper-V". If the installer asks you to sign out or
restart, do so.

### 2.3 Let each user run Docker

Docker Desktop adds only the account that installed it to the `docker-users` group. Every
other account that will use the jail must be added:

```powershell
Get-LocalGroupMember -Group docker-users
Add-LocalGroupMember -Group docker-users -Member 'COMPUTER\username'
```

Use `COMPUTER\username` for a local account or `DOMAIN\username` for a domain account. Each
user can print theirs with `"$env:USERDOMAIN\$env:USERNAME"`. The user must sign out of
Windows and back in before it takes effect.

### 2.4 Turn off the Windows ssh-agent service

This is what `setup-host -DisableSshAgent` does. With the service off, VS Code has no agent
to forward, so no container can use your SSH keys.

```powershell
Stop-Service -Name ssh-agent -Force
Set-Service -Name ssh-agent -StartupType Disabled
Get-Service -Name ssh-agent | Select-Object Status, StartType
```

The last command must print `Stopped` and `Disabled`. Nobody on this machine can then use
the Windows SSH agent; `ssh` and `git` ask for the key's passphrase instead. If someone
needs the agent, leave the service as it is, and have them stop it while they work in the
jail.

Also check that no agent is set for the whole machine:

```powershell
[Environment]::GetEnvironmentVariable('SSH_AUTH_SOCK', 'Machine')
```

If that prints a path, remove it:

```powershell
[Environment]::SetEnvironmentVariable('SSH_AUTH_SOCK', $null, 'Machine')
```

### 2.5 Optional: install VS Code for every user

Instead of each user installing VS Code in [step 1.2](#12-install-vs-code-if-it-is-missing),
install it once for the whole machine:

```powershell
winget install --exact --id Microsoft.VisualStudioCode --scope machine --silent `
    --accept-package-agreements --accept-source-agreements
```

Each user still does steps 1.3 to 1.6, which configure their own profile.

## Reference

Official documentation for each tool these steps use.

**Windows**

- [Install WSL](https://learn.microsoft.com/en-us/windows/wsl/install)
- [winget, the Windows Package Manager](https://learn.microsoft.com/en-us/windows/package-manager/winget/)
- [OpenSSH key management and the ssh-agent service](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement)
- PowerShell: [execution policies](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies),
  [`Add-LocalGroupMember`](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.localaccounts/add-localgroupmember),
  [`Set-Service`](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.management/set-service)

**Docker Desktop**

- [Install Docker Desktop on Windows](https://docs.docker.com/desktop/setup/install/windows-install/)
  (including the `docker-users` group)
- [Docker Desktop WSL 2 backend](https://docs.docker.com/desktop/features/wsl/)

**VS Code and Dev Containers**

- [VS Code on Windows](https://code.visualstudio.com/docs/setup/windows)
- [User and workspace settings](https://code.visualstudio.com/docs/configure/settings)
- [Extension Marketplace](https://code.visualstudio.com/docs/configure/extensions/extension-marketplace)
- [Developing inside a container](https://code.visualstudio.com/docs/devcontainers/containers)
- [Sharing git credentials with your container](https://code.visualstudio.com/remote/advancedcontainers/sharing-git-credentials)
  (what the settings in step 1.4 turn off)
- [Development Containers specification](https://containers.dev/) and the
  [Dev Containers CLI](https://github.com/devcontainers/cli)

**Claude Code**

- [Claude Code overview](https://code.claude.com/docs/en/overview)
- [Claude Code in a development container](https://code.claude.com/docs/en/devcontainer)

**Inside the jail**

- [iptables](https://www.netfilter.org/projects/iptables/) and
  [ipset](https://ipset.netfilter.org/), the allow-list firewall
- [uv](https://docs.astral.sh/uv/), the Python package manager

**Verifying a download**

- [`gh attestation verify`](https://cli.github.com/manual/gh_attestation_verify)
