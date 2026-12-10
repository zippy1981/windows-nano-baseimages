<#
.SYNOPSIS
Reports the exploit mitigations Windows executables and DLLs were linked with, and fails when required ones are off.

.DESCRIPTION
Reads each PE file's headers directly, so it runs on Linux as well as Windows and needs no tools. For each file it
reports:

  DynamicBase     IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE: Windows may load it at a random address (ASLR).
  Relocations     The file keeps its base relocations. Without them a DynamicBase image can't actually move, so ASLR
                  is silently off. Older MinGW linkers stripped relocations from executables.
  HighEntropyVA   IMAGE_DLLCHARACTERISTICS_HIGH_ENTROPY_VA: 64-bit ASLR. Only meaningful for 64-bit images.
  NxCompat        IMAGE_DLLCHARACTERISTICS_NX_COMPAT: data pages aren't executable (DEP).
  ControlFlowGuard IMAGE_DLLCHARACTERISTICS_GUARD_CF. MSVC and Clang set it; GCC can't, so it's reported, not required.
  Signed          The file has an Authenticode certificate table. Only its presence is checked here.

Relocations, HighEntropyVA and ControlFlowGuard aren't required of .NET assemblies (the runtime compiles their code
into memory it places itself) or of resource-only DLLs (no code). The Kind column says which a file is.

The checks in -Require must pass for every file. The default requires ASLR (with relocations), 64-bit ASLR and DEP,
which any current MinGW-w64, MSVC, Clang, Go or Rust toolchain produces for 64-bit Windows.

.PARAMETER Path
Files or folders. Folders are searched recursively for *.exe and *.dll.

.PARAMETER Require
The checks that must pass: any of DynamicBase, Relocations, HighEntropyVA, NxCompat, ControlFlowGuard, Signed. Pass
an empty list (-Require @()) to report without failing.

.PARAMETER Exclude
Wildcards matched against each file's path relative to the folder it was found in (or its name, for a file passed
directly). Matching files are reported but never fail the check. Use it for third-party files you ship unchanged.

.EXAMPLE
./scripts/Test-PeHardening.ps1 -Path out/work/stage-static/bin

.EXAMPLE
./scripts/Test-PeHardening.ps1 -Path C:\tools\bin -Require DynamicBase, NxCompat -Exclude 'edit.exe'

.OUTPUTS
One object per file, with the file's path, machine and a boolean per check, plus Failed: the required checks it fails.
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'GitHub workflow commands (::error::) go to the host, not into the output objects')]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory, ValueFromPipeline)]
    [string[]] $Path,

    [ValidateSet('DynamicBase', 'Relocations', 'HighEntropyVA', 'NxCompat', 'ControlFlowGuard', 'Signed')]
    [AllowEmptyCollection()]
    [string[]] $Require = @('DynamicBase', 'Relocations', 'HighEntropyVA', 'NxCompat'),

    [string[]] $Exclude = @()
)

begin {
    $ErrorActionPreference = 'Stop'
    $files = [Collections.Generic.List[object]]::new()

    function Read-PeHeader([string] $File) {
        $stream = [IO.File]::OpenRead($File)
        try {
            $reader = [IO.BinaryReader]::new($stream)
            if ($stream.Length -lt 0x40 -or $reader.ReadUInt16() -ne 0x5A4D) { throw "$File is not a PE file (no MZ header)" }
            $stream.Position = 0x3C
            $peOffset = $reader.ReadUInt32()
            if ($peOffset + 24 -gt $stream.Length) { throw "$File has a PE header offset past the end of the file" }
            $stream.Position = $peOffset
            if ($reader.ReadUInt32() -ne 0x00004550) { throw "$File is not a PE file (no PE signature)" }
            # COFF file header
            $machine = $reader.ReadUInt16()
            $null = $reader.ReadUInt16()        # NumberOfSections
            $null = $reader.ReadBytes(12)       # TimeDateStamp, PointerToSymbolTable, NumberOfSymbols
            $optionalSize = $reader.ReadUInt16()
            $characteristics = $reader.ReadUInt16()
            # Optional header: the data directories start at 96 (PE32) or 112 (PE32+)
            $optionalStart = $stream.Position
            $magic = $reader.ReadUInt16()
            $is64 = switch ($magic) { 0x10B { $false } 0x20B { $true } default { throw ("$File has an unknown optional header magic 0x{0:X}" -f $magic) } }
            $null = $reader.ReadBytes(2)        # MajorLinkerVersion, MinorLinkerVersion
            $sizeOfCode = $reader.ReadUInt32()
            $stream.Position = $optionalStart + 70
            $dllCharacteristics = $reader.ReadUInt16()
            $directoryStart = $optionalStart + ($is64 ? 112 : 96)
            $stream.Position = $directoryStart - 4
            $directoryCount = $reader.ReadUInt32()
            $directory = {
                param([int] $Index)
                if ($Index -ge $directoryCount -or $directoryStart + 8 * $Index + 8 -gt $optionalStart + $optionalSize) { return 0 }
                $stream.Position = $directoryStart + 8 * $Index + 4
                $reader.ReadUInt32()            # the directory's size; 0 means absent
            }
            [pscustomobject]@{
                Machine            = switch ($machine) { 0x8664 { 'x64' } 0xAA64 { 'arm64' } 0x14C { 'x86' } default { '0x{0:X4}' -f $machine } }
                Is64               = $is64
                Characteristics    = $characteristics
                DllCharacteristics = $dllCharacteristics
                SizeOfCode         = $sizeOfCode
                SecuritySize       = & $directory 4
                RelocationSize     = & $directory 5
                ClrHeaderSize      = & $directory 14
            }
        }
        finally { $stream.Dispose() }
    }
}

process {
    foreach ($p in $Path) {
        $item = Get-Item -LiteralPath $p
        if ($item.PSIsContainer) {
            $root = $item.FullName
            Get-ChildItem -LiteralPath $root -Recurse -File -Include *.exe, *.dll |
                ForEach-Object { $files.Add(@{ File = $_.FullName; Name = ([IO.Path]::GetRelativePath($root, $_.FullName) -replace '\\', '/') }) }
        }
        else {
            $files.Add(@{ File = $item.FullName; Name = $item.Name })
        }
    }
}

end {
    if (-not $files.Count) { throw "No .exe or .dll files under $($Path -join ', ')" }
    $failures = 0
    foreach ($f in $files) {
        $h = Read-PeHeader $f.File
        $d = $h.DllCharacteristics
        $result = [ordered]@{
            Name             = $f.Name
            Machine          = $h.Machine
            # Managed: a .NET assembly (it has a CLR header). ResourceOnly: no code at all, such as a message or
            # manifest DLL.
            Kind             = $h.ClrHeaderSize -gt 0 ? 'Managed' : ($h.SizeOfCode -eq 0 ? 'ResourceOnly' : 'Native')
            DynamicBase      = [bool]($d -band 0x0040)
            # IMAGE_FILE_RELOCS_STRIPPED clear and a base relocation directory present
            Relocations      = -not ($h.Characteristics -band 0x0001) -and $h.RelocationSize -gt 0
            HighEntropyVA    = [bool]($d -band 0x0020)
            NxCompat         = [bool]($d -band 0x0100)
            ControlFlowGuard = [bool]($d -band 0x4000)
            Signed           = $h.SecuritySize -gt 0
        }
        $excluded = [bool]($Exclude | Where-Object { $f.Name -like $_ })
        # HighEntropyVA only applies to 64-bit images. A .NET assembly's code is compiled at run time into memory the
        # runtime places, and a resource-only DLL has no code, so relocations and 64-bit ASLR don't apply to either.
        $notApplicable = @(if (-not $h.Is64) { 'HighEntropyVA' }
            if ($result.Kind -ne 'Native') { 'Relocations', 'HighEntropyVA', 'ControlFlowGuard' })
        $failed = @($Require | Where-Object { -not $result[$_] -and $_ -notin $notApplicable })
        $result.Failed = $excluded ? @() : $failed
        $result.Excluded = $excluded
        if ($result.Failed) {
            $failures++
            if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::error title=PE hardening::$($f.Name) lacks $($failed -join ', ')" }
        }
        elseif ($excluded -and $failed -and $env:GITHUB_ACTIONS -eq 'true') {
            Write-Host "::warning title=PE hardening::$($f.Name) (excluded) lacks $($failed -join ', ')"
        }
        [pscustomobject]$result
    }
    $global:LASTEXITCODE = 0
    if ($failures) {
        Write-Error "$failures of $($files.Count) files lack required mitigations ($($Require -join ', '))" -ErrorAction Continue
        # A pwsh step fails on LASTEXITCODE when it ends, after the caller has printed the results
        $global:LASTEXITCODE = 1
    }
}
