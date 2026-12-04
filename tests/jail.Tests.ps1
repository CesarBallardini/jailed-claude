# Pester 5 tests for the built jail.ps1. Run them with tests/Invoke-Tests.ps1, which builds
# the script first and points $env:JAIL_UNDER_TEST at it.

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
}

Describe 'help' {
    BeforeAll {
        $script:Commands = @('help', 'setup-host', 'init', 'check', 'test')
    }

    It 'prints the step-by-step overview for <Label>' -ForEach @(
        @{ Label = 'help'; Arguments = @('help') }
        @{ Label = 'no command'; Arguments = @() }
        @{ Label = '-Help'; Arguments = @('-Help') }
    ) {
        $result = Invoke-Jail -Arguments $Arguments
        $result.ExitCode | Should -Be 0
        foreach ($step in 1..7) { $result.Output | Should -Match "Step $step\." }
        foreach ($name in $script:Commands) { $result.Output | Should -Match ([regex]::Escape("    $name ")) }
    }

    It 'shows the details of every command' -ForEach @(
        @{ Name = 'help' }, @{ Name = 'setup-host' }, @{ Name = 'init' }, @{ Name = 'check' }, @{ Name = 'test' }
    ) {
        $result = Invoke-Jail -Arguments @('help', $Name)
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'Usage: '
        $result.Output | Should -Match 'Example'
    }

    It 'shows the details of a command given with -Help' {
        $result = Invoke-Jail -Arguments @('init', '-Help')
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'Usage: .* init'
    }

    It 'fails on an unknown command, then shows the overview' {
        $result = Invoke-Jail -Arguments @('frobnicate')
        $result.ExitCode | Should -Be 1
        $result.Error | Should -Match "unknown command 'frobnicate'"
        $result.Output | Should -Match 'Step 1\.'
    }

    It 'fails on help for an unknown command' {
        $result = Invoke-Jail -Arguments @('help', 'frobnicate')
        $result.ExitCode | Should -Be 1
        $result.Error | Should -Match "No help for 'frobnicate'"
    }

    It 'writes nothing to disk' {
        $project = New-TestProject
        $result = Invoke-Jail -Arguments @('help') -WorkingDirectory $project
        $result.ExitCode | Should -Be 0
        @(Get-ChildItem -LiteralPath $project -Force).Count | Should -Be 0
    }

    It 'keeps every line within 100 columns' {
        $texts = @((Invoke-Jail -Arguments @('help')).Output)
        foreach ($name in $script:Commands) { $texts += (Invoke-Jail -Arguments @('help', $name)).Output }
        foreach ($text in $texts) {
            foreach ($line in ($text -split "`r?`n")) {
                $line.Length | Should -BeLessOrEqual 100 -Because "this line is too wide: $line"
            }
        }
    }

    It 'has a help entry for every command the dispatcher accepts, and no other' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:JailPath, [ref]$tokens, [ref]$errors)
        $main = $ast.Find({ param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-Main'
            }, $true)
        $switch = $main.Find({ param($node) $node -is [System.Management.Automation.Language.SwitchStatementAst] }, $true)
        $dispatched = @($switch.Clauses | ForEach-Object { $_.Item1.Value }) + @('help')
        @($dispatched | Sort-Object) | Should -Be @($script:Commands | Sort-Object)
    }

    It 'names the moved script once it runs from .devcontainer' {
        $project = New-InitializedProject
        $result = Invoke-Jail -Script (Get-JailFile -Project $project -Name 'jail.ps1') -Arguments @('help', 'check')
        $result.Output | Should -Match ([regex]::Escape('Usage: .devcontainer\jail.ps1 check'))
    }
}

Describe 'init' {
    It 'writes every jail file, with LF line endings and no BOM' {
        $project = New-TestProject -Git
        $result = Invoke-Jail -Arguments @('init', '-Project', $project)
        $result.ExitCode | Should -Be 0 -Because $result.All
        foreach ($name in $script:JailFileNames) {
            $path = Get-JailFile -Project $project -Name $name
            $path | Should -Exist
            Get-CarriageReturnCount -Path $path | Should -Be 0 -Because "$name must use LF"
            $bytes = [IO.File]::ReadAllBytes($path)
            ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) |
                Should -BeFalse -Because "$name must not start with a BOM"
        }
        @(Get-ChildItem -LiteralPath (Join-Path $project '.devcontainer') -Force).Count |
            Should -Be $script:JailFileNames.Count
    }

    It 'installs a byte-identical copy of itself' {
        $project = New-InitializedProject
        (Get-FileHash -LiteralPath (Get-JailFile -Project $project -Name 'jail.ps1')).Hash |
            Should -Be (Get-FileHash -LiteralPath $script:JailPath).Hash
    }

    It 'writes the default configuration' {
        $project = New-InitializedProject
        $config = Get-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') | ConvertFrom-Json
        @($config.mounts).Count | Should -Be 0
        @($config.allowDomains).Count | Should -Be 0
        $config.jailVersion | Should -Not -BeNullOrEmpty
    }

    It 'changes nothing when run again' {
        $project = New-InitializedProject -Git
        $before = Get-JailFolderSnapshot -Project $project
        $result = Invoke-Jail -Arguments @('init', '-Project', $project)
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'The jail is up to date\.'
        $result.Output | Should -Not -Match '(created|updated|installed)  '
        $after = Get-JailFolderSnapshot -Project $project
        foreach ($name in $before.Keys) { $after[$name] | Should -Be $before[$name] }
    }

    It 'changes nothing when run again from the installed copy' {
        $project = New-InitializedProject
        $result = Invoke-Jail -Script (Get-JailFile -Project $project -Name 'jail.ps1') -Arguments @('init')
        $result.ExitCode | Should -Be 0 -Because $result.All
        $result.Output | Should -Match 'running from it'
        $result.Output | Should -Match 'The jail is up to date\.'
    }

    It 'uses the current folder when -Project is not given' {
        $project = New-TestProject
        $result = Invoke-Jail -Arguments @('init') -WorkingDirectory $project
        $result.ExitCode | Should -Be 0
        Get-JailFile -Project $project -Name 'devcontainer.json' | Should -Exist
    }

    It 'mounts .git read-only only when the project has one' {
        $withGit = New-InitializedProject -Git
        $withoutGit = New-InitializedProject
        Get-FileText -Path (Get-JailFile -Project $withGit -Name 'devcontainer.json') |
            Should -Match ([regex]::Escape('target=/workspace/.git,type=bind,readonly'))
        Get-FileText -Path (Get-JailFile -Project $withoutGit -Name 'devcontainer.json') |
            Should -Not -Match 'target=/workspace/\.git'
    }

    It 'always mounts .devcontainer read-only' {
        $project = New-InitializedProject
        Get-FileText -Path (Get-JailFile -Project $project -Name 'devcontainer.json') |
            Should -Match ([regex]::Escape('target=/workspace/.devcontainer,type=bind,readonly'))
    }

    It 'says when the project has no .git' {
        $project = New-TestProject
        (Invoke-Jail -Arguments @('init', '-Project', $project)).Output | Should -Match 'no \.git folder'
    }

    It 'refuses a .devcontainer it did not write, and leaves it alone' {
        $project = New-TestProject
        $foreign = Join-Path $project '.devcontainer/devcontainer.json'
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $foreign))
        Set-FileText -Path $foreign -Text "{ `"name`": `"mine`" }`n"
        $result = Invoke-Jail -Arguments @('init', '-Project', $project)
        $result.ExitCode | Should -Be 1
        $result.Error | Should -Match 'did not write'
        Get-FileText -Path $foreign | Should -Be "{ `"name`": `"mine`" }`n"
        @(Get-ChildItem -LiteralPath (Split-Path -Parent $foreign) -Force).Count | Should -Be 1
    }

    It 'accepts a .devcontainer that holds only a downloaded jail.ps1' {
        $project = New-TestProject
        $folder = Join-Path $project '.devcontainer'
        [void][IO.Directory]::CreateDirectory($folder)
        Copy-Item -LiteralPath $script:JailPath -Destination (Join-Path $folder 'jail.ps1')
        $result = Invoke-Jail -Script (Join-Path $folder 'jail.ps1') -Arguments @('init')
        $result.ExitCode | Should -Be 0 -Because $result.All
        Get-JailFile -Project $project -Name 'devcontainer.json' | Should -Exist
    }

    It 'previews without writing anything under -WhatIf' {
        $project = New-TestProject
        $result = Invoke-Jail -Arguments @('init', '-Project', $project, '-WhatIf')
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'What if: created    devcontainer\.json'
        @(Get-ChildItem -LiteralPath $project -Force).Count | Should -Be 0
    }

    It 'fails on a project folder that does not exist' {
        $result = Invoke-Jail -Arguments @('init', '-Project', (Join-Path $TestDrive 'no-such-folder'))
        $result.ExitCode | Should -Be 1
        $result.Error | Should -Match 'Project folder not found'
    }

    Context 'moving the script' {
        It 'removes a copy run from inside the project, with its .sha256' {
            $project = New-TestProject
            $download = Join-Path $project 'jail.ps1'
            Copy-Item -LiteralPath $script:JailPath -Destination $download
            Set-FileText -Path "$download.sha256" -Text "abc  jail.ps1`n"
            $result = Invoke-Jail -Script $download -Arguments @('init') -WorkingDirectory $project
            $result.ExitCode | Should -Be 0 -Because $result.All
            $download | Should -Not -Exist
            "$download.sha256" | Should -Not -Exist
            Get-JailFile -Project $project -Name 'jail.ps1' | Should -Exist
        }

        It 'leaves a copy that lives outside the project' {
            $project = New-TestProject
            $outside = Join-Path (New-TestProject) 'jail.ps1'
            Copy-Item -LiteralPath $script:JailPath -Destination $outside
            $result = Invoke-Jail -Script $outside -Arguments @('init', '-Project', $project)
            $result.ExitCode | Should -Be 0
            $outside | Should -Exist
        }
    }

    Context 'upgrading' {
        It 'refuses to replace a different jail.ps1 without -Force' {
            $project = New-InitializedProject
            $installed = Get-JailFile -Project $project -Name 'jail.ps1'
            $before = (Get-FileHash -LiteralPath $installed).Hash
            $newer = Copy-JailWithVersion -Destination (Join-Path (New-TestProject) 'jail.ps1') -Version '99.0.0'
            $result = Invoke-Jail -Script $newer -Arguments @('init', '-Project', $project)
            $result.ExitCode | Should -Be 1
            $result.Error | Should -Match 'different jail\.ps1'
            $result.Error | Should -Match '-Force'
            (Get-FileHash -LiteralPath $installed).Hash | Should -Be $before
        }

        It 'replaces it with -Force, and records the new version' {
            $project = New-InitializedProject
            $newer = Copy-JailWithVersion -Destination (Join-Path (New-TestProject) 'jail.ps1') -Version '99.0.0'
            $result = Invoke-Jail -Script $newer -Arguments @('init', '-Project', $project, '-Force')
            $result.ExitCode | Should -Be 0 -Because $result.All
            (Get-FileHash -LiteralPath (Get-JailFile -Project $project -Name 'jail.ps1')).Hash |
                Should -Be (Get-FileHash -LiteralPath $newer).Hash
            (Get-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') | ConvertFrom-Json).jailVersion |
                Should -Be '99.0.0'
        }
    }

    Context '-Mount' {
        It 'adds a read-only mount by default' {
            $extra = New-TestProject -Name 'Fixture Data'
            $project = New-InitializedProject -InitArguments @('-Mount', $extra)
            $config = Get-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') | ConvertFrom-Json
            $config.mounts[0].target | Should -Be '/mnt/extra/fixture-data'
            $config.mounts[0].readonly | Should -BeTrue
            $config.mounts[0].source | Should -Be ($extra -replace '\\', '/')
            Get-FileText -Path (Get-JailFile -Project $project -Name 'devcontainer.json') |
                Should -Match ([regex]::Escape("target=/mnt/extra/fixture-data,type=bind,readonly`""))
        }

        It 'adds a writable mount with :rw' {
            $extra = New-TestProject -Name 'scratch'
            $project = New-InitializedProject -InitArguments @('-Mount', "${extra}:rw")
            $config = Get-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') | ConvertFrom-Json
            $config.mounts[0].readonly | Should -BeFalse
            Get-FileText -Path (Get-JailFile -Project $project -Name 'devcontainer.json') |
                Should -Match ([regex]::Escape("target=/mnt/extra/scratch,type=bind`""))
        }

        It 'updates the same folder instead of adding it twice' {
            $extra = New-TestProject -Name 'shared'
            $project = New-InitializedProject -InitArguments @('-Mount', $extra)
            $result = Invoke-Jail -Arguments @('init', '-Project', $project, '-Mount', "${extra}:rw")
            $result.ExitCode | Should -Be 0
            $config = Get-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') | ConvertFrom-Json
            @($config.mounts).Count | Should -Be 1
            $config.mounts[0].readonly | Should -BeFalse
        }

        It 'gives two folders with the same name different targets' {
            $first = New-TestProject -Name 'a'
            $second = New-TestProject -Name 'b'
            $firstData = Join-Path $first 'data'
            $secondData = Join-Path $second 'data'
            [void][IO.Directory]::CreateDirectory($firstData)
            [void][IO.Directory]::CreateDirectory($secondData)
            $project = New-InitializedProject -InitArguments @('-Mount', $firstData)
            (Invoke-Jail -Arguments @('init', '-Project', $project, '-Mount', $secondData)).ExitCode | Should -Be 0
            $config = Get-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') | ConvertFrom-Json
            @($config.mounts | ForEach-Object { $_.target }) | Should -Be @('/mnt/extra/data', '/mnt/extra/data-2')
        }

        It 'fails on a folder that does not exist' {
            $project = New-TestProject
            $result = Invoke-Jail -Arguments @('init', '-Project', $project, '-Mount', (Join-Path $TestDrive 'missing'))
            $result.ExitCode | Should -Be 1
            $result.Error | Should -Match 'folder not found'
            Join-Path $project '.devcontainer' | Should -Not -Exist
        }

        It 'refuses a writable mount that contains the project' {
            $parent = New-TestProject
            $project = Join-Path $parent 'child'
            [void][IO.Directory]::CreateDirectory($project)
            $result = Invoke-Jail -Arguments @('init', '-Project', $project, '-Mount', "${parent}:rw")
            $result.ExitCode | Should -Be 1
            $result.Error | Should -Match 'contains the project'
        }

        It 'accepts a read-only mount that contains the project' {
            $parent = New-TestProject
            $project = Join-Path $parent 'child'
            [void][IO.Directory]::CreateDirectory($project)
            (Invoke-Jail -Arguments @('init', '-Project', $project, '-Mount', $parent)).ExitCode | Should -Be 0
        }

        It 'does not mistake a sibling with a longer name for the parent' {
            $root = New-TestProject
            $project = Join-Path $root 'app'
            $sibling = Join-Path $root 'app-data'
            [void][IO.Directory]::CreateDirectory($project)
            [void][IO.Directory]::CreateDirectory($sibling)
            (Invoke-Jail -Arguments @('init', '-Project', $project, '-Mount', "${sibling}:rw")).ExitCode | Should -Be 0
        }

        It 'is accepted by init only' {
            $project = New-InitializedProject
            $result = Invoke-Jail -Arguments @('check', '-Project', $project, '-Mount', $project)
            $result.ExitCode | Should -Be 1
            $result.Error | Should -Match 'init only'
        }
    }

    Context '-AllowDomain' {
        It 'adds a host in lower case, once' {
            $project = New-InitializedProject -InitArguments @('-AllowDomain', 'Proxy.Golang.org')
            $result = Invoke-Jail -Arguments @('init', '-Project', $project, '-AllowDomain', 'proxy.golang.org')
            $result.ExitCode | Should -Be 0
            $config = Get-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') | ConvertFrom-Json
            @($config.allowDomains) | Should -Be @('proxy.golang.org')
            Get-FileText -Path (Get-JailFile -Project $project -Name 'allowed-domains.txt') |
                Should -Match "(?m)^proxy\.golang\.org`$"
        }

        It 'refuses <Domain>' -ForEach @(
            @{ Domain = '*.example.org' }
            @{ Domain = 'https://example.org' }
            @{ Domain = 'localhost' }
            @{ Domain = 'example.org/path' }
            @{ Domain = '-bad.example.org' }
        ) {
            $project = New-TestProject
            $result = Invoke-Jail -Arguments @('init', '-Project', $project, '-AllowDomain', $Domain)
            $result.ExitCode | Should -Be 1
            $result.Error | Should -Match 'not a host name'
        }
    }

    Context 'jail.config.json edited by hand' {
        It 'rewrites it in the normal layout and applies it' {
            $project = New-InitializedProject
            Set-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') `
                -Text '{"jailVersion":"0.0.1","mounts":[],"allowDomains":["crates.io"]}'
            $result = Invoke-Jail -Arguments @('init', '-Project', $project)
            $result.ExitCode | Should -Be 0 -Because $result.All
            $result.Output | Should -Match 'updated    jail\.config\.json'
            Get-FileText -Path (Get-JailFile -Project $project -Name 'allowed-domains.txt') | Should -Match 'crates\.io'
            (Invoke-Jail -Arguments @('check', '-Project', $project)).ExitCode | Should -Be 0
        }

        It 'refuses <Label>' -ForEach @(
            @{ Label = 'a target over the jail''s own files'; Expected = 'must look like /mnt/extra'
                Config = '{"mounts":[{"source":"/tmp","target":"/workspace/.devcontainer","readonly":false}]}' }
            @{ Label = 'a relative source'; Expected = 'not an absolute path'
                Config = '{"mounts":[{"source":"data","target":"/mnt/extra/data","readonly":true}]}' }
            @{ Label = 'a source with a comma'; Expected = 'comma'
                Config = '{"mounts":[{"source":"/tmp/a,b","target":"/mnt/extra/a","readonly":true}]}' }
            @{ Label = 'a target used twice'; Expected = 'used twice'
                Config = '{"mounts":[{"source":"/a","target":"/mnt/extra/x","readonly":true},{"source":"/b","target":"/mnt/extra/x","readonly":true}]}' }
            @{ Label = 'a mount without readonly'; Expected = 'needs source, target and readonly'
                Config = '{"mounts":[{"source":"/a","target":"/mnt/extra/a"}]}' }
            @{ Label = 'an upper-case host'; Expected = 'not a lowercase host name'
                Config = '{"allowDomains":["Example.org"]}' }
            @{ Label = 'invalid JSON'; Expected = 'as JSON'
                Config = '{"mounts": [' }
        ) {
            $project = New-InitializedProject
            Set-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') -Text $Config
            foreach ($command in 'init', 'check') {
                $result = Invoke-Jail -Arguments @($command, '-Project', $project)
                $result.ExitCode | Should -Be 1 -Because "$command must refuse it"
                $result.Error | Should -Match $Expected
            }
        }

        It 'refuses a writable mount of the project written by hand' {
            $project = New-InitializedProject
            $source = ($project -replace '\\', '/')
            Set-FileText -Path (Get-JailFile -Project $project -Name 'jail.config.json') `
                -Text ('{"mounts":[{"source":"' + $source + '","target":"/mnt/extra/again","readonly":false}]}')
            $result = Invoke-Jail -Arguments @('check', '-Project', $project)
            $result.ExitCode | Should -Be 1
            $result.Error | Should -Match 'contains the project'
        }
    }

    It 'refuses to run from a jail.ps1 converted to CRLF' {
        $converted = Join-Path (New-TestProject) 'jail.ps1'
        Set-FileText -Path $converted -Text ((Get-FileText -Path $script:JailPath) -replace "`n", "`r`n")
        $project = New-TestProject
        $result = Invoke-Jail -Script $converted -Arguments @('init', '-Project', $project)
        $result.ExitCode | Should -Be 1
        $result.Error | Should -Match 'CR line endings'
    }
}

Describe 'check' {
    It 'passes right after init' {
        $project = New-InitializedProject -Git
        $result = Invoke-Jail -Arguments @('check', '-Project', $project)
        $result.ExitCode | Should -Be 0 -Because $result.All
        $result.Output | Should -Match 'every jail file is as generated'
    }

    It 'prints the version and SHA-256 of the running script' {
        $project = New-InitializedProject
        $hash = (Get-FileHash -LiteralPath $script:JailPath -Algorithm SHA256).Hash.ToLowerInvariant()
        (Invoke-Jail -Arguments @('check', '-Project', $project)).Output | Should -Match "SHA-256 $hash"
    }

    It 'fails when there is no jail' {
        $result = Invoke-Jail -Arguments @('check', '-Project', (New-TestProject))
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'run init first'
    }

    It 'fails when <Label>' -ForEach @(
        @{ Label = 'a file was edited'; Expected = 'Dockerfile differs'
            Change = { param($p) Add-Content -LiteralPath (Get-JailFile -Project $p -Name 'Dockerfile') -Value 'RUN true' } }
        @{ Label = 'a mount was added by hand'; Expected = 'devcontainer\.json differs'
            Change = { param($p)
                $path = Get-JailFile -Project $p -Name 'devcontainer.json'
                Set-FileText -Path $path -Text ((Get-FileText -Path $path) -replace '"mounts": \[', "`"mounts`": [`n    `"source=C:/,target=/host,type=bind`",")
            } }
        @{ Label = 'a host was added by hand'; Expected = 'allowed-domains\.txt differs'
            Change = { param($p) Add-Content -LiteralPath (Get-JailFile -Project $p -Name 'allowed-domains.txt') -Value 'evil.example' } }
        @{ Label = 'a file is missing'; Expected = 'verify-jail\.sh is missing'
            Change = { param($p) Remove-Item -LiteralPath (Get-JailFile -Project $p -Name 'verify-jail.sh') } }
        @{ Label = 'jail.ps1 is missing'; Expected = 'jail\.ps1 is missing'
            Change = { param($p) Remove-Item -LiteralPath (Get-JailFile -Project $p -Name 'jail.ps1') } }
        @{ Label = 'an extra file appeared'; Expected = 'unexpected docker-compose\.yml'
            Change = { param($p) Set-FileText -Path (Get-JailFile -Project $p -Name 'docker-compose.yml') -Text "x`n" } }
        @{ Label = 'a file was converted to CRLF'; Expected = 'CR line endings'
            Change = { param($p)
                $path = Get-JailFile -Project $p -Name 'init-firewall.sh'
                Set-FileText -Path $path -Text ((Get-FileText -Path $path) -replace "`n", "`r`n")
            } }
        @{ Label = 'a .git folder appeared after init'; Expected = 'devcontainer\.json differs'
            Change = { param($p) [void][IO.Directory]::CreateDirectory((Join-Path $p '.git')) } }
    ) {
        $project = New-InitializedProject
        & $Change $project
        $result = Invoke-Jail -Arguments @('check', '-Project', $project)
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match $Expected
    }

    It 'fails when the installed jail.ps1 is another version' {
        $project = New-InitializedProject
        [void](Copy-JailWithVersion -Destination (Get-JailFile -Project $project -Name 'jail.ps1') -Version '0.0.1')
        $result = Invoke-Jail -Arguments @('check', '-Project', $project)
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'jail\.ps1 differs from the running script \(it says version 0\.0\.1\)'
    }

    It 'still checks under -WhatIf, and changes nothing' {
        $project = New-InitializedProject
        Add-Content -LiteralPath (Get-JailFile -Project $project -Name 'Dockerfile') -Value 'RUN true'
        $before = Get-JailFolderSnapshot -Project $project
        $result = Invoke-Jail -Arguments @('check', '-Project', $project, '-WhatIf')
        $result.ExitCode | Should -Be 1
        $result.Output | Should -Match 'SHA-256 [0-9a-f]{64}'
        $result.Output | Should -Match 'Dockerfile differs'
        $after = Get-JailFolderSnapshot -Project $project
        foreach ($name in $before.Keys) { $after[$name] | Should -Be $before[$name] }
    }

    It 'passes again once init repairs the files' {
        $project = New-InitializedProject
        Add-Content -LiteralPath (Get-JailFile -Project $project -Name 'Dockerfile') -Value 'RUN true'
        (Invoke-Jail -Arguments @('init', '-Project', $project)).ExitCode | Should -Be 0
        (Invoke-Jail -Arguments @('check', '-Project', $project)).ExitCode | Should -Be 0
    }
}

Describe 'test command without Docker work' {
    It 'stops before Docker when check fails' {
        $result = Invoke-Jail -Arguments @('test', '-Project', (New-TestProject))
        $result.ExitCode | Should -Be 1
        $result.Error | Should -Match 'check failed'
    }

    It 'only says what it would do under -WhatIf' {
        $project = New-InitializedProject
        $result = Invoke-Jail -Arguments @('test', '-Project', $project, '-WhatIf')
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'What if: build and start the jail'
    }
}

Describe 'build' {
    BeforeAll {
        function New-RepoCopy {
            $copy = Join-Path $TestDrive ('repo-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            foreach ($folder in 'build', 'src') {
                Copy-Item -LiteralPath (Join-Path $script:RepoRoot $folder) -Destination (Join-Path $copy $folder) -Recurse
            }
            return $copy
        }
        function Invoke-Build {
            param([string] $Repo, [string] $Version = '1.2.3', [string] $Output = (Join-Path $Repo 'dist'))
            return Invoke-Jail -Script (Join-Path $Repo 'build/build.ps1') -Arguments @('-Version', $Version, '-OutputDirectory', $Output)
        }
    }

    It 'produced an ASCII script with LF line endings and a matching .sha256' {
        $bytes = [IO.File]::ReadAllBytes($script:JailPath)
        @($bytes | Where-Object { $_ -eq 13 -or $_ -gt 127 }).Count | Should -Be 0
        $hashFile = Join-Path (Split-Path -Parent $script:JailPath) 'jail.ps1.sha256'
        $hash = (Get-FileHash -LiteralPath $script:JailPath -Algorithm SHA256).Hash.ToLowerInvariant()
        Get-FileText -Path $hashFile | Should -Be "$hash  jail.ps1`n"
    }

    It 'gives the same bytes every time' {
        $repo = New-RepoCopy
        (Invoke-Build -Repo $repo -Output (Join-Path $repo 'one')).ExitCode | Should -Be 0
        (Invoke-Build -Repo $repo -Output (Join-Path $repo 'two')).ExitCode | Should -Be 0
        (Get-FileHash -LiteralPath (Join-Path $repo 'one/jail.ps1')).Hash |
            Should -Be (Get-FileHash -LiteralPath (Join-Path $repo 'two/jail.ps1')).Hash
    }

    It 'stamps the version' {
        $repo = New-RepoCopy
        (Invoke-Build -Repo $repo -Version '4.5.6').ExitCode | Should -Be 0
        Get-FileText -Path (Join-Path $repo 'dist/jail.ps1') | Should -Match "\`$script:JailVersion = '4\.5\.6'"
    }

    It 'fails when <Label>' -ForEach @(
        @{ Label = 'a template has a CR'; Expected = 'carriage return'
            Change = { param($r) $p = Join-Path $r 'src/template/.devcontainer/Dockerfile'; Set-FileText -Path $p -Text ((Get-FileText -Path $p) + "RUN true`r`n") } }
        @{ Label = 'a template has a non-ASCII byte'; Expected = 'non-ASCII'
            Change = { param($r) $p = Join-Path $r 'src/template/.devcontainer/Dockerfile'; Set-FileText -Path $p -Text ((Get-FileText -Path $p) + "# caf$([char]0xE9)`n") } }
        @{ Label = 'a template line would end its here-string'; Expected = "starts with '@"
            Change = { param($r) $p = Join-Path $r 'src/template/.devcontainer/allowed-domains.txt'; Set-FileText -Path $p -Text ((Get-FileText -Path $p) + "'@`n") } }
        @{ Label = 'a template lacks its final newline'; Expected = 'must end with a newline'
            Change = { param($r) $p = Join-Path $r 'src/template/.devcontainer/allowed-domains.txt'; Set-FileText -Path $p -Text ((Get-FileText -Path $p).TrimEnd("`n")) } }
        @{ Label = 'a template is not listed in the script'; Expected = 'Not listed: extra\.txt'
            Change = { param($r) Set-FileText -Path (Join-Path $r 'src/template/.devcontainer/extra.txt') -Text "x`n" } }
        @{ Label = 'the source script has a CR'; Expected = 'carriage return'
            Change = { param($r) $p = Join-Path $r 'src/jail.ps1'; Set-FileText -Path $p -Text ((Get-FileText -Path $p) -replace "`n", "`r`n") } }
    ) {
        $repo = New-RepoCopy
        & $Change $repo
        $result = Invoke-Build -Repo $repo
        $result.ExitCode | Should -Be 1
        $result.All | Should -Match $Expected
    }

    It 'refuses a version that is not semantic' {
        $result = Invoke-Build -Repo (New-RepoCopy) -Version 'v1'
        $result.ExitCode | Should -Be 1
        $result.All | Should -Match 'is not like 1\.2\.3'
    }
}

Describe 'functions' {
    BeforeAll {
        . $script:JailPath
    }

    Context 'ConvertTo-CommandLineArgument' {
        It 'quotes <Value> as <Expected>' -ForEach @(
            @{ Value = 'plain'; Expected = 'plain' }
            @{ Value = ''; Expected = '""' }
            @{ Value = 'two words'; Expected = '"two words"' }
            @{ Value = 'say "hi"'; Expected = '"say \"hi\""' }
            @{ Value = 'C:\a b\'; Expected = '"C:\a b\\"' }
            @{ Value = 'C:\no-space\'; Expected = 'C:\no-space\' }
            @{ Value = 'a\"b c'; Expected = '"a\\\"b c"' }
        ) {
            ConvertTo-CommandLineArgument -Value $Value | Should -BeExactly $Expected
        }
    }

    Context 'ConvertTo-JsonString' {
        It 'escapes <Label>' -ForEach @(
            @{ Label = 'quotes and backslashes'; Value = 'C:\x "y"'; Expected = '"C:\\x \"y\""' }
            @{ Label = 'control characters'; Value = "a`tb`n"; Expected = '"a\u0009b\u000a"' }
            @{ Label = 'nothing in plain text'; Value = 'abc'; Expected = '"abc"' }
        ) {
            $json = ConvertTo-JsonString -Value $Value
            $json | Should -BeExactly $Expected
            ($json | ConvertFrom-Json) | Should -BeExactly $Value
        }
    }

    Context 'Test-PathContains' {
        It 'says <Outer> contains <Inner>: <Expected>' -ForEach @(
            @{ Outer = 'C:/a'; Inner = 'C:/a'; Expected = $true }
            @{ Outer = 'C:/a'; Inner = 'C:/a/b'; Expected = $true }
            @{ Outer = 'C:/a/'; Inner = 'C:/a/b'; Expected = $true }
            @{ Outer = 'C:/a'; Inner = 'C:/ab'; Expected = $false }
            @{ Outer = 'C:/a/b'; Inner = 'C:/a'; Expected = $false }
            @{ Outer = 'C:/'; Inner = 'C:/a'; Expected = $true }
        ) {
            Test-PathContains -Outer $Outer -Inner $Inner | Should -Be $Expected
        }

        It 'ignores case on Windows only' {
            Test-PathContains -Outer 'C:/Users/A' -Inner 'c:/users/a/project' | Should -Be $script:IsWindowsHost
        }
    }

    Context 'ConvertTo-JailConfigJson' {
        It 'writes a configuration that reads back the same' {
            $config = New-JailConfig
            $config.mounts = @([ordered]@{ source = 'C:/x y'; target = '/mnt/extra/x-y'; readonly = $false })
            $config.allowDomains = @('a.example', 'b.example')
            $json = ConvertTo-JailConfigJson -Config $config
            $json | Should -Not -Match "`r"
            $back = $json | ConvertFrom-Json
            $back.mounts[0].source | Should -Be 'C:/x y'
            $back.mounts[0].readonly | Should -BeFalse
            @($back.allowDomains) | Should -Be @('a.example', 'b.example')
        }
    }

    Context 'Get-AccountMismatchWarning' {
        It 'warns when another account runs setup-host, naming both' {
            $warning = Get-AccountMismatchWarning -CurrentUser 'PC\admin' -DesktopUser 'PC\cesar'
            $warning | Should -Match ([regex]::Escape('running as PC\admin'))
            $warning | Should -Match ([regex]::Escape('PC\cesar is signed in'))
            $warning | Should -Match 'normal PowerShell'
        }

        It 'stays silent for the signed-in account, whatever the case' {
            Get-AccountMismatchWarning -CurrentUser 'PC\Cesar' -DesktopUser 'pc\cesar' | Should -BeNullOrEmpty
        }

        It 'stays silent when the desktop user is unknown' {
            Get-AccountMismatchWarning -CurrentUser 'PC\admin' -DesktopUser $null | Should -BeNullOrEmpty
            Get-AccountMismatchWarning -CurrentUser 'PC\admin' -DesktopUser '' | Should -BeNullOrEmpty
        }
    }

    Context 'Get-DesktopUser' {
        It 'names the account running the tests, or nobody where there is no desktop' -Skip:($env:OS -ne 'Windows_NT') {
            $desktopUser = Get-DesktopUser
            if ($desktopUser) {
                # The tests run unelevated as the signed-in user (or, in CI, as the runner's
                # account, which also owns its desktop).
                $desktopUser | Should -Be ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
            }
        }
    }

    Context 'Receive-ProcessOutput' {
        It 'returns soon after the process exits, though a grandchild keeps its pipes open' -Skip:($env:OS -ne 'Windows_NT') {
            # cmd starts ping in the background (inheriting cmd's output pipes), prints a
            # line and exits; ping holds the pipes open for about 30 seconds.
            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = 'cmd.exe'
            $startInfo.Arguments = '/d /c "start /b ping -n 30 127.0.0.1 >nul & echo finished"'
            $startInfo.UseShellExecute = $false
            $startInfo.RedirectStandardInput = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $process = [Diagnostics.Process]::Start($startInfo)
            $process.StandardInput.Close()
            $lines = @(Receive-ProcessOutput -Process $process -Quiet)
            $watch.Stop()
            $lines | Should -Contain 'finished'
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 15
        }

        It 'returns every line of a process that ends normally' {
            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = $script:PowerShellExe
            $startInfo.Arguments = '-NoProfile -NonInteractive -Command "1..300 | ForEach-Object { ''line'' + $_ }; [Console]::Error.WriteLine(''to stderr'')"'
            $startInfo.UseShellExecute = $false
            $startInfo.RedirectStandardInput = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $process = [Diagnostics.Process]::Start($startInfo)
            $process.StandardInput.Close()
            $lines = @(Receive-ProcessOutput -Process $process -Quiet)
            $lines.Count | Should -Be 300
            $lines[0] | Should -Be 'line1'
            $lines[-1] | Should -Be 'line300'
            $process.ExitCode | Should -Be 0
        }
    }

    Context 'Start-ProcessInJob and Stop-ProcessJob' {
        It 'ends a process the child left running after the child exited' -Skip:($env:OS -ne 'Windows_NT') {
            # Like the CLI's leftover docker.exe: cmd starts ping in the background and exits,
            # so ping has no living parent. A timeout no other ping uses identifies it. cmd
            # waits about a second first, as the CLI does while Node loads it: a process can
            # join a job only while it runs. (On a slow CI runner, compiling the helper type
            # once took longer than that, when it still happened after the start.)
            $marker = '-w 4321'
            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = 'cmd.exe'
            $startInfo.Arguments = "/d /c `"ping -n 2 127.0.0.1 >nul & start /b ping -n 60 $marker 127.0.0.1 >nul & echo finished`""
            $startInfo.UseShellExecute = $false
            $startInfo.RedirectStandardInput = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $started = Start-ProcessInJob -StartInfo $startInfo
            $started.Job | Should -Not -Be ([IntPtr]::Zero)
            $started.Process.StandardInput.Close()
            $lines = @(Receive-ProcessOutput -Process $started.Process -Quiet)
            $lines | Should -Contain 'finished'
            $findLeftover = {
                @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'PING.EXE'" |
                        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($marker) })
            }
            @(& $findLeftover).Count | Should -Be 1
            Stop-ProcessJob -Job $started.Job
            Start-Sleep -Milliseconds 500
            @(& $findLeftover).Count | Should -Be 0
        }

        It 'starts a process without a job where there are none' -Skip:($env:OS -eq 'Windows_NT') {
            $startInfo = New-Object System.Diagnostics.ProcessStartInfo
            $startInfo.FileName = $script:PowerShellExe
            $startInfo.Arguments = '-NoProfile -NonInteractive -Command "''done''"'
            $startInfo.UseShellExecute = $false
            $startInfo.RedirectStandardInput = $true
            $startInfo.RedirectStandardOutput = $true
            $startInfo.RedirectStandardError = $true
            $started = Start-ProcessInJob -StartInfo $startInfo
            $started.Job | Should -Be ([IntPtr]::Zero)
            $started.Process.StandardInput.Close()
            @(Receive-ProcessOutput -Process $started.Process -Quiet) | Should -Contain 'done'
            Stop-ProcessJob -Job $started.Job
        }
    }

    Context 'Find-DevContainersExtension' {
        BeforeEach {
            $extensions = Join-Path $TestDrive ('ext-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            function New-Extension {
                param([string] $Version, [switch] $WithoutCli)
                $folder = Join-Path $extensions "ms-vscode-remote.remote-containers-$Version"
                [void][IO.Directory]::CreateDirectory((Join-Path $folder 'dist/spec-node'))
                if (-not $WithoutCli) { Set-FileText -Path (Join-Path $folder 'dist/spec-node/devContainersSpecCLI.js') -Text '' }
            }
        }

        It 'picks the highest version by number, not by text' {
            New-Extension -Version '0.99.0'
            New-Extension -Version '0.487.0'
            (Find-DevContainersExtension -ExtensionsRoot $extensions).Version | Should -Be '0.487.0'
        }

        It 'skips a folder without the bundled CLI' {
            New-Extension -Version '0.400.0'
            New-Extension -Version '0.500.0' -WithoutCli
            (Find-DevContainersExtension -ExtensionsRoot $extensions).Version | Should -Be '0.400.0'
        }

        It 'returns nothing when there is no extension' {
            [void][IO.Directory]::CreateDirectory($extensions)
            Find-DevContainersExtension -ExtensionsRoot $extensions | Should -BeNullOrEmpty
        }
    }
}

Describe 'program detection' -Skip:(-not ($env:OS -eq 'Windows_NT')) {
    BeforeAll {
        . $script:JailPath
        $script:FakeCodeCmd = [pscustomobject]@{ Source = 'C:\Fake\VS Code\bin\code.cmd' }
        $script:FakeDocker = [pscustomobject]@{ Source = 'C:\Fake\bin\docker.exe' }
    }

    Context 'Find-VSCode' {
        It 'finds Code.exe next to the code.cmd on PATH' {
            Mock Get-Command { $script:FakeCodeCmd } -ParameterFilter { $Name -eq 'code.cmd' }
            Mock Test-FileExists { $Path -eq 'C:\Fake\VS Code\Code.exe' }
            Mock Get-FileProductVersion { '1.2.3' }
            $found = Find-VSCode
            $found.CodeExe | Should -Be 'C:\Fake\VS Code\Code.exe'
            $found.OnPath | Should -BeTrue
            $found.Version | Should -Be '1.2.3'
        }

        It 'finds a per-user install that is not on PATH' {
            Mock Get-Command { $null }
            $expected = Join-Path $env:LOCALAPPDATA 'Programs\Microsoft VS Code\Code.exe'
            Mock Test-FileExists { $Path -eq $expected }
            Mock Get-FileProductVersion { '1.2.3' }
            $found = Find-VSCode
            $found.CodeExe | Should -Be $expected
            $found.OnPath | Should -BeFalse
            $found.BinDir | Should -Be (Join-Path (Split-Path -Parent $expected) 'bin')
        }

        It 'finds a machine-wide install that is not on PATH' {
            Mock Get-Command { $null }
            $expected = Join-Path $env:ProgramFiles 'Microsoft VS Code\Code.exe'
            Mock Test-FileExists { $Path -eq $expected }
            Mock Get-FileProductVersion { '1.2.3' }
            (Find-VSCode).CodeExe | Should -Be $expected
        }

        It 'returns nothing when VS Code is nowhere' {
            Mock Get-Command { $null }
            Mock Test-FileExists { $false }
            Find-VSCode | Should -BeNullOrEmpty
        }
    }

    Context 'Find-DockerDesktop' {
        It 'reports Docker Desktop itself even when another docker.exe is first on PATH' {
            Mock Get-Command { $script:FakeDocker } -ParameterFilter { $Name -eq 'docker.exe' }
            Mock Test-FileExists { $true }
            Mock Get-FileProductVersion { '4.0.0' }
            $found = Find-DockerDesktop
            $found.Path | Should -Be (Join-Path $env:ProgramFiles 'Docker\Docker\Docker Desktop.exe')
            $found.OnPath | Should -BeTrue
            $found.Version | Should -Be '4.0.0'
        }

        It 'finds Docker Desktop that is not on PATH' {
            Mock Get-Command { $null }
            Mock Test-FileExists { $true }
            Mock Get-FileProductVersion { '4.0.0' }
            (Find-DockerDesktop).OnPath | Should -BeFalse
        }

        It 'falls back to the docker.exe on PATH without Docker Desktop' {
            Mock Get-Command { $script:FakeDocker } -ParameterFilter { $Name -eq 'docker.exe' }
            Mock Test-FileExists { $false }
            $found = Find-DockerDesktop
            $found.Path | Should -Be 'C:\Fake\bin\docker.exe'
            $found.Version | Should -Be 'unknown'
        }

        It 'returns nothing when Docker is nowhere' {
            Mock Get-Command { $null }
            Mock Test-FileExists { $false }
            Find-DockerDesktop | Should -BeNullOrEmpty
        }
    }

    Context 'Confirm-Program' {
        BeforeEach {
            $script:DryRun = $false
            Mock Install-WithWinget { }
            Mock Update-SessionPathFromRegistry { }
            Mock Add-SessionPath { }
        }
        AfterAll { $script:DryRun = $false }

        It 'does not call winget for a program that is found' {
            $found = Confirm-Program -Name 'Thing' -WingetId 'Vendor.Thing' -Finder {
                [pscustomobject]@{ Version = '1'; Path = 'C:\t.exe'; OnPath = $true; BinDir = 'C:\' }
            }
            $found.Version | Should -Be '1'
            Should -Invoke Install-WithWinget -Times 0 -Exactly
            Should -Invoke Add-SessionPath -Times 0 -Exactly
        }

        It 'adds the folder of a program found off PATH, for this run only' {
            [void](Confirm-Program -Name 'Thing' -WingetId 'Vendor.Thing' -Finder {
                    [pscustomobject]@{ Version = '1'; Path = 'C:\t\t.exe'; OnPath = $false; BinDir = 'C:\t' }
                })
            Should -Invoke Add-SessionPath -Times 1 -Exactly -ParameterFilter { $Directory -eq 'C:\t' }
        }

        It 'installs a missing program once, then finds it' {
            $script:Calls = 0
            $found = Confirm-Program -Name 'Thing' -WingetId 'Vendor.Thing' -Finder {
                $script:Calls++
                if ($script:Calls -gt 1) { [pscustomobject]@{ Version = '2'; Path = 'C:\t.exe'; OnPath = $true; BinDir = 'C:\' } }
            }
            $found.Version | Should -Be '2'
            Should -Invoke Install-WithWinget -Times 1 -Exactly -ParameterFilter { $Id -eq 'Vendor.Thing' }
            Should -Invoke Update-SessionPathFromRegistry -Times 1 -Exactly
        }

        It 'fails when the program is still missing after winget' {
            { Confirm-Program -Name 'Thing' -WingetId 'Vendor.Thing' -Finder { $null } } |
                Should -Throw '*still not found*'
        }

        It 'installs nothing under -WhatIf' {
            $script:DryRun = $true
            Confirm-Program -Name 'Thing' -WingetId 'Vendor.Thing' -Finder { $null } | Should -BeNullOrEmpty
            Should -Invoke Install-WithWinget -Times 0 -Exactly
        }
    }
}

Describe 'VS Code settings.json editing' {
    BeforeAll {
        . $script:JailPath
        $script:Desired = $script:VSCodeSettings
        function Get-SettingsPath {
            return (Join-Path $TestDrive ('settings-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json'))
        }
        function Get-Parsed {
            param([string] $Text)
            $plain = [regex]::Replace((Remove-JsonComments -Text $Text), ',(\s*[}\]])', '$1')
            return ($plain | ConvertFrom-Json)
        }
    }
    BeforeEach { $script:DryRun = $false }
    AfterAll { $script:DryRun = $false }

    It 'creates the file with every key when it does not exist' {
        $path = Get-SettingsPath
        @(Update-VSCodeSettingsFile -Path $path -Desired $script:Desired).Count | Should -Be $script:Desired.Count
        Get-CarriageReturnCount -Path $path | Should -Be 0
        Test-SettingsValues -Text (Get-FileText -Path $path) -Desired $script:Desired | Should -BeTrue
    }

    It 'appends missing keys and keeps everything else, comments included' {
        $path = Get-SettingsPath
        $original = "{`n`t// my comment`n`t`"editor.fontSize`": 14, /* inline */`n`t`"files.eol`": `"\n`"`n}`n"
        Set-FileText -Path $path -Text $original
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        $text = Get-FileText -Path $path
        $text | Should -Match '// my comment'
        $text | Should -Match '/\* inline \*/'
        $text | Should -Match "(?m)^`t`"remote\.downloadExtensionsLocally`": true$"
        (Get-Parsed -Text $text).'editor.fontSize' | Should -Be 14
        Test-SettingsValues -Text $text -Desired $script:Desired | Should -BeTrue
    }

    It 'replaces a wrong value where it stands' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{`n    `"dev.containers.copyGitConfig`": true,`n    `"a`": 1`n}`n"
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        $text = Get-FileText -Path $path
        $text | Should -Match "(?m)^    `"dev\.containers\.copyGitConfig`": false,$"
        ([regex]::Matches($text, 'copyGitConfig')).Count | Should -Be 1
    }

    It 'handles an empty object' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text '{}'
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        Test-SettingsValues -Text (Get-FileText -Path $path) -Desired $script:Desired | Should -BeTrue
    }

    It 'handles an empty file' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text ''
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        Test-SettingsValues -Text (Get-FileText -Path $path) -Desired $script:Desired | Should -BeTrue
    }

    It 'handles a trailing comma after the last member' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{`n  `"a`": 1,`n}`n"
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        $text = Get-FileText -Path $path
        $text | Should -Not -Match ',,'
        Test-SettingsValues -Text $text -Desired $script:Desired | Should -BeTrue
    }

    It 'does not count a key that is only in a comment' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{`n  // `"dev.containers.copyGitConfig`": false,`n  `"a`": 1`n}`n"
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        (Get-Parsed -Text (Get-FileText -Path $path)).'dev.containers.copyGitConfig' | Should -BeFalse
        Get-FileText -Path $path | Should -Match '// "dev\.containers\.copyGitConfig": false,'
    }

    It 'does not touch the same key inside a nested object' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{`n  `"[python]`": { `"remote.downloadExtensionsLocally`": false }`n}`n"
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        $parsed = Get-Parsed -Text (Get-FileText -Path $path)
        $parsed.'remote.downloadExtensionsLocally' | Should -BeTrue
        $parsed.'[python]'.'remote.downloadExtensionsLocally' | Should -BeFalse
    }

    It 'keeps CRLF line endings in a file that has them' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{`r`n`t`"a`": 1`r`n}`r`n"
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        $text = Get-FileText -Path $path
        ($text -replace "`r`n", '') | Should -Not -Match "`n"
    }

    It 'changes nothing, and makes no backup, when every key is right' {
        $path = Get-SettingsPath
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        $before = Get-FileText -Path $path
        @(Update-VSCodeSettingsFile -Path $path -Desired $script:Desired).Count | Should -Be 0
        Get-FileText -Path $path | Should -BeExactly $before
        @(Get-ChildItem -LiteralPath $TestDrive -Filter "$(Split-Path -Leaf $path).jail-backup-*").Count | Should -Be 0
    }

    It 'backs the file up before changing it' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{ `"a`": 1 }"
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        $backups = @(Get-ChildItem -LiteralPath $TestDrive -Filter "$(Split-Path -Leaf $path).jail-backup-*")
        $backups.Count | Should -Be 1
        Get-FileText -Path $backups[0].FullName | Should -BeExactly "{ `"a`": 1 }"
    }

    It 'refuses a key that holds an object' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{ `"dev.containers.copyGitConfig`": { `"x`": 1 } }"
        { Update-VSCodeSettingsFile -Path $path -Desired $script:Desired } | Should -Throw '*by hand*'
        Get-FileText -Path $path | Should -BeExactly "{ `"dev.containers.copyGitConfig`": { `"x`": 1 } }"
    }

    It 'refuses a file that is not a JSON object' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text '[1, 2]'
        { Update-VSCodeSettingsFile -Path $path -Desired $script:Desired } | Should -Throw '*not a JSON object*'
    }

    It 'writes nothing under -WhatIf' {
        $path = Get-SettingsPath
        Set-FileText -Path $path -Text "{ `"a`": 1 }"
        $script:DryRun = $true
        [void](Update-VSCodeSettingsFile -Path $path -Desired $script:Desired)
        Get-FileText -Path $path | Should -BeExactly "{ `"a`": 1 }"
        @(Get-ChildItem -LiteralPath $TestDrive -Filter "$(Split-Path -Leaf $path).jail-backup-*").Count | Should -Be 0
    }
}
