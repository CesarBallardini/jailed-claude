# jailed-claude

[![CI](https://github.com/CesarBallardini/jailed-claude/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/CesarBallardini/jailed-claude/actions/workflows/ci.yml?query=branch%3Amain)
[![Release](https://github.com/CesarBallardini/jailed-claude/actions/workflows/release.yml/badge.svg)](https://github.com/CesarBallardini/jailed-claude/actions/workflows/release.yml)
[![Latest release](https://img.shields.io/github/v/release/CesarBallardini/jailed-claude?sort=semver)](https://github.com/CesarBallardini/jailed-claude/releases/latest)

Run Claude Code and VS Code on Windows inside a jail that can see **only the folders you mount
on purpose** and reach **only the network hosts you allow**.

> **Status:** in development. The instructions below describe the first release, `v0.1.0`,
> which is not published yet.

## Download

You need one file, `jail.ps1`, saved into your project's folder:

- **[Download `jail.ps1` (latest release)](https://github.com/CesarBallardini/jailed-claude/releases/latest/download/jail.ps1)**
  and its checksum,
  [`jail.ps1.sha256`](https://github.com/CesarBallardini/jailed-claude/releases/latest/download/jail.ps1.sha256).
- A specific version, for repeatable setups:
  `https://github.com/CesarBallardini/jailed-claude/releases/download/v<version>/jail.ps1`.
  All versions are on the [releases page](https://github.com/CesarBallardini/jailed-claude/releases).

Then follow [Add a jailed Claude to your project](#add-a-jailed-claude-to-your-project): step 1
downloads and verifies the file from PowerShell.

## Goal

An agent working in your project should be able to read and change that project, and nothing
else on your machine. In particular it should not be able to:

- read or change files outside the project folder (your home folder, other repositories,
  `C:\`);
- use your credentials: GitHub token, SSH keys, Docker login;
- send data to arbitrary hosts on the internet, or reach your own machine over the network;
- widen its own jail, by editing the jail's configuration or planting a git hook that runs
  on Windows.

You get all of this from **one downloaded script**, `jail.ps1`. Nobody needs to clone this
repository: it exists to build, test and publish that script.

## How it works

```mermaid
flowchart LR
    subgraph host["Windows host"]
        ui["VS Code window<br/>(UI only)"]
        term["Windows terminal<br/>git commit, git push"]
        project[("project folder")]
        extra[("extra folders<br/>(only those you declare)")]
    end

    subgraph vm["Docker Desktop (WSL2 VM)"]
        subgraph jail["jail container: user node, no Docker socket"]
            server["VS Code server, extensions, terminals<br/>claude, git, python + uv, docker CLI"]
            ws["/workspace<br/>read-write"]
            ro["/workspace/.devcontainer<br/>/workspace/.git<br/>read-only"]
            mnt["/mnt/extra/...<br/>read-only unless :rw"]
            cfg["~/.claude"]
            fw{{"firewall<br/>default DROP"}}
        end
        volume[("volume claude-config-(project hash)<br/>one per project")]
    end

    allowed(["allow-list: Anthropic, GitHub,<br/>npm, PyPI, hosts you add"])

    ui -- "Dev Containers extension" --> server
    term --> project
    project -- "bind" --> ws
    project -- "read-only binds" --> ro
    extra -. "bind" .-> mnt
    volume --- cfg
    server --> fw --> allowed
```

- The VS Code **window** stays on Windows; it only draws the screen. Everything that touches
  your files (the VS Code server, extensions, terminals, git, Claude Code) runs in a Docker
  container.
- The container mounts your project at `/workspace`, and nothing else unless you list it.
- `.devcontainer/` (the jail's own configuration) and `.git/` are mounted **read-only** inside
  the jail, so the agent can change neither its jail nor your git hooks.
- A firewall inside the container refuses all outbound traffic except to an allow-list:
  Anthropic (API and login), GitHub, npm, PyPI, and any host you add. DNS goes only to
  Docker's resolver, IPv6 is closed, and your own machine is unreachable except for that
  resolver's DNS port. VS Code
  extensions are downloaded by the VS Code window on Windows and copied in, so the
  marketplace does not need to be on the list. Claude Code's telemetry is turned off.
- Your GitHub token and SSH agent are not forwarded into the container. You commit and push
  from a Windows terminal.
- Each project has its own Claude Code login and history, in a Docker volume. The generated
  `devcontainer.json` is the same in every project, but its volume name,
  `claude-config-${devcontainerId}`, is filled in with a hash of the project's folder, so
  every project gets a volume of its own at the same path, `~/.claude`.

### What it does not protect

- Anything **inside** your project folder is visible to the agent. Keep secrets (`.env`
  files, keys) out of it, or out of the jail.
- An exploit that escapes Docker Desktop's virtual machine is out of scope.
- Hosts on the allow-list are reachable on purpose. An agent can send data to them, for
  example to a GitHub repository it can push to. Add hosts sparingly.
- DNS queries pass through Docker's resolver to the internet, so a determined agent could
  leak small amounts of data inside DNS names.
- The allow-list is resolved to addresses when the container starts. A host whose
  addresses change (a CDN) may need a container restart.

## Tools used

| Tool | Role |
|------|------|
| [Docker Desktop](https://www.docker.com/products/docker-desktop/) on WSL2 | Runs the jail container. Works on Windows 11 Home, which has no Windows Sandbox or Hyper-V. |
| [VS Code](https://code.visualstudio.com/) + [Dev Containers](https://marketplace.visualstudio.com/items?itemName=ms-vscode-remote.remote-containers) | Editor window on Windows, editor backend in the jail. |
| [Dev Containers CLI](https://github.com/devcontainers/cli) | Builds, starts and tests the jail from the command line. `jail.ps1` uses the copy bundled with the VS Code extension, so Windows needs no Node.js. |
| [Claude Code](https://docs.anthropic.com/en/docs/claude-code) | The agent being jailed, installed inside the container only. |
| `iptables` + `ipset` | The allow-list firewall inside the container. |
| PowerShell 5.1 | `jail.ps1` itself; runs on any Windows 10/11 without extra modules. |
| `winget` | Installs Docker Desktop and VS Code when they are missing. |
| [Pester](https://pester.dev/), [PSScriptAnalyzer](https://github.com/PowerShell/PSScriptAnalyzer), [ShellCheck](https://www.shellcheck.net/) | Tests and linting for this repository. |
| GitHub Actions, Releases, artifact attestations | Test every change, publish `jail.ps1`, and let you verify a download was built here. |

## Add a jailed Claude to your project

Requirements: Windows 10 or 11 with WSL2, an internet connection, and administrator rights the
first time (to install Docker Desktop, if you do not have it).

Run every command in a PowerShell window, from your project's folder.

### 1. Download the script and verify it

Pin a version, so every machine gets the same script (see the
[releases page](https://github.com/CesarBallardini/jailed-claude/releases) for the newest):

```powershell
cd C:\path\to\your\project

$v    = '0.1.0'
$base = "https://github.com/CesarBallardini/jailed-claude/releases/download/v$v"
Invoke-WebRequest "$base/jail.ps1"        -OutFile jail.ps1
Invoke-WebRequest "$base/jail.ps1.sha256" -OutFile jail.ps1.sha256

# The download is complete and uncorrupted:
$expected = (Get-Content jail.ps1.sha256 -Raw).Split()[0]
if ((Get-FileHash jail.ps1 -Algorithm SHA256).Hash -ne $expected) { throw 'Hash mismatch' }

# It was built by this repository's release workflow (needs the GitHub CLI, `gh`):
gh attestation verify jail.ps1 --repo CesarBallardini/jailed-claude
```

The hash file comes from the same place as the script, so it only proves the download is
intact. The attestation proves who built it. Also compare the hash with the one in the
release notes.

### 2. Read the help

A downloaded script is blocked by PowerShell's execution policy, so each command below runs it
with `-ExecutionPolicy Bypass` for that one call only.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\jail.ps1 help
```

`help` walks through these same steps. `help <command>` explains one command in detail.

### 3. Set up the host (once per machine)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\jail.ps1 setup-host -WhatIf   # preview
powershell -NoProfile -ExecutionPolicy Bypass -File .\jail.ps1 setup-host
```

This command:

- installs Docker Desktop and VS Code **only if they are missing**; programs already
  installed are left as they are;
- installs the Dev Containers extension if it is missing;
- adds six keys to your VS Code `settings.json`, after backing it up and keeping your
  comments and formatting: no git credentials, git config, Docker login or GitHub CLI token
  forwarded into containers, no WSL agents forwarded, and extensions downloaded on Windows;
- warns if an SSH agent could be forwarded into the jail;
- starts Docker Desktop if it is not running.

Running it again changes nothing.

Run it from a **normal** PowerShell, not "Run as administrator". The settings, the extension
and VS Code go to the profile of the account that runs it, and `setup-host` warns when that
is not the account signed in to the desktop. Expect a Windows (UAC) prompt only if Docker
Desktop has to be installed. Only `-DisableSshAgent` needs an administrator PowerShell; the
other commands never do.

To do all of this by hand instead, for example on a locked-down machine, follow
[how-to-manual-install.md](how-to-manual-install.md).

### 4. Add the jail to the project

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\jail.ps1 init
```

This writes `.devcontainer/` into your project and moves the script to
`.devcontainer\jail.ps1`, where the jail cannot change it. From now on, run the script from
there.

To give the jail an extra folder (read-only unless you add `:rw`) or an extra host:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .devcontainer\jail.ps1 init `
    -Mount 'C:\data\fixtures' -AllowDomain 'proxy.golang.org'
```

Each of `-Mount` and `-AllowDomain` takes one value per run; run `init` again to add
another. Everything is kept in `.devcontainer\jail.config.json`. A writable mount may not
contain the project, since that would make the jail's own files writable.

### 5. Test the jail

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .devcontainer\jail.ps1 test
```

This builds and starts the jail and runs a set of checks inside it: only the project is
mounted, the configuration is read-only, no credential is reachable, and the firewall blocks
what it should. Every line must say `PASS`.

### 6. Open the project in the jail

1. Open the project folder in VS Code.
2. Run **Dev Containers: Reopen in Container** from the Command Palette (`Ctrl+Shift+P`).
3. In VS Code's terminal (now inside the jail), run `claude` and log in. Each project asks
   for its own login once.

Claude Code keeps its permission prompts. To run a session without them, relying on the jail
instead, type `yolo` (an alias for `claude --dangerously-skip-permissions`).

### 7. Commit

Commit `.devcontainer/` with your project if you want teammates to get the same jail. It
carries its own `.gitattributes`, so its files keep LF line endings on any machine.

## Daily use

- **Commit and push from a Windows terminal**, not from inside the jail. The jail has no
  GitHub credentials, and its `.git` is read-only.
- **Before "Rebuild Container"**, run `.devcontainer\jail.ps1 check`. It confirms that every
  jail file still matches what the script generates, and fails on any change.
- **Review the agent's changes** before you commit them, as you would any contribution.

## Change or upgrade the jail

- **Change it:** edit `.devcontainer\jail.config.json` (extra mounts and hosts), or pass
  `-Mount`/`-AllowDomain`, and run `init` again. Then rebuild the container.
- **Upgrade it:** download a newer `jail.ps1` as in step 1, run it with `init -Force`, then
  rebuild the container.

## Commands

| Command | What it does |
|---------|--------------|
| `help [<command>]` | Step-by-step instructions, or details of one command. Changes nothing. |
| `setup-host [-DisableSshAgent]` | Installs what is missing and secures VS Code's container settings. Once per machine. |
| `init [-Mount <path>[:rw]] [-AllowDomain <host>] [-Force]` | Writes or updates the jail in the project. |
| `check` | Fails if any jail file differs from what the script generates. |
| `test` | Builds and starts the jail, then verifies it from inside. |

Every command can be run again safely and accepts `-WhatIf` to preview its changes.

## Working on this repository

```
src/jail.ps1                  the script's code
src/template/.devcontainer/   the jail files the script embeds
build/build.ps1               builds dist/jail.ps1 and its .sha256
tests/                        Pester tests and the local end-to-end test
.github/workflows/            CI on every push; release on a v* tag
```

- Every file uses LF line endings; a carriage return anywhere fails the build and CI.
- `build/build.ps1 -Version <x.y.z>` builds the script; the same source always gives the same
  bytes, on Windows PowerShell 5.1, PowerShell 7 and Linux alike.
- `pwsh tests/Install-TestTools.ps1` saves the pinned Pester and PSScriptAnalyzer into
  `.tools/` (git-ignored), once.
- `tests/Invoke-Tests.ps1` builds the script and runs the Pester tests, PSScriptAnalyzer and
  ShellCheck. Run it with both `powershell` and `pwsh`.
- `tests/Invoke-LocalTest.ps1` runs the end-to-end test against throwaway projects on a
  machine with Docker Desktop, then removes what it created.
- CI runs the PowerShell tests on Windows and the container tests on Linux. A tag `vX.Y.Z`
  publishes a release once both pass.
