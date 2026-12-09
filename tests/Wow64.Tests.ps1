<#
.SYNOPSIS
Pester 5 tests for images/nanoserver-base-wow64/Wow64.psm1: PE and api-set schema parsing, and the forwarder DLLs it
writes (docs/adr/0013).

.DESCRIPTION
The forwarder tests run anywhere. The tests that read Windows' own files need Windows, and the one that loads a
generated forwarder in a 32-bit process needs WoW64 (C:\Windows\SysWOW64\WindowsPowerShell), as on GitHub's
windows-latest runners; they are skipped elsewhere. Get-Wow64Plan and Export-Wow64Layer are checked end to end by the
image build and images/nanoserver-base-wow64/smoke-test.ps1.

.EXAMPLE
Invoke-Pester -Path tests/Wow64.Tests.ps1 -Output Detailed
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in BeforeDiscovery and BeforeAll are used in the It blocks, which PSScriptAnalyzer cannot follow')]
param()

BeforeDiscovery {
    $onWindows = $IsWindows -or $PSVersionTable.PSEdition -eq 'Desktop'
    $windir = $(if ($onWindows) { $env:SystemRoot } else { '' })
    $hasWow64 = $onWindows -and (Test-Path (Join-Path $windir 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'))
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../images/nanoserver-base-wow64/Wow64.psm1') -Force
    $work = Join-Path ([IO.Path]::GetTempPath()) "wow64-tests-$([guid]::NewGuid().ToString('n'))"
    New-Item -ItemType Directory -Path $work | Out-Null
    $forwarders = [ordered]@{
        'CharUpperW' = 'kernelbase.CharUpperW'
        'AddAtomA' = 'kernel32.AddAtomA'
        'Zeta' = 'api-ms-win-core-string-l2-1-0.CharLowerW'
        'alpha' = 'kernel32.GetTickCount'
    }
    $dll = Join-Path $work 'wow64test.dll'
    New-ForwarderDll -Path $dll -Forwarders $forwarders
    $info = Get-PeInfo -Path $dll
}

AfterAll {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}

Describe 'New-ForwarderDll' {
    It 'writes a 32-bit (i386) DLL' {
        $info.Machine | Should -Be 0x14C
        $bytes = [IO.File]::ReadAllBytes($dll)
        $pe = [BitConverter]::ToInt32($bytes, 60)
        # IMAGE_FILE_DLL is set, and the optional header is PE32
        [BitConverter]::ToUInt16($bytes, $pe + 22) -band 0x2000 | Should -Be 0x2000
        [BitConverter]::ToUInt16($bytes, $pe + 24) | Should -Be 0x10B
    }

    It 'has no imports and no entry point' {
        $info.Imports.Count | Should -Be 0
        $info.DelayImports.Count | Should -Be 0
        $bytes = [IO.File]::ReadAllBytes($dll)
        [BitConverter]::ToUInt32($bytes, [BitConverter]::ToInt32($bytes, 60) + 24 + 16) | Should -Be 0
    }

    It 'exports <Name> as a forwarder to <Target>' -ForEach @(
        @{ Name = 'CharUpperW'; Target = 'kernelbase.CharUpperW' }
        @{ Name = 'AddAtomA'; Target = 'kernel32.AddAtomA' }
        @{ Name = 'Zeta'; Target = 'api-ms-win-core-string-l2-1-0.CharLowerW' }
        @{ Name = 'alpha'; Target = 'kernel32.GetTickCount' }
    ) {
        $info.Exports[$Name] | Should -BeExactly $Target
    }

    It 'exports nothing else' {
        $info.Exports.Count | Should -Be $forwarders.Count
    }

    It 'sorts the name table by byte value, as the loader''s binary search needs' {
        $bytes = [IO.File]::ReadAllBytes($dll)
        # The single section starts at RVA 0x1000 and file offset 0x200, so file offset = RVA - 0xE00
        $exportDir = 0x200
        $count = [BitConverter]::ToUInt32($bytes, $exportDir + 24)
        $namesRva = [BitConverter]::ToUInt32($bytes, $exportDir + 32)
        $names = for ($i = 0; $i -lt $count; $i++) {
            $o = [BitConverter]::ToUInt32($bytes, $namesRva - 0xE00 + 4 * $i) - 0xE00
            [Text.Encoding]::ASCII.GetString($bytes, $o, [Array]::IndexOf($bytes, [byte]0, [int]$o) - $o)
        }
        $sorted = [string[]]@($names)
        [Array]::Sort($sorted, [StringComparer]::Ordinal)
        $names | Should -Be $sorted
        $names[0] | Should -BeExactly 'AddAtomA'
        $names[-1] | Should -BeExactly 'alpha'
    }

    It 'writes the same bytes every time' {
        # Same file name, because the DLL's own name is in its export directory
        $again = Join-Path (New-Item -ItemType Directory -Path (Join-Path $work 'again')) 'wow64test.dll'
        New-ForwarderDll -Path $again -Forwarders $forwarders
        (Get-FileHash $again).Hash | Should -Be (Get-FileHash $dll).Hash
    }

    It 'rejects a target that is not module.function: <Target>' -ForEach @(
        @{ Target = 'CharUpperW' }, @{ Target = 'kernel32.' }, @{ Target = 'kernel 32.Foo' }
    ) {
        { New-ForwarderDll -Path (Join-Path $work 'bad.dll') -Forwarders @{ Foo = $Target } } | Should -Throw
    }

    It 'rejects an empty export list' {
        { New-ForwarderDll -Path (Join-Path $work 'empty.dll') -Forwarders @{} } | Should -Throw
    }
}

Describe 'Resolve-ApiSetHost' {
    BeforeAll {
        $schema = @{
            'api-ms-win-core-string-l2-1' = @([pscustomobject]@{ Alias = ''; Host = 'kernelbase.dll' })
            'api-ms-win-core-file-ansi-l1-1' = @(
                [pscustomobject]@{ Alias = ''; Host = 'kernel32legacy.dll' }
                [pscustomobject]@{ Alias = 'kernel32legacy.dll'; Host = 'kernelbase.dll' }
            )
            'api-ms-win-gdi-internal-uap-l1-1' = @([pscustomobject]@{ Alias = ''; Host = '' })
        }
    }

    It 'resolves <Name> imported by <Importer> to <Expected>' -ForEach @(
        @{ Name = 'api-ms-win-core-string-l2-1-0.dll'; Importer = 'user32.dll'; Expected = 'kernelbase.dll' }
        @{ Name = 'API-MS-Win-Core-String-L2-1-7'; Importer = ''; Expected = 'kernelbase.dll' }
        @{ Name = 'api-ms-win-core-file-ansi-l1-1-0.dll'; Importer = 'ucrtbase.dll'; Expected = 'kernel32legacy.dll' }
        @{ Name = 'api-ms-win-core-file-ansi-l1-1-0.dll'; Importer = 'kernel32legacy.dll'; Expected = 'kernelbase.dll' }
        @{ Name = 'KERNEL32.dll'; Importer = ''; Expected = 'kernel32.dll' }
        @{ Name = 'msvcrt'; Importer = ''; Expected = 'msvcrt.dll' }
    ) {
        Resolve-ApiSetHost -Schema $schema -Name $Name -Importer $Importer | Should -BeExactly $Expected
    }

    It 'returns nothing for <Name>' -ForEach @(
        @{ Name = 'api-ms-win-gdi-internal-uap-l1-1-0.dll' }, @{ Name = 'ext-ms-win-not-there-l1-1-0.dll' }
    ) {
        Resolve-ApiSetHost -Schema $schema -Name $Name | Should -BeNullOrEmpty
    }
}

Describe 'Windows'' own files' -Skip:(-not $onWindows) {
    It 'reads this Windows'' api-set schema' {
        $schema = Get-ApiSetSchema -Path (Join-Path $env:SystemRoot 'System32\apisetschema.dll')
        $schema.Count | Should -BeGreaterThan 500
        Resolve-ApiSetHost -Schema $schema -Name 'api-ms-win-core-synch-l1-2-0.dll' | Should -Be 'kernelbase.dll'
    }

    It 'reads the 64-bit kernel32.dll' {
        $k = Get-PeInfo -Path (Join-Path $env:SystemRoot 'System32\kernel32.dll')
        $k.Machine | Should -Be 0x8664
        $k.Exports.ContainsKey('CreateFileW') | Should -BeTrue
        @($k.Imports.Keys) | Should -Contain 'ntdll.dll'
    }

    It 'reads the 32-bit kernel32.dll, with its forwarders' -Skip:(-not $hasWow64) {
        $k = Get-PeInfo -Path (Join-Path $env:SystemRoot 'SysWOW64\kernel32.dll')
        $k.Machine | Should -Be 0x14C
        $k.Exports.ContainsKey('CreateFileW') | Should -BeTrue
        @($k.Exports.Values | Where-Object { $_ }).Count | Should -BeGreaterThan 100
    }
}

Describe 'A forwarder DLL in a real 32-bit process' -Skip:(-not $hasWow64) {
    It 'loads, and GetProcAddress follows each forwarder to the function' {
        # 32-bit Windows PowerShell loads the DLL; GetProcAddress resolves the forwarder chain or returns 0
        $ps32 = Join-Path $env:SystemRoot 'SysWOW64\WindowsPowerShell\v1.0\powershell.exe'
        $script = @'
Add-Type -Namespace W -Name K -MemberDefinition '[DllImport("kernel32", SetLastError=true, CharSet=CharSet.Unicode)] public static extern IntPtr LoadLibraryW(string p); [DllImport("kernel32", CharSet=CharSet.Ansi)] public static extern IntPtr GetProcAddress(IntPtr h, string n);'
$h = [W.K]::LoadLibraryW('DLL')
if ($h -eq [IntPtr]::Zero) { 'load failed ' + [Runtime.InteropServices.Marshal]::GetLastWin32Error(); exit 1 }
[IntPtr]::Size
foreach ($n in 'CharUpperW', 'AddAtomA', 'Zeta', 'alpha') { $n + ' ' + ([W.K]::GetProcAddress($h, $n) -ne [IntPtr]::Zero) }
'@.Replace('DLL', $dll)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
        $output = & $ps32 -NoProfile -NonInteractive -EncodedCommand $encoded
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        $output | Should -Be @('4', 'CharUpperW True', 'AddAtomA True', 'Zeta True', 'alpha True')
    }
}
