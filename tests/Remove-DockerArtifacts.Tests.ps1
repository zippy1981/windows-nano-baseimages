<#
.SYNOPSIS
Pester tests for Remove-DockerArtifacts.ps1.
.DESCRIPTION
Mocks docker with a small fake host (images, containers and their ages), so the tests remove nothing and need no
daemon. They check what the stale sweep removes and, more importantly, what it leaves alone.
.EXAMPLE
Invoke-Pester -Path ./tests/Remove-DockerArtifacts.Tests.ps1
#>
[CmdletBinding()]
param()

BeforeAll {
    $script:script = Join-Path $PSScriptRoot '../scripts/Remove-DockerArtifacts.ps1'
    $script:sha = 'a' * 40

    # One image of the fake host. Age is in hours; TagAge is the time since it was last tagged (null: never tagged).
    function Get-FakeImage {
        param([string]$Id, [string]$Name, [double]$Age, [object]$TagAge = $null)
        [pscustomobject]@{ Id = "sha256:$Id"; Name = $Name; Age = $Age; TagAge = $TagAge }
    }

    # Mocks run in another scope, so the fake host travels in an environment variable
    function Use-FakeHost {
        param([object[]]$Image, [hashtable[]]$Container = @(), [string[]]$FailRmi = @())
        $env:RDA_TEST_HOST = @{ Images = @($Image); Containers = @($Container); FailRmi = @($FailRmi) } | ConvertTo-Json -Depth 5 -Compress
    }

    function Invoke-Sweep {
        param([string[]]$TagLike = @('nanoserver-base:ci-*', 'nanoserver-base-downstream-test:*'), [switch]$DryRun)
        $global:LASTEXITCODE = 0
        $null = & $script:script -TagLike $TagLike -OlderThanHours 12 -WhatIf:$DryRun 6>&1 3>&1
    }
}

Describe 'Remove-DockerArtifacts' {
    BeforeEach {
        $global:LASTEXITCODE = 0
        Mock docker {
            $global:LASTEXITCODE = 0
            $hostState = $env:RDA_TEST_HOST | ConvertFrom-Json
            $now = [DateTimeOffset]::UtcNow
            switch ($args[0]) {
                'images' { $hostState.Images | ForEach-Object { "$($_.Id)|$($_.Name)" } }
                'ps' { $hostState.Containers | ForEach-Object { $_.Name } }
                'inspect' { ($hostState.Containers | Where-Object Name -EQ $args[-1]).Image }
                'image' {
                    $image = $hostState.Images | Where-Object Name -EQ $args[-1]
                    # Docker prints nanosecond precision and a zero LastTagTime for an image that was never tagged
                    $created = $now.AddHours(-$image.Age).ToString('yyyy-MM-ddTHH:mm:ss.fffffff') + '99Z'
                    # .Metadata.LastTagTime as Docker on Windows prints it, Go's time.String(), with an offset like -0500 and a zone name
                    $tagged = if ($null -eq $image.TagAge) { '0001-01-01 00:00:00 +0000 UTC' } else {
                        $t = $now.AddHours(-$image.TagAge).ToOffset([TimeSpan]::FromHours(-5))
                        $t.ToString('yyyy-MM-dd HH:mm:ss.fffffff') + ' -0500 EST'
                    }
                    "$created|$tagged"
                }
                'rm' { }
                'rmi' {
                    if ($args[-1] -in $hostState.FailRmi) { $global:LASTEXITCODE = 1 }
                }
                default { throw "unexpected docker $args" }
            }
        }
    }

    AfterEach {
        Remove-Item -Path Env:RDA_TEST_HOST -ErrorAction SilentlyContinue
    }

    Context 'stale sweep' {
        It 'removes stale CI images and the downstream test image, with --no-prune and without -f' {
            Use-FakeHost -Image @(
                Get-FakeImage 'b1' "nanoserver-base:ci-2019-$script:sha" 700
                Get-FakeImage 'b2' 'nanoserver-base-downstream-test:1a2b3c4d' 13
                Get-FakeImage 'b3' "nanoserver-base:ci-2025-wow64-$script:sha" 39
                Get-FakeImage 'b4' "nanoserver-base:ci-2025-pwsh-$script:sha-labelled" 20
            )
            Invoke-Sweep
            Should -Invoke docker -Times 4 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args[1] -eq '--no-prune' -and $args -notcontains '-f' }
            foreach ($name in "nanoserver-base:ci-2019-$script:sha", 'nanoserver-base-downstream-test:1a2b3c4d', "nanoserver-base:ci-2025-wow64-$script:sha", "nanoserver-base:ci-2025-pwsh-$script:sha-labelled") {
                Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args[2] -eq $name }
            }
        }

        It 'keeps an image younger than the limit' {
            Use-FakeHost -Image @(Get-FakeImage 'c1' 'nanoserver-base:ci-2025-fresh' 11.9)
            Invoke-Sweep
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'keeps an old image that was tagged recently, as a build that hit the cache is' {
            Use-FakeHost -Image @(Get-FakeImage 'c2' 'nanoserver-base:ci-2025-cached' 400 0.5)
            Invoke-Sweep
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'removes an old image whose last tag is also old' {
            Use-FakeHost -Image @(Get-FakeImage 'c3' 'nanoserver-base:ci-2025-old' 400 300)
            Invoke-Sweep
            Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args[2] -eq 'nanoserver-base:ci-2025-old' }
        }

        It 'keeps an image that a container was created from, running or stopped' {
            Use-FakeHost -Image @(
                Get-FakeImage 'd1' 'nanoserver-base:ci-2025-used' 100
                Get-FakeImage 'd2' 'nanoserver-base:ci-2025-free' 100
            ) -Container @(@{ Name = 'c1'; Image = 'sha256:d1' })
            Invoke-Sweep
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args[2] -eq 'nanoserver-base:ci-2025-used' }
            Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args[2] -eq 'nanoserver-base:ci-2025-free' }
        }

        It 'never touches <Image>, even when a pattern matches it' -ForEach @(
            @{ Image = 'zippy1981/nanoserver-base:ci-2025-old' }
            @{ Image = 'zippy1981/nanoserver-base:ltsc2025' }
            @{ Image = 'mcr.microsoft.com/windows/nanoserver:ltsc2025-amd64' }
            @{ Image = 'windows-nano-gh-runner:ci-2022' }
            @{ Image = 'DEARING-HP-Z-nano1:ci-2022' }
            @{ Image = 'windows-nano-artifact-cache:ci-compose-1' }
            @{ Image = 'nanoserver-base:<none>' }
        ) {
            Use-FakeHost -Image @(Get-FakeImage 'e1' $Image 1000)
            Invoke-Sweep -TagLike '*:*'
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'leaves <Image> alone: the patterns do not match it' -ForEach @(
            @{ Image = 'nanoserver-base:2025' }
            @{ Image = 'nanoserver-base:ltsc2025-pwsh' }
            @{ Image = 'cgo-exp-hello:1' }
        ) {
            Use-FakeHost -Image @(Get-FakeImage 'e2' $Image 1000)
            Invoke-Sweep
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'only untags the matching tag of an image that has another tag' {
            Use-FakeHost -Image @(
                Get-FakeImage 'f1' 'nanoserver-base:ci-2025-old' 100
                Get-FakeImage 'f1' 'nanoserver-base:2025' 100
            )
            Invoke-Sweep
            Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
            Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args[2] -eq 'nanoserver-base:ci-2025-old' }
        }

        It 'removes nothing on a dry run (-WhatIf)' {
            Use-FakeHost -Image @(Get-FakeImage 'g1' 'nanoserver-base:ci-2025-old' 100)
            Invoke-Sweep -DryRun
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'warns, and carries on, when one image cannot be removed' {
            Use-FakeHost -FailRmi 'nanoserver-base:ci-2025-busy' -Image @(
                Get-FakeImage 'h1' 'nanoserver-base:ci-2025-busy' 100
                Get-FakeImage 'h2' 'nanoserver-base:ci-2025-idle' 100
            )
            { Invoke-Sweep } | Should -Not -Throw
            Should -Invoke docker -Times 2 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'skips an image it cannot inspect' {
            Use-FakeHost -Image @(Get-FakeImage 'i1' 'nanoserver-base:ci-2025-gone' 100)
            Mock docker { $global:LASTEXITCODE = 1 } -ParameterFilter { $args[0] -eq 'image' }
            { Invoke-Sweep } | Should -Not -Throw
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'does nothing on an empty host' {
            Use-FakeHost -Image @()
            { Invoke-Sweep } | Should -Not -Throw
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' }
        }

        It 'refuses a limit under an hour and a pattern without a tag' {
            Use-FakeHost -Image @()
            { & $script:script -TagLike 'nanoserver-base:ci-*' -OlderThanHours 0.5 } | Should -Throw
            { & $script:script -TagLike 'nanoserver-base' -OlderThanHours 12 } | Should -Throw
        }
    }

    Context 'prefix mode' {
        BeforeEach { Use-FakeHost -Image @() }

        It 'removes the containers and images that start with the prefix, and keeps parents by default' {
            Mock docker { $global:LASTEXITCODE = 0; 'cgo-exp-run', 'other' } -ParameterFilter { $args[0] -eq 'ps' }
            Mock docker { $global:LASTEXITCODE = 0; 'cgo-exp-hello:1', 'nanoserver-base:2025' } -ParameterFilter { $args[0] -eq 'images' }
            & $script:script -Prefix 'cgo-exp-' 6>&1 | Out-Null
            Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rm' -and $args[2] -eq 'cgo-exp-run' }
            Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args[1] -eq '--no-prune' -and $args[2] -eq 'cgo-exp-hello:1' }
            Should -Invoke docker -Times 0 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args -contains 'nanoserver-base:2025' }
        }

        It 'removes parents with -IncludeParents' {
            Mock docker { $global:LASTEXITCODE = 0; if ($args[0] -eq 'images') { 'cgo-exp-hello:1' } }
            & $script:script -Prefix 'cgo-exp-' -IncludeParents 6>&1 | Out-Null
            Should -Invoke docker -Times 1 -Exactly -ParameterFilter { $args[0] -eq 'rmi' -and $args -notcontains '--no-prune' }
        }

        It 'says so when nothing matches' {
            Mock docker { $global:LASTEXITCODE = 0 }
            (& $script:script -Prefix 'nothing-here-' 6>&1) -join '' | Should -Match 'Nothing matches'
        }

        It 'refuses the prefix <Prefix>, which overlaps shared infrastructure' -ForEach @(
            @{ Prefix = 'zippy1981/' }
            @{ Prefix = 'mcr.' }
            @{ Prefix = 'windows-nano-artifact-cache:ci' }
            @{ Prefix = 'DEARING-HP-Z-nano-1' }
        ) {
            { & $script:script -Prefix $Prefix } | Should -Throw '*Refusing prefix*'
        }
    }
}
