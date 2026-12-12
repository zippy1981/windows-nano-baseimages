<#
.SYNOPSIS
Pester tests for scripts/Get-PushedTag.ps1.
.DESCRIPTION
Builds folders of per-leg tag files, as nanoserver-base.yml's notify-dependents job downloads them, and checks the
list that goes into the repository dispatch.
.EXAMPLE
Invoke-Pester -Path ./tests/Get-PushedTag.Tests.ps1
#>
[CmdletBinding()]
param()

BeforeAll {
    $script:script = Join-Path $PSScriptRoot '..\scripts\Get-PushedTag.ps1'
    function Get-LegDirectory([hashtable]$Legs) {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        foreach ($leg in $Legs.GetEnumerator()) {
            Set-Content -LiteralPath (Join-Path $dir "$($leg.Key).txt") -Value $leg.Value
        }
        $dir
    }
}

Describe 'Get-PushedTag.ps1' {
    It 'joins every leg''s pushed tags, sorted and without duplicates' {
        $dir = Get-LegDirectory @{
            'pushed-tags-2022' = @('ltsc2022', 'ltsc2022-pwshlts', 'ltsc2022-pwsh7.6.11')
            'pushed-tags-2025' = @('ltsc2025-pwshlts', 'ltsc2022-pwshlts')
        }
        & $script:script -Path $dir | Should -Be 'ltsc2022,ltsc2022-pwsh7.6.11,ltsc2022-pwshlts,ltsc2025-pwshlts'
    }

    It 'lists only what was pushed: a leg that pushed nothing adds nothing' {
        $dir = Get-LegDirectory @{ 'pushed-tags-2019' = @(); 'pushed-tags-2022' = @('ltsc2022-pwshlts') }
        & $script:script -Path $dir | Should -Be 'ltsc2022-pwshlts'
    }

    It 'returns an empty string when no leg published' {
        & $script:script -Path (Get-LegDirectory @{}) | Should -Be ''
        & $script:script -Path (Join-Path $TestDrive 'never-downloaded') | Should -Be ''
    }

    It 'drops blank lines, padding and anything that isn''t a tag' {
        $dir = Get-LegDirectory @{ 'pushed-tags-2025' = @('', '  ltsc2025  ', 'not a tag', '-bad', 'zippy1981/nanoserver-base:ltsc2025') }
        & $script:script -Path $dir | Should -Be 'ltsc2025'
    }

    It 'reads files in subfolders, as download-artifact leaves them without merge-multiple' {
        $dir = Get-LegDirectory @{}
        New-Item -ItemType Directory -Path (Join-Path $dir 'pushed-tags-2019') | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'pushed-tags-2019\pushed-tags-2019.txt') -Value 'ltsc2019-pwshlts'
        & $script:script -Path $dir | Should -Be 'ltsc2019-pwshlts'
    }
}
