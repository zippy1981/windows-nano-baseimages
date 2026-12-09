<#
.SYNOPSIS
Builds the 32-bit (WoW64) layer for Nano Server from a Server Core SysWOW64: which files to keep, and the forwarder DLLs
that stand in for the 32-bit DLLs Nano Server can't run (docs/adr/0013).

.DESCRIPTION
Nano Server's kernel and loader run 32-bit programs once the WoW64 files are present, but two things differ from Server
Core:

- Nano Server's api-set schema maps some kernel32 and advapi32 contracts (the ANSI, legacy and obsolete ones) to
  kernel32legacy.dll and advapi32legacy.dll, which have no 32-bit builds. The 32-bit ucrtbase, user32, oleaut32 and
  others import those contracts, so they fail with 0xC0000135. New-ForwarderDll writes a 32-bit kernel32legacy.dll and
  advapi32legacy.dll whose exports forward to the 32-bit kernel32 and advapi32 (or wherever the Server Core schema
  says those forward them).
- The 32-bit user32.dll and gdi32.dll need win32k, which a Nano Server container doesn't set up, so their DllMain fails
  with 0xC0000142. Nano Server's own 64-bit user32 is a reverse forwarder in System32\forwarders; its forwarded
  exports (CharUpperW and the other string helpers) are copied into a 32-bit user32.dll that forwards the same way.
  Its stubbed exports aren't, so a program that needs a real window still fails, with 0xC0000139.

Everything runs on Windows PowerShell 5.1 in a Server Core build stage. The PE and api-set parsing only reads files.

.EXAMPLE
Import-Module .\Wow64.psm1
Export-Wow64Layer -Wow64Directory C:\Windows\SysWOW64 -Wow64HostDirectory C:\Windows\System32 -NanoDirectory C:\nano -Destination C:\wow64
#>

Set-StrictMode -Version 3.0

# The 64-bit DLLs in System32 that make up WoW64 on amd64. xtajit and wowarmhw are for ARM64 hosts and aren't needed.
$script:Wow64HostDlls = @('wow64.dll', 'wow64base.dll', 'wow64con.dll', 'wow64cpu.dll', 'wow64win.dll')

function Get-RvaOffset {
    # Maps an RVA to a file offset through the section table
    param([object[]] $Sections, [uint32] $Rva)
    foreach ($s in $Sections) {
        $size = [Math]::Max($s.VirtualSize, $s.RawSize)
        if ($Rva -ge $s.VirtualAddress -and $Rva -lt $s.VirtualAddress + $size) { return [int]($Rva - $s.VirtualAddress + $s.RawPointer) }
    }
    if ($Rva -lt $Sections[0].RawPointer) { return [int]$Rva }
    throw ('RVA 0x{0:X} is outside every section' -f $Rva)
}

function Get-AsciiZ {
    param([byte[]] $Bytes, [int] $Offset)
    $end = [Array]::IndexOf($Bytes, [byte]0, $Offset)
    [Text.Encoding]::ASCII.GetString($Bytes, $Offset, $end - $Offset)
}

function Get-PeInfo {
    <#
    .SYNOPSIS
    Reads a PE file's machine type, its imports (static and delay-load) and its named exports, with forwarders.
    .OUTPUTS
    An object with Machine (for example 0x14C for i386), Imports and DelayImports (ordered: DLL name -> imported
    names), Exports (hashtable: name -> forwarder string, or $null for code), and Sections.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    $b = [IO.File]::ReadAllBytes($Path)
    if ($b.Length -lt 64 -or $b[0] -ne 0x4D -or $b[1] -ne 0x5A) { throw "$Path is not a PE file" }
    $pe = [BitConverter]::ToInt32($b, 60)
    if ([BitConverter]::ToUInt32($b, $pe) -ne 0x4550) { throw "$Path has no PE signature" }
    $machine = [BitConverter]::ToUInt16($b, $pe + 4)
    $sectionCount = [BitConverter]::ToUInt16($b, $pe + 6)
    $optSize = [BitConverter]::ToUInt16($b, $pe + 20)
    $opt = $pe + 24
    $is64 = [BitConverter]::ToUInt16($b, $opt) -eq 0x20B
    $dirs = $opt + $(if ($is64) { 112 } else { 96 })
    $sections = for ($i = 0; $i -lt $sectionCount; $i++) {
        $s = $opt + $optSize + 40 * $i
        [pscustomobject]@{
            Name = [Text.Encoding]::ASCII.GetString($b, $s, 8).TrimEnd([char]0)
            VirtualSize = [BitConverter]::ToUInt32($b, $s + 8)
            VirtualAddress = [BitConverter]::ToUInt32($b, $s + 12)
            RawSize = [BitConverter]::ToUInt32($b, $s + 16)
            RawPointer = [BitConverter]::ToUInt32($b, $s + 20)
        }
    }
    $sections = @($sections)
    $dir = { param($n) @([BitConverter]::ToUInt32($b, $dirs + 8 * $n), [BitConverter]::ToUInt32($b, $dirs + 8 * $n + 4)) }
    $thunkSize = $(if ($is64) { 8 } else { 4 })

    $exports = @{}
    $exp = & $dir 0
    if ($exp[0] -and $exp[1]) {
        $e = Get-RvaOffset $sections $exp[0]
        $count = [BitConverter]::ToUInt32($b, $e + 24)
        $functions = Get-RvaOffset $sections ([BitConverter]::ToUInt32($b, $e + 28))
        $names = Get-RvaOffset $sections ([BitConverter]::ToUInt32($b, $e + 32))
        $ordinals = Get-RvaOffset $sections ([BitConverter]::ToUInt32($b, $e + 36))
        # The names and forwarder strings are almost always in the export directory's own section, so this loop maps
        # their RVAs with that section's delta and only calls Get-RvaOffset for the rest (function calls are slow in 5.1)
        $exportSection = $sections | Where-Object { $exp[0] -ge $_.VirtualAddress -and $exp[0] -lt $_.VirtualAddress + [Math]::Max($_.VirtualSize, $_.RawSize) } | Select-Object -First 1
        $lo = [long]$exportSection.VirtualAddress
        $hi = $lo + [Math]::Max($exportSection.VirtualSize, $exportSection.RawSize)
        $delta = [long]$exportSection.RawPointer - $lo
        for ($i = 0; $i -lt $count; $i++) {
            $r = [BitConverter]::ToUInt32($b, $names + 4 * $i)
            $o = $(if ($r -ge $lo -and $r -lt $hi) { [int]($r + $delta) } else { Get-RvaOffset $sections $r })
            $name = [Text.Encoding]::ASCII.GetString($b, $o, [Array]::IndexOf($b, [byte]0, $o) - $o)
            $index = [BitConverter]::ToUInt16($b, $ordinals + 2 * $i)
            $rva = [BitConverter]::ToUInt32($b, $functions + 4 * $index)
            # A function RVA inside the export directory is a forwarder string, such as "kernelbase.CharUpperW"
            $forwarder = $null
            if ($rva -ge $exp[0] -and $rva -lt $exp[0] + $exp[1]) {
                $o = [int]($rva + $delta)
                $forwarder = [Text.Encoding]::ASCII.GetString($b, $o, [Array]::IndexOf($b, [byte]0, $o) - $o)
            }
            $exports[$name] = $forwarder
        }
    }

    $readThunks = {
        param([uint32] $Rva)
        $list = [Collections.Generic.List[string]]::new()
        if (-not $Rva) { return , $list }
        $t = Get-RvaOffset $sections $Rva
        # As for the exports: the hint/name entries are usually in the thunk table's section
        $delta = [long]$t - $Rva
        $tableSection = $sections | Where-Object { $Rva -ge $_.VirtualAddress -and $Rva -lt $_.VirtualAddress + [Math]::Max($_.VirtualSize, $_.RawSize) } | Select-Object -First 1
        $lo = [long]$tableSection.VirtualAddress
        $hi = $lo + [Math]::Max($tableSection.VirtualSize, $tableSection.RawSize)
        while ($true) {
            $value = $(if ($is64) { [BitConverter]::ToUInt64($b, $t) } else { [uint64][BitConverter]::ToUInt32($b, $t) })
            if ($value -eq 0) { break }
            $byOrdinal = $(if ($is64) { ($value -band 0x8000000000000000) -ne 0 } else { ($value -band 0x80000000) -ne 0 })
            if (-not $byOrdinal) {
                $r = [long]($value -band 0x7FFFFFFF)
                $o = $(if ($r -ge $lo -and $r -lt $hi) { [int]($r + $delta) } else { Get-RvaOffset $sections ([uint32]$r) }) + 2
                $list.Add([Text.Encoding]::ASCII.GetString($b, $o, [Array]::IndexOf($b, [byte]0, $o) - $o))
            }
            $t += $thunkSize
        }
        , $list
    }

    $imports = [ordered]@{}
    $imp = & $dir 1
    if ($imp[0]) {
        $d = Get-RvaOffset $sections $imp[0]
        while ([BitConverter]::ToUInt32($b, $d + 12)) {
            $name = Get-AsciiZ $b (Get-RvaOffset $sections ([BitConverter]::ToUInt32($b, $d + 12)))
            $lookup = [BitConverter]::ToUInt32($b, $d)
            if (-not $lookup) { $lookup = [BitConverter]::ToUInt32($b, $d + 16) }
            $imports[$name] = & $readThunks $lookup
            $d += 20
        }
    }

    $delayImports = [ordered]@{}
    $delay = & $dir 13
    if ($delay[0]) {
        $d = Get-RvaOffset $sections $delay[0]
        while ([BitConverter]::ToUInt32($b, $d + 4)) {
            $name = Get-AsciiZ $b (Get-RvaOffset $sections ([BitConverter]::ToUInt32($b, $d + 4)))
            $delayImports[$name] = & $readThunks ([BitConverter]::ToUInt32($b, $d + 16))
            $d += 32
        }
    }

    [pscustomobject]@{ Machine = $machine; Imports = $imports; DelayImports = $delayImports; Exports = $exports; Sections = $sections }
}

function Get-ApiSetSchema {
    <#
    .SYNOPSIS
    Reads an api-set schema (version 6, Windows 10 and later) from apisetschema.dll.
    .OUTPUTS
    A hashtable from the contract name without its last version number (for example api-ms-win-core-file-l1-2) to its
    values, each an object with Alias (an importing DLL that gets this host, or empty for the default) and Host.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)

    $b = [IO.File]::ReadAllBytes($Path)
    $section = (Get-PeInfo -Path $Path).Sections | Where-Object { $_.Name -eq '.apiset' }
    if (-not $section) { throw "$Path has no .apiset section" }
    $base = [int]$section.RawPointer
    $read = { param($o) [BitConverter]::ToUInt32($b, $base + $o) }
    $string = { param($o, $n) [Text.Encoding]::Unicode.GetString($b, $base + $o, $n) }
    if ((& $read 0) -ne 6) { throw "$Path has api-set schema version $(& $read 0), expected 6" }
    $count = & $read 12
    $entries = & $read 16
    $schema = @{}
    for ($i = 0; $i -lt $count; $i++) {
        $e = $entries + 24 * $i
        $name = (& $string (& $read ($e + 4)) (& $read ($e + 12))).ToLowerInvariant()
        $valueOffset = & $read ($e + 16)
        $values = for ($j = 0; $j -lt (& $read ($e + 20)); $j++) {
            $v = $valueOffset + 20 * $j
            [pscustomobject]@{
                Alias = (& $string (& $read ($v + 4)) (& $read ($v + 8))).ToLowerInvariant()
                Host = (& $string (& $read ($v + 12)) (& $read ($v + 16))).ToLowerInvariant()
            }
        }
        $schema[$name] = @($values)
    }
    $schema
}

function Resolve-ApiSetHost {
    <#
    .SYNOPSIS
    Returns the DLL a module name loads, as the loader resolves it: an api-ms- or ext-ms- contract goes to its host in
    the schema (the importer's alias first), and any other name is returned as it is. Returns $null for a contract
    that's missing or has no host.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Schema,
        [Parameter(Mandatory)] [string] $Name,
        [string] $Importer = ''
    )
    $n = $Name.ToLowerInvariant()
    if ($n.EndsWith('.dll')) { $n = $n.Substring(0, $n.Length - 4) }
    elseif (-not ($n.StartsWith('api-') -or $n.StartsWith('ext-')) -and [IO.Path]::HasExtension($n)) { return $n }
    if (-not ($n.StartsWith('api-') -or $n.StartsWith('ext-'))) { return "$n.dll" }
    $values = $Schema[$n.Substring(0, $n.LastIndexOf('-'))]
    if (-not $values) { return $null }
    $alias = @($values | Where-Object { $_.Alias -and $_.Alias -eq $Importer.ToLowerInvariant() })
    $chosen = $(if ($alias) { $alias[0] } else { $values[0] })
    if ($chosen.Host) { $chosen.Host } else { $null }
}

function New-ForwarderDll {
    <#
    .SYNOPSIS
    Writes a 32-bit (i386) DLL that holds nothing but an export table of forwarders, such as CharUpperW ->
    api-ms-win-core-string-l2-1-0.CharUpperW. It has no code, no imports and no entry point.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Forwarders
    )
    if ($Forwarders.Count -eq 0) { throw 'A forwarder DLL needs at least one export' }
    $ascii = [Text.Encoding]::ASCII
    # The loader binary-searches the name table, so it is sorted by byte value
    $names = [string[]]@($Forwarders.Keys)
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $n = $names.Count
    $sectionRva = 0x1000
    $headerSize = 0x200
    $strings = 40 + 10 * $n
    $blob = [IO.MemoryStream]::new()
    $add = { param($s) $rva = $sectionRva + $strings + $blob.Length; $bytes = $ascii.GetBytes($s + [char]0); $blob.Write($bytes, 0, $bytes.Length); $rva }
    $nameRva = & $add ([IO.Path]::GetFileName($Path))
    $nameRvas = foreach ($k in $names) { & $add $k }
    $forwardRvas = foreach ($k in $names) {
        $target = [string]$Forwarders[$k]
        if ($target -notmatch '^[\w.-]+\.[\w@?$]+$') { throw "Forwarder for $k is not module.function: $target" }
        & $add $target
    }
    $data = [byte[]]::new($strings + $blob.Length)
    [Array]::Copy($blob.ToArray(), 0, $data, $strings, $blob.Length)
    $put = { param([byte[]] $buffer, [int] $offset, $value, [int] $size) [Array]::Copy([BitConverter]::GetBytes($value), 0, $buffer, $offset, $size) }
    # IMAGE_EXPORT_DIRECTORY: the timestamp stays 0 so the file is the same on every build
    & $put $data 12 ([uint32]$nameRva) 4
    & $put $data 16 ([uint32]1) 4
    & $put $data 20 ([uint32]$n) 4
    & $put $data 24 ([uint32]$n) 4
    & $put $data 28 ([uint32]($sectionRva + 40)) 4
    & $put $data 32 ([uint32]($sectionRva + 40 + 4 * $n)) 4
    & $put $data 36 ([uint32]($sectionRva + 40 + 8 * $n)) 4
    for ($i = 0; $i -lt $n; $i++) {
        & $put $data (40 + 4 * $i) ([uint32]$forwardRvas[$i]) 4
        & $put $data (40 + 4 * $n + 4 * $i) ([uint32]$nameRvas[$i]) 4
        & $put $data (40 + 8 * $n + 2 * $i) ([uint16]$i) 2
    }
    $rawSize = [int]([Math]::Ceiling($data.Length / 0x200) * 0x200)
    $imageSize = $sectionRva + [int]([Math]::Ceiling($data.Length / 0x1000) * 0x1000)
    $file = [byte[]]::new($headerSize + $rawSize)
    $file[0] = 0x4D; $file[1] = 0x5A
    & $put $file 60 ([int]64) 4
    $pe = 64
    & $put $file $pe ([uint32]0x4550) 4
    # IMAGE_FILE_HEADER: i386, one section, a PE32 optional header; EXECUTABLE_IMAGE | 32BIT_MACHINE | DLL
    & $put $file ($pe + 4) ([uint16]0x14C) 2
    & $put $file ($pe + 6) ([uint16]1) 2
    & $put $file ($pe + 20) ([uint16]224) 2
    & $put $file ($pe + 22) ([uint16]0x2102) 2
    $o = $pe + 24
    & $put $file $o ([uint16]0x10B) 2
    & $put $file ($o + 4) ([uint32]$rawSize) 4            # SizeOfCode
    & $put $file ($o + 28) ([uint32]0x10000000) 4         # ImageBase
    & $put $file ($o + 32) ([uint32]0x1000) 4             # SectionAlignment
    & $put $file ($o + 36) ([uint32]0x200) 4              # FileAlignment
    & $put $file ($o + 40) ([uint16]6) 2                  # OS version 6.0
    & $put $file ($o + 48) ([uint16]6) 2                  # subsystem version 6.0
    & $put $file ($o + 56) ([uint32]$imageSize) 4
    & $put $file ($o + 60) ([uint32]$headerSize) 4
    & $put $file ($o + 68) ([uint16]3) 2                  # console subsystem
    & $put $file ($o + 70) ([uint16]0x0140) 2             # DYNAMIC_BASE | NX_COMPAT; nothing needs relocating
    & $put $file ($o + 72) ([uint32]0x100000) 4
    & $put $file ($o + 76) ([uint32]0x1000) 4
    & $put $file ($o + 80) ([uint32]0x100000) 4
    & $put $file ($o + 84) ([uint32]0x1000) 4
    & $put $file ($o + 92) ([uint32]16) 4                 # NumberOfRvaAndSizes
    & $put $file ($o + 96) ([uint32]$sectionRva) 4        # export directory
    & $put $file ($o + 100) ([uint32]$data.Length) 4
    $s = $o + 224
    [Array]::Copy($ascii.GetBytes('.edata'), 0, $file, $s, 6)
    & $put $file ($s + 8) ([uint32]$data.Length) 4
    & $put $file ($s + 12) ([uint32]$sectionRva) 4
    & $put $file ($s + 16) ([uint32]$rawSize) 4
    & $put $file ($s + 20) ([uint32]$headerSize) 4
    & $put $file ($s + 36) ([uint32]0x40000040) 4          # INITIALIZED_DATA | MEM_READ
    [Array]::Copy($data, 0, $file, $headerSize, $data.Length)
    if ($PSCmdlet.ShouldProcess($Path, 'Write forwarder DLL')) { [IO.File]::WriteAllBytes($Path, $file) }
}

function Get-Wow64Plan {
    <#
    .SYNOPSIS
    Works out the 32-bit layer: the SysWOW64 files to copy, the ones left out and why, and the forwarder DLLs to write.
    .DESCRIPTION
    The candidates are the 32-bit counterparts of the files Nano Server ships in System32 (and its forwarders and
    downlevel folders), plus everything they import. A file is left out if any static import can't load on Nano
    Server: a contract with no host in Nano Server's schema, a DLL that's left out, or a function the DLL doesn't
    export. That repeats until nothing changes. user32.dll and each <name>legacy.dll are always forwarders.
    #>
    [CmdletBinding()]
    param(
        # Server Core's C:\Windows\SysWOW64
        [Parameter(Mandatory)] [string] $Wow64Directory,
        # Server Core's apisetschema.dll, used to see where the 32-bit kernel32 sends each forwarded export
        [Parameter(Mandatory)] [string] $HostApiSetSchema,
        # Nano Server's apisetschema.dll, which decides what loads in the container
        [Parameter(Mandatory)] [string] $NanoApiSetSchema,
        # Nano Server's System32\forwarders\user32.dll
        [Parameter(Mandatory)] [string] $NanoUser32,
        # Nano Server's System32\kernel32legacy.dll and advapi32legacy.dll
        [Parameter(Mandatory)] [string[]] $NanoLegacy,
        # The file names in Nano Server's System32, System32\forwarders and System32\downlevel
        [Parameter(Mandatory)] [string[]] $NanoFileName
    )

    $nano = Get-ApiSetSchema -Path $NanoApiSetSchema
    $hostSchema = Get-ApiSetSchema -Path $HostApiSetSchema
    $present = @{}
    Get-ChildItem -File -Path $Wow64Directory | ForEach-Object { $present[$_.Name.ToLowerInvariant()] = $_.Name }
    $info = @{}
    $peInfo = {
        param($name)
        if (-not $info.ContainsKey($name)) { $info[$name] = Get-PeInfo -Path (Join-Path $Wow64Directory $present[$name]) }
        $info[$name]
    }

    # user32.dll: the exports Nano Server's own user32 forwards, where the target loads in 32 bits
    $user32 = [ordered]@{}
    $user32Info = Get-PeInfo -Path $NanoUser32
    foreach ($name in ($user32Info.Exports.Keys | Sort-Object)) {
        $target = $user32Info.Exports[$name]
        if (-not $target) { continue }
        $module, $function = $target -split '\.(?=[^.]+$)'
        $hostDll = Resolve-ApiSetHost -Schema $nano -Name $module -Importer 'user32.dll'
        if ($hostDll -and $present.ContainsKey($hostDll) -and (& $peInfo $hostDll).Exports.ContainsKey($function)) { $user32[$name] = $target }
    }
    if (-not $user32.Contains('CharUpperW')) { throw 'Nano Server''s user32 forwarders no longer include CharUpperW; check the forwarder rule' }

    # Nano Server moves parts of kernel32 and advapi32 into kernel32legacy.dll and advapi32legacy.dll, and its schema
    # sends some contracts there. Neither has a 32-bit build, so each gets a forwarder to the 32-bit DLL it came from.
    $legacyOf = [ordered]@{}
    foreach ($path in $NanoLegacy) {
        $legacyName = [IO.Path]::GetFileName($path).ToLowerInvariant()
        if ($legacyName -notmatch '^(\w+)legacy\.dll$') { throw "$path is not a <name>legacy.dll" }
        $legacyOf[$legacyName] = [pscustomobject]@{
            Real = "$($Matches[1]).dll"
            Contracts = [Collections.Generic.HashSet[string]]::new([string[]]@($nano.Keys | Where-Object { @($nano[$_] | Where-Object { $_.Host -eq $legacyName }).Count }))
            Names = [Collections.Generic.HashSet[string]]::new([string[]]@((Get-PeInfo -Path $path).Exports.Keys))
        }
    }
    $generated = @('user32.dll') + @($legacyOf.Keys)

    $candidates = [Collections.Generic.HashSet[string]]::new()
    foreach ($f in $NanoFileName) {
        $l = $f.ToLowerInvariant()
        if ($present.ContainsKey($l) -and $l -match '\.(dll|exe|drv)$' -and $l -notin $generated) { [void]$candidates.Add($l) }
    }
    # Everything the candidates import, recursively
    $queue = [Collections.Generic.Queue[string]]::new([string[]]@($candidates))
    while ($queue.Count) {
        $f = $queue.Dequeue()
        foreach ($module in (& $peInfo $f).Imports.Keys) {
            $h = Resolve-ApiSetHost -Schema $nano -Name $module -Importer $f
            if ($h -and $present.ContainsKey($h) -and $h -notin $generated -and $candidates.Add($h)) { $queue.Enqueue($h) }
        }
    }
    # Each legacy DLL's exports: Nano Server's 64-bit list, plus any name a candidate imports through its contracts
    foreach ($f in $candidates) {
        foreach ($entry in (& $peInfo $f).Imports.GetEnumerator()) {
            $m = $entry.Key.ToLowerInvariant() -replace '\.dll$'
            if (-not $m.Contains('-')) { continue }
            foreach ($l in $legacyOf.Values) { if ($l.Contracts.Contains($m.Substring(0, $m.LastIndexOf('-')))) { foreach ($i in $entry.Value) { [void]$l.Names.Add($i) } } }
        }
    }
    $forwarders = [ordered]@{ 'user32.dll' = $user32 }
    foreach ($legacyName in $legacyOf.Keys) {
        $l = $legacyOf[$legacyName]
        $real = & $peInfo $l.Real
        $map = [ordered]@{}
        foreach ($name in ($l.Names | Sort-Object)) {
            if (-not $real.Exports.ContainsKey($name)) { continue }
            $target = $real.Exports[$name]
            if (-not $target) { $map[$name] = ($l.Real -replace '\.dll$') + ".$name"; continue }
            # The real DLL forwards it to a contract: follow it as Server Core would, never back through a legacy DLL
            $module, $function = $target -split '\.(?=[^.]+$)'
            $h = Resolve-ApiSetHost -Schema $hostSchema -Name $module -Importer $l.Real
            if ($h -and $present.ContainsKey($h) -and -not $legacyOf.Contains($h)) { $map[$name] = ($h -replace '\.dll$') + ".$function" }
        }
        $forwarders[$legacyName] = $map
    }

    # Export names by DLL for the generated forwarders, and each import's host, resolved once
    $forwarderExports = @{}
    foreach ($entry in $forwarders.GetEnumerator()) {
        $forwarderExports[$entry.Key] = @{}
        foreach ($k in $entry.Value.Keys) { $forwarderExports[$entry.Key][$k] = $true }
    }
    $hosts = @{}
    $keep = [Collections.Generic.HashSet[string]]::new([string[]]@($candidates))
    $dropped = [ordered]@{}
    do {
        $changed = $false
        foreach ($f in @($keep | Sort-Object)) {
            $problems = foreach ($entry in (& $peInfo $f).Imports.GetEnumerator()) {
                $key = "$f|$($entry.Key)"
                if (-not $hosts.ContainsKey($key)) { $hosts[$key] = Resolve-ApiSetHost -Schema $nano -Name $entry.Key -Importer $f }
                $h = $hosts[$key]
                if (-not $h) { "$($entry.Key) has no host on Nano Server"; continue }
                if ($forwarderExports.ContainsKey($h)) { $exports = $forwarderExports[$h] }
                elseif ($keep.Contains($h)) { $exports = (& $peInfo $h).Exports }
                else { "$h is left out"; continue }
                $missing = @(foreach ($i in $entry.Value) { if (-not $exports.ContainsKey($i)) { $i } })
                if ($missing) { "$h lacks $(($missing | Select-Object -First 3) -join ', ')" + $(if ($missing.Count -gt 3) { " and $($missing.Count - 3) more" } else { '' }) }
            }
            if ($problems) {
                [void]$keep.Remove($f)
                $dropped[$present[$f]] = @($problems)
                $changed = $true
            }
        }
    } while ($changed)

    [pscustomobject]@{
        Keep = @($keep | ForEach-Object { $present[$_] } | Sort-Object)
        Dropped = $dropped
        Forwarders = $forwarders
    }
}

function Export-Wow64Layer {
    <#
    .SYNOPSIS
    Writes the WoW64 layer to -Destination: Windows\System32 (the 64-bit WoW64 DLLs), Windows\SysWOW64 (the kept
    32-bit files, their en-US resources and the forwarders) and tools\licenses\wow64 (NOTICE.txt and manifest.json).
    #>
    [CmdletBinding()]
    param(
        # Server Core's C:\Windows\SysWOW64
        [Parameter(Mandatory)] [string] $Wow64Directory,
        # Server Core's C:\Windows\System32, for the 64-bit WoW64 DLLs and apisetschema.dll
        [Parameter(Mandatory)] [string] $Wow64HostDirectory,
        # A folder with Nano Server's apisetschema.dll, kernel32legacy.dll, advapi32legacy.dll, forwarders\user32.dll, and
        # system32-files.txt, which lists the names in its System32, forwarders and downlevel folders
        [Parameter(Mandatory)] [string] $NanoDirectory,
        [Parameter(Mandatory)] [string] $Destination
    )
    $names = @(Get-Content -Path (Join-Path $NanoDirectory 'system32-files.txt') | Where-Object { $_ })
    $plan = Get-Wow64Plan -Wow64Directory $Wow64Directory -HostApiSetSchema (Join-Path $Wow64HostDirectory 'apisetschema.dll') `
        -NanoApiSetSchema (Join-Path $NanoDirectory 'apisetschema.dll') -NanoUser32 (Join-Path $NanoDirectory 'forwarders\user32.dll') `
        -NanoLegacy (Get-ChildItem -Path $NanoDirectory -Filter '*legacy.dll').FullName -NanoFileName $names
    foreach ($required in 'cmd.exe', 'kernel32.dll', 'kernelbase.dll', 'ntdll.dll', 'msvcrt.dll', 'ucrtbase.dll', 'advapi32.dll', 'oleaut32.dll') {
        if ($plan.Keep -notcontains $required) { throw "The 32-bit $required would be left out: $($plan.Dropped[$required] -join '; ')" }
    }

    $system32 = New-Item -ItemType Directory -Force -Path (Join-Path $Destination 'Windows\System32')
    $syswow64 = New-Item -ItemType Directory -Force -Path (Join-Path $Destination 'Windows\SysWOW64\en-US')
    $syswow64 = $syswow64.Parent
    $licenses = New-Item -ItemType Directory -Force -Path (Join-Path $Destination 'tools\licenses\wow64')
    foreach ($dll in $script:Wow64HostDlls) {
        $source = Join-Path $Wow64HostDirectory $dll
        if ((Get-PeInfo -Path $source).Machine -ne 0x8664) { throw "$source is not a 64-bit DLL" }
        Copy-Item -Path $source -Destination $system32.FullName
    }
    $resources = @()
    foreach ($f in $plan.Keep) {
        $source = Join-Path $Wow64Directory $f
        if ((Get-PeInfo -Path $source).Machine -ne 0x14C) { throw "$source is not a 32-bit file" }
        Copy-Item -Path $source -Destination $syswow64.FullName
        $mui = Join-Path $Wow64Directory "en-US\$f.mui"
        if (Test-Path $mui) { Copy-Item -Path $mui -Destination (Join-Path $syswow64.FullName 'en-US'); $resources += "en-US\$f.mui" }
    }
    foreach ($entry in $plan.Forwarders.GetEnumerator()) { New-ForwarderDll -Path (Join-Path $syswow64.FullName $entry.Key) -Forwarders $entry.Value }

    [ordered]@{
        source = 'Windows Server Core C:\Windows\SysWOW64 and the WoW64 DLLs in C:\Windows\System32 (docs/adr/0013)'
        system32 = $script:Wow64HostDlls
        syswow64 = $plan.Keep
        resources = $resources
        forwarders = $plan.Forwarders
        leftOut = $plan.Dropped
    } | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $licenses.FullName 'manifest.json') -Encoding ascii
    Set-Content -Path (Join-Path $licenses.FullName 'NOTICE.txt') -Encoding ascii -Value @(
        'The 32-bit files in C:\Windows\SysWOW64 and the WoW64 DLLs in C:\Windows\System32 (wow64*.dll) are Microsoft',
        'Windows files, copied from the Windows Server Core container image of the same LTSC version, and are used under',
        'the licence terms of the Windows container base images: https://learn.microsoft.com/virtualization/windowscontainers/images-eula',
        'user32.dll, kernel32legacy.dll and advapi32legacy.dll in C:\Windows\SysWOW64 are not Microsoft files. They were',
        'generated during the build from the export tables of Nano Server''s own user32 forwarder and legacy DLLs, and',
        'contain only forwarders.',
        'manifest.json lists every file, the forwarders, and the 32-bit files left out with the reason.')
    $plan
}

Export-ModuleMember -Function Get-PeInfo, Get-ApiSetSchema, Resolve-ApiSetHost, New-ForwarderDll, Get-Wow64Plan, Export-Wow64Layer
