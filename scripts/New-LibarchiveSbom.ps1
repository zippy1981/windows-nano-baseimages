<#
.SYNOPSIS
Writes a CycloneDX SBOM of a libarchive build: libarchive and every library statically linked into it, with CPEs.

.DESCRIPTION
build-libarchive.sh records the version of each MXE package it links in its manifest.json (dependencies), but the
binaries themselves carry no package metadata, so a scanner that looks at the .exe files finds nothing. This script
turns the manifest into a CycloneDX 1.6 SBOM whose components carry the CPE names the NVD uses, so Grype (or any
scanner that reads CycloneDX) can match them against known vulnerabilities.

Build tools, and curl's dependencies (brotli, nghttp2, libssh2), that libarchive doesn't link into its binaries (binutils), and MXE packages the build didn't link (Expat, unless
config.h has HAVE_LIBEXPAT), are left out. The GCC runtime and mingw-w64 are listed
without a CPE: their NVD entries are compiler and header bugs, not flaws in the runtime code the tools contain.

.PARAMETER ManifestPath
A libarchive manifest.json written by scripts/build-libarchive.sh (the *-windows-x64-manifest.json release asset, or
the manifest.json inside any of the zips).

.PARAMETER OutFile
Where to write the SBOM. Defaults to the manifest's path with .json replaced by .cdx.json.

.PARAMETER BinaryPath
Statically linked executables the SBOM describes, such as the static-tools zip's bsdtar.exe and friends. A library
whose own strings appear in none of them isn't in them, so it's left out. Without this, every linked package in the
manifest is listed, which is right for the static and shared packages: they ship the libraries' .a files and DLLs.

.EXAMPLE
./scripts/New-LibarchiveSbom.ps1 -ManifestPath out/libarchive-3.8.11-windows-x64-manifest.json

.EXAMPLE
./scripts/New-LibarchiveSbom.ps1 -ManifestPath tools/manifest.json -BinaryPath (Get-ChildItem tools/*.exe) -OutFile tools.cdx.json
#>
[CmdletBinding(SupportsShouldProcess)]
[OutputType([string])]
param(
    [Parameter(Mandatory)]
    [string] $ManifestPath,

    [string] $OutFile,

    [string[]] $BinaryPath
)

$ErrorActionPreference = 'Stop'

# MXE package name -> the NVD's vendor:product. $null: listed, but without a CPE (see the description).
$cpes = [ordered]@{
    'libarchive' = 'libarchive:libarchive'
    'zlib'       = 'zlib:zlib'
    'bzip2'      = 'bzip:bzip2'
    'xz'         = 'tukaani:xz'
    'lz4'        = 'lz4_project:lz4'
    'zstd'       = 'facebook:zstandard'
    'openssl'    = 'openssl:openssl'
    'libxml2'    = 'xmlsoft:libxml2'
    'libiconv'   = 'gnu:libiconv'
    'pcre2'      = 'pcre:pcre2'
    'expat'      = 'libexpat_project:libexpat'
    'gcc'        = $null
    'mingw-w64'  = $null
    # Microsoft's Deflate64 decoder, built from a pinned tag for patch 0001 (docs/adr/0012). It has no NVD product.
    'inflatelib' = $null
}
$buildOnly = @('binutils', 'brotli', 'nghttp2', 'libssh2')
# Packages MXE builds that libarchive links only when its config.h says so. libarchive is configured without Expat
# (docs/adr/0004), so it's in the MXE image but not in the binaries.
$linkedIf = @{ 'expat' = 'HAVE_LIBEXPAT' }
# Strings each library's own code contains (error messages, source file names), for -BinaryPath. A static link only
# pulls in the archive members something references, so a library can be in the manifest yet absent from an .exe: on
# Windows libarchive hashes and encrypts with CNG, so the static tools hold no OpenSSL code at all. Libraries with no
# entry are always kept.
$markers = @{
    'openssl' = 'OpenSSL \d+\.\d+|crypto/evp/'
    'libxml2' = 'xmlReaderNew'
    'zlib'    = '(de|in)flate 1\.\d'
    'bzip2'   = 'bzip2/libbzip2'
    'pcre2'   = 'pcre2_compile\.c'
}

$manifest = Get-Content -Raw -Path $ManifestPath | ConvertFrom-Json
$version = $manifest.libarchive_version
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "$ManifestPath has no libarchive_version" }
if (-not $OutFile) { $OutFile = $ManifestPath -replace '\.json$', '.cdx.json' }

$packages = [ordered]@{ libarchive = $version }
foreach ($p in $manifest.dependencies.PSObject.Properties | Sort-Object Name) {
    if ($p.Name -in $buildOnly) { continue }
    if ($linkedIf.ContainsKey($p.Name) -and $linkedIf[$p.Name] -notin $manifest.features.config_h_set) { continue }
    if (-not $cpes.Contains($p.Name)) {
        throw "$ManifestPath lists the dependency $($p.Name), which this script has no CPE mapping for. Add it to `$cpes (or `$buildOnly)."
    }
    $packages[$p.Name] = $p.Value
}

if ($BinaryPath) {
    $text = foreach ($b in $BinaryPath) { [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $b))) }
    foreach ($name in @($packages.Keys)) {
        if (-not $markers.ContainsKey($name)) { continue }
        if (-not ($text | Where-Object { $_ -match $markers[$name] })) {
            Write-Verbose "$name is in the manifest but not in $($BinaryPath -join ', '); leaving it out"
            $packages.Remove($name)
        }
    }
}

$components = foreach ($name in $packages.Keys) {
    $v = $packages[$name]
    $c = [ordered]@{
        'type'    = 'library'
        'bom-ref' = "$name@$v"
        'name'    = $name
        'version' = $v
        'purl'    = "pkg:generic/$name@$v"
    }
    if ($cpes[$name]) { $c['cpe'] = "cpe:2.3:a:$($cpes[$name]):$($v):*:*:*:*:*:*:*" }
    if ($name -eq 'inflatelib') {
        $c['purl'] = "pkg:github/microsoft/inflatelib@v$v"
        $c['description'] = "Built from $($manifest.inflatelib_source.url) and linked into libarchive's binaries"
    }
    elseif ($name -ne 'libarchive') {
        $c['description'] = "Linked into libarchive's binaries from MXE ($($manifest.target))"
    }
    # The release source plus this repo's patches (docs/adr/0012): a scanner still matches the release's CPE, and the
    # SBOM says the code isn't exactly upstream's
    elseif ($manifest.patches) {
        $c['pedigree'] = @{ 'patches' = @($manifest.patches | ForEach-Object {
                    [ordered]@{ 'type' = 'unofficial'; 'diff' = @{ 'url' = "https://github.com/zippy1981/windows-nano-baseimages/blob/main/$($_.file)" } }
                }) }
    }
    $c
}

$sbom = [ordered]@{
    'bomFormat'    = 'CycloneDX'
    'specVersion'  = '1.6'
    'serialNumber' = "urn:uuid:$([guid]::NewGuid())"
    'version'      = 1
    'metadata'     = [ordered]@{
        'timestamp' = $manifest.build_date
        'tools'     = @{ 'components' = @(@{ 'type' = 'application'; 'name' = 'New-LibarchiveSbom.ps1' }) }
        'component' = [ordered]@{
            'type'    = 'application'
            'bom-ref' = "libarchive-windows-x64@$version"
            'name'    = "libarchive-$version-windows-x64"
            'version' = $version
        }
        'properties' = @(
            @{ 'name' = 'mxe:commit'; 'value' = "$($manifest.toolchain.mxe_commit)" }
            @{ 'name' = 'mxe:target'; 'value' = "$($manifest.target)" }
            @{ 'name' = 'source:sha256'; 'value' = "$($manifest.source.sha256)" }
        )
    }
    'components'   = @($components)
    'dependencies' = @(
        [ordered]@{ 'ref' = "libarchive-windows-x64@$version"; 'dependsOn' = @($components | ForEach-Object { $_['bom-ref'] }) }
    )
}

if ($PSCmdlet.ShouldProcess($OutFile, 'Write the SBOM')) {
    $sbom | ConvertTo-Json -Depth 10 | Set-Content -Path $OutFile -Encoding utf8NoBOM
    $OutFile
}
