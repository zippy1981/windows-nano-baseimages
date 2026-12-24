<#
.SYNOPSIS
    Helpers for the curl probes (issue 11): parse curl -V and curl --help output into inventories, and read a PE
    file's machine type and imported DLLs without binutils.
#>
Set-StrictMode -Version Latest

function ConvertFrom-CurlVersion {
    <#
    .SYNOPSIS
        Parses curl -V output into version, libcurl, TLS backend, libraries, protocols and features.
    .PARAMETER Text
        The raw output of curl -V.
    .EXAMPLE
        curl -V | Out-String | ConvertFrom-CurlVersion
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] [AllowEmptyString()] [string] $Text)
    process {
        $lines = $Text -split '\r?\n'
        $first = $lines | Select-Object -First 1
        $info = [ordered]@{ first_line = $first; version = $null; host = $null; libraries = @(); tls = @(); release_date = $null; protocols = @(); features = @() }
        if ($first -match '^curl (\S+) \(([^)]+)\)\s*(.*)$') {
            $info.version = $Matches[1]
            $info.host = $Matches[2]
            $info.libraries = @(-split $Matches[3])
            # TLS backends appear as Name/version, e.g. Schannel, OpenSSL/3.0.0, LibreSSL/4.1.0
            $info.tls = @($info.libraries | Where-Object { $_ -match '^(\(?)(Schannel|OpenSSL|LibreSSL|BoringSSL|wolfSSL|GnuTLS|mbedTLS|rustls|quictls|AWS-LC)' })
        }
        foreach ($l in $lines) {
            if ($l -match '^Release-Date:\s*(.+)$') { $info.release_date = $Matches[1].Trim() }
            elseif ($l -match '^Protocols:\s*(.*)$') { $info.protocols = @(-split $Matches[1]) }
            elseif ($l -match '^Features:\s*(.*)$') { $info.features = @(-split $Matches[1]) }
        }
        [pscustomobject]$info
    }
}

function ConvertFrom-CurlHelp {
    <#
    .SYNOPSIS
        Parses curl --help (any category, or all) into one object per option: short form, long form, argument and
        description. Lines that aren't options are returned as unparsed, so the parse can be audited.
    .PARAMETER Text
        The raw help output.
    .EXAMPLE
        curl --help all | Out-String | ConvertFrom-CurlHelp
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] [AllowEmptyString()] [string] $Text)
    process {
        $options = [Collections.Generic.List[object]]::new()
        $unparsed = [Collections.Generic.List[string]]::new()
        foreach ($l in ($Text -split '\r?\n')) {
            if ($l -match '^\s*(?:(-[^-\s]),\s+)?(--[A-Za-z0-9][\w.-]*)(?:\s+(<[^>]+>|\[[^\]]+\]))?\s+(.*)$') {
                $options.Add([pscustomobject][ordered]@{ short = $Matches[1]; long = $Matches[2]; argument = $Matches[3]; description = $Matches[4].Trim() })
            }
            elseif ($l.Trim()) { $unparsed.Add($l) }
        }
        [pscustomobject]@{ options = $options.ToArray(); unparsed = $unparsed.ToArray() }
    }
}

function ConvertFrom-CurlHelpCategory {
    <#
    .SYNOPSIS
        Parses curl --help category into category names and descriptions.
    .PARAMETER Text
        The raw output of curl --help category.
    .EXAMPLE
        curl --help category | Out-String | ConvertFrom-CurlHelpCategory
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)] [AllowEmptyString()] [string] $Text)
    process {
        foreach ($l in ($Text -split '\r?\n')) {
            if ($l -match '^\s+([a-z][a-z0-9-]*)\s{2,}(\S.*)$') { [pscustomobject]@{ name = $Matches[1]; description = $Matches[2].Trim() } }
        }
    }
}

function Get-PEInfo {
    <#
    .SYNOPSIS
        Reads a PE file's machine, subsystem, timestamp and imported DLLs (normal and delay-load).
    .PARAMETER Path
        The executable or DLL.
    .EXAMPLE
        Get-PEInfo -Path ./curl.exe
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)
    $b = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).ProviderPath)
    if ($b.Length -lt 64 -or $b[0] -ne 0x4D -or $b[1] -ne 0x5A) { throw "$Path is not a PE file (no MZ)" }
    $pe = [BitConverter]::ToInt32($b, 0x3C)
    if ([BitConverter]::ToUInt32($b, $pe) -ne 0x4550) { throw "$Path has no PE signature" }
    $coff = $pe + 4
    $machine = [BitConverter]::ToUInt16($b, $coff)
    $sections = [BitConverter]::ToUInt16($b, $coff + 2)
    $timestamp = [BitConverter]::ToUInt32($b, $coff + 4)
    $optSize = [BitConverter]::ToUInt16($b, $coff + 16)
    $opt = $coff + 20
    $magic = [BitConverter]::ToUInt16($b, $opt)
    $is64 = $magic -eq 0x20B
    $subsystem = [BitConverter]::ToUInt16($b, $opt + 68)
    $dllChars = [BitConverter]::ToUInt16($b, $opt + 70)
    $dirBase = $opt + ($is64 ? 112 : 96)
    $secTable = $opt + $optSize
    $secs = for ($i = 0; $i -lt $sections; $i++) {
        $s = $secTable + 40 * $i
        [pscustomobject]@{
            Name = [Text.Encoding]::ASCII.GetString($b, $s, 8).TrimEnd([char]0)
            VirtualSize = [BitConverter]::ToUInt32($b, $s + 8); VirtualAddress = [BitConverter]::ToUInt32($b, $s + 12)
            RawSize = [BitConverter]::ToUInt32($b, $s + 16); RawPointer = [BitConverter]::ToUInt32($b, $s + 20)
        }
    }
    $rvaToOffset = {
        param([uint32] $rva)
        foreach ($s in $secs) {
            if ($rva -ge $s.VirtualAddress -and $rva -lt $s.VirtualAddress + [Math]::Max($s.VirtualSize, $s.RawSize)) { return [int]($rva - $s.VirtualAddress + $s.RawPointer) }
        }
        -1
    }
    $readString = {
        param([int] $off)
        $end = $off
        while ($end -lt $b.Length -and $b[$end] -ne 0) { $end++ }
        [Text.Encoding]::ASCII.GetString($b, $off, $end - $off)
    }
    $dlls = [Collections.Generic.List[string]]::new()
    $importRva = [BitConverter]::ToUInt32($b, $dirBase + 8)
    if ($importRva) {
        $off = & $rvaToOffset $importRva
        while ($off -ge 0) {
            $nameRva = [BitConverter]::ToUInt32($b, $off + 12)
            if (-not $nameRva) { break }
            $dlls.Add((& $readString (& $rvaToOffset $nameRva)))
            $off += 20
        }
    }
    $delay = [Collections.Generic.List[string]]::new()
    $delayRva = [BitConverter]::ToUInt32($b, $dirBase + 13 * 8)
    if ($delayRva) {
        $off = & $rvaToOffset $delayRva
        while ($off -ge 0) {
            $nameRva = [BitConverter]::ToUInt32($b, $off + 4)
            if (-not $nameRva) { break }
            $delay.Add((& $readString (& $rvaToOffset $nameRva)))
            $off += 32
        }
    }
    [pscustomobject][ordered]@{
        machine = '0x{0:X4}' -f $machine
        architecture = @{ 0x8664 = 'x64'; 0x14C = 'x86'; 0xAA64 = 'arm64' }[[int]$machine]
        pe32plus = $is64
        subsystem = $subsystem
        dll_characteristics = '0x{0:X4}' -f $dllChars
        timestamp = [DateTimeOffset]::FromUnixTimeSeconds($timestamp).UtcDateTime.ToString('o')
        imports = $dlls.ToArray()
        delay_imports = $delay.ToArray()
        size = $b.Length
        sha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
    }
}

Export-ModuleMember -Function ConvertFrom-CurlVersion, ConvertFrom-CurlHelp, ConvertFrom-CurlHelpCategory, Get-PEInfo
