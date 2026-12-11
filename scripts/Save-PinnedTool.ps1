<#
.SYNOPSIS
Downloads the tools the nanoserver-base Dockerfiles pin, checks each against its pinned SHA-256, and unpacks it for
scanning.

.DESCRIPTION
Reads each tool's version and SHA-256 from the ENV blocks of images/nanoserver-base/Dockerfile and
images/nanoserver-base-pwsh/Dockerfile, downloads the same file the Dockerfile does, and fails if its hash differs.
Zips are unpacked with 7-Zip when it's on PATH (some release zips use Deflate64), otherwise with Expand-Archive.

Used by .github/workflows/scan-binaries.yml, which scans what this returns. It runs on Linux and Windows.

The download URLs below mirror the Dockerfiles' RUN steps. If one drifts, the download or the hash check fails here
rather than scanning the wrong file.

.PARAMETER Tool
The tools to fetch: libarchive, jq, yq, edit, powershell, powershell-lts (PowerShell's LTS release line, the
POWERSHELL_LTS_* pin, docs/adr/0015). Defaults to all.

.PARAMETER OutDirectory
Where to put them: one folder per tool, holding the download and what it unpacked to.

.EXAMPLE
./scripts/Save-PinnedTool.ps1 -Tool jq, yq -OutDirectory $env:RUNNER_TEMP/tools

.OUTPUTS
One object per tool: Tool, Version, Sha256, Url, Path (the unpacked folder), Dockerfile and Line (the repo-relative
Dockerfile and the line of the tool's SHA-256 pin), and Cpe (the NVD name of the tool itself, or empty).
#>
[CmdletBinding()]
[OutputType([pscustomobject])]
param(
    [ValidateSet('libarchive', 'jq', 'yq', 'edit', 'powershell', 'powershell-lts')]
    [string[]] $Tool = @('libarchive', 'jq', 'yq', 'edit', 'powershell', 'powershell-lts'),

    [Parameter(Mandatory)]
    [string] $OutDirectory
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..')

# Prefix: the ENV names (<prefix>_VERSION, <prefix>_SHA256). Url: {0} is the version. Cpe: {0} is the version.
$tools = [ordered]@{
    libarchive = @{ Dockerfile = 'images/nanoserver-base/Dockerfile'; Prefix = 'LIBARCHIVE'; File = 'libarchive.zip'
        Url = 'https://github.com/zippy1981/windows-nano-baseimages/releases/download/static-{0}/libarchive-{0}-windows-x64-static-tools.zip'
        Cpe = 'cpe:2.3:a:libarchive:libarchive:{0}:*:*:*:*:*:*:*' }
    jq         = @{ Dockerfile = 'images/nanoserver-base/Dockerfile'; Prefix = 'JQ'; File = 'jq.exe'
        Url = 'https://github.com/jqlang/jq/releases/download/jq-{0}/jq-windows-amd64.exe'
        Cpe = 'cpe:2.3:a:jqlang:jq:{0}:*:*:*:*:*:*:*' }
    yq         = @{ Dockerfile = 'images/nanoserver-base/Dockerfile'; Prefix = 'YQ'; File = 'yq.exe'
        Url = 'https://github.com/mikefarah/yq/releases/download/v{0}/yq_windows_amd64.exe'
        # Syft reads yq's Go module and its dependencies from the binary itself
        Cpe = '' }
    edit       = @{ Dockerfile = 'images/nanoserver-base/Dockerfile'; Prefix = 'EDIT'; File = 'edit.zip'
        Url = 'https://github.com/microsoft/edit/releases/download/v{0}/edit-{0}-x86_64-windows.zip'
        Cpe = '' }
    powershell = @{ Dockerfile = 'images/nanoserver-base-pwsh/Dockerfile'; Prefix = 'POWERSHELL'; File = 'PowerShell.zip'
        Url = 'https://github.com/PowerShell/PowerShell/releases/download/v{0}/PowerShell-{0}-win-x64.zip'
        Cpe = 'cpe:2.3:a:microsoft:powershell:{0}:*:*:*:*:*:*:*' }
    'powershell-lts' = @{ Dockerfile = 'images/nanoserver-base-pwsh/Dockerfile'; Prefix = 'POWERSHELL_LTS'; File = 'PowerShell.zip'
        Url = 'https://github.com/PowerShell/PowerShell/releases/download/v{0}/PowerShell-{0}-win-x64.zip'
        Cpe = 'cpe:2.3:a:microsoft:powershell:{0}:*:*:*:*:*:*:*' }
}

function Get-Pin([string] $Dockerfile, [string] $Name) {
    $lines = Get-Content -Path (Join-Path $repoRoot $Dockerfile)
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*(ENV\s+)?$Name=(\S+?)\s*\\?\s*$") { return @{ Value = $Matches[2]; Line = $i + 1 } }
    }
    throw "$Name is not set in an ENV block of $Dockerfile"
}

$sevenZip = Get-Command 7z, 7za -ErrorAction SilentlyContinue | Select-Object -First 1
New-Item -ItemType Directory -Force -Path $OutDirectory | Out-Null

foreach ($name in $Tool) {
    $t = $tools[$name]
    $version = (Get-Pin $t.Dockerfile "$($t.Prefix)_VERSION").Value
    $pin = Get-Pin $t.Dockerfile "$($t.Prefix)_SHA256"
    if ($version -notmatch '^[\w.-]+$') { throw "$($t.Prefix)_VERSION in $($t.Dockerfile) is '$version'" }
    if ($pin.Value -notmatch '^[0-9a-fA-F]{64}$') { throw "$($t.Prefix)_SHA256 in $($t.Dockerfile) is not a SHA-256" }

    $dir = New-Item -ItemType Directory -Force -Path (Join-Path $OutDirectory $name)
    $download = Join-Path $dir.FullName $t.File
    $url = $t.Url -f $version
    Write-Verbose "Downloading $url"
    Invoke-WebRequest -Uri $url -OutFile $download -MaximumRetryCount 3 -RetryIntervalSec 5
    $hash = (Get-FileHash -Algorithm SHA256 -Path $download).Hash
    if ($hash -ne $pin.Value.ToUpperInvariant()) {
        Remove-Item -Path $download -Force
        throw "SHA-256 mismatch for ${url}: $($t.Dockerfile) pins $($pin.Value), got $hash"
    }

    $unpacked = New-Item -ItemType Directory -Force -Path (Join-Path $dir.FullName 'files')
    if ($download -like '*.zip') {
        if ($sevenZip) {
            & $sevenZip.Source x -y -bso0 -bsp0 "-o$($unpacked.FullName)" $download
            if ($LASTEXITCODE) { throw "7-Zip failed on $download with $LASTEXITCODE" }
        }
        else {
            Expand-Archive -Path $download -DestinationPath $unpacked.FullName -Force
        }
    }
    else {
        Copy-Item -Path $download -Destination $unpacked.FullName
    }
    # A zip method the unpacker can't decode can leave empty files behind instead of failing (CLAUDE.md)
    $exes = @(Get-ChildItem -Path $unpacked.FullName -Recurse -File -Include *.exe, *.dll)
    if (-not $exes) { throw "$url contained no .exe or .dll" }
    foreach ($exe in $exes) {
        $stream = [IO.File]::OpenRead($exe.FullName)
        try { $mz = $stream.ReadByte() -eq 0x4D -and $stream.ReadByte() -eq 0x5A } finally { $stream.Dispose() }
        if (-not $mz) { throw "$($exe.FullName) from $url is not a Windows executable; was it unpacked correctly?" }
    }

    [pscustomobject]@{
        Tool       = $name
        Version    = $version
        Sha256     = $hash.ToLowerInvariant()
        Url        = $url
        Path       = $unpacked.FullName
        Dockerfile = $t.Dockerfile
        Line       = $pin.Line
        Cpe        = $t.Cpe ? ($t.Cpe -f $version) : ''
    }
}
