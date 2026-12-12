<#
.SYNOPSIS
Labels the tested nanoserver-base images and pushes them to Docker Hub with the tags from ADR 0008.

.DESCRIPTION
Adds the OCI labels in a one-line build on top of each tested image, so the pushed layers are exactly the tested
ones, then pushes these tags:

  <repo>:ltsc<ver>                          <repo>:ltsc<ver>-pwsh
  <repo>:ltsc<ver>-<os-build>-<sha7>        <repo>:ltsc<ver>-pwsh-<os-build>-<sha7>
                                            <repo>:ltsc<ver>-pwsh<pwsh-ver>

With -Wow64Image and -PwshWow64Image (ltsc2025 only, ADR 0013), also:

  <repo>:ltsc<ver>-wow64                    <repo>:ltsc<ver>-pwsh-wow64
  <repo>:ltsc<ver>-wow64-<os-build>-<sha7>  <repo>:ltsc<ver>-pwsh-wow64-<os-build>-<sha7>
                                            <repo>:ltsc<ver>-pwsh<pwsh-ver>-wow64

With -PwshLtsImage (the image built with POWERSHELL_CHANNEL=lts, docs/adr/0015), also:

  <repo>:ltsc<ver>-pwshlts                  <repo>:ltsc<ver>-pwshlts-<os-build>-<sha7>
                                            <repo>:ltsc<ver>-pwsh<pwsh-ver>

When the LTS and stable images have the same PowerShell version, the ltsc<ver>-pwsh<pwsh-ver> tag goes to the stable
image only.

<pwsh-ver> is the PowerShell version in the image, for example ltsc2022-pwsh7.6.11. It's read by running pwsh in
the tested image, so the tag can't disagree with what's inside. The tag moves when the same PowerShell
version is rebuilt on a newer Nano Server.

The login uses DOCKERHUB_USERNAME and DOCKERHUB_TOKEN from the environment, in a throwaway Docker config folder,
because runner containers persist between jobs. Every tag is attempted; failures are listed and fail the script at
the end.

.PARAMETER Image
The tested base image.

.PARAMETER PwshImage
The tested -pwsh image.

.PARAMETER PwshLtsImage
The tested -pwshlts image: nanoserver-base-pwsh built with PowerShell's LTS release line. Optional.

.PARAMETER Wow64Image
The tested -wow64 image. Only for 2025, and only together with -PwshWow64Image.

.PARAMETER PwshWow64Image
The tested -pwsh-wow64 image.

.PARAMETER Repository
The Docker Hub repository, for example zippy1981/nanoserver-base.

.PARAMETER WindowsVersion
2019, 2022 or 2025.

.PARAMETER BaseImage
The Nano Server image the build used, as name@digest. Recorded in the base.name and base.digest labels.

.PARAMETER Revision
The git commit the images were built from.

.PARAMETER RepositoryUrl
The GitHub repository URL, for the source and documentation labels.

.PARAMETER PushedTagsPath
A file to write the tags that were pushed to, one per line, without the repository: for example ltsc2022-pwshlts.
The workflow uploads it, and its notify-dependents job sends every leg's tags in the repository dispatch
(scripts/Get-PushedTag.ps1), so dependents rebuild only the images whose base tag moved. Written even when a push
fails, with the tags that did go out.

.EXAMPLE
./scripts/Publish-Image.ps1 -Image nanoserver-base:ci-2025-abc -PwshImage nanoserver-base:ci-2025-pwsh-abc -Repository zippy1981/nanoserver-base -WindowsVersion 2025 -BaseImage mcr.microsoft.com/windows/nanoserver@sha256:... -Revision abc... -RepositoryUrl https://github.com/zippy1981/windows-nano-baseimages
#>
[CmdletBinding(SupportsShouldProcess)]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'CI log output and GitHub workflow commands (::error::) go to the host on purpose')]
param(
    [Parameter(Mandatory)] [string] $Image,
    [Parameter(Mandatory)] [string] $PwshImage,
    [string] $PwshLtsImage,
    [string] $Wow64Image,
    [string] $PwshWow64Image,
    [Parameter(Mandatory)] [string] $Repository,
    [Parameter(Mandatory)] [ValidateSet('2019', '2022', '2025')] [string] $WindowsVersion,
    [Parameter(Mandatory)] [ValidatePattern('^[^@\s]+@sha256:[0-9a-f]{64}$')] [string] $BaseImage,
    [Parameter(Mandatory)] [ValidatePattern('^[0-9a-f]{40}$')] [string] $Revision,
    [Parameter(Mandatory)] [string] $RepositoryUrl,
    [string] $PushedTagsPath
)

$ErrorActionPreference = 'Stop'

if ([bool]$Wow64Image -ne [bool]$PwshWow64Image) { throw '-Wow64Image and -PwshWow64Image go together' }
if ($Wow64Image -and $WindowsVersion -ne '2025') { throw "The WoW64 images are ltsc2025 only (ADR 0013), not $WindowsVersion" }
if (-not $env:DOCKERHUB_USERNAME -or -not $env:DOCKERHUB_TOKEN) {
    throw 'DOCKERHUB_USERNAME and DOCKERHUB_TOKEN must be set in the "Docker Hub zippy1981" environment'
}

function Invoke-WithRetry([string] $What, [scriptblock] $Action, [int] $Attempts = 3) {
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        # Out-Host: the command's output must not become part of this function's return value
        & $Action | Out-Host
        if (-not $LASTEXITCODE) { return $true }
        Write-Host "::warning::$What failed (attempt $attempt of $Attempts, exit $LASTEXITCODE)"
        if ($attempt -lt $Attempts) { Start-Sleep -Seconds (15 * $attempt) }
    }
    $false
}

$baseName, $baseDigest = $BaseImage -split '@', 2
$created = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$sha7 = $Revision.Substring(0, 7)
# VersionTag: the PowerShell-version tag, with {0} for the version (null for the images without PowerShell)
$plan = @(
    @{ Source = $Image; Dockerfile = 'images/nanoserver-base/Dockerfile'; Suffix = ''; VersionTag = $null }
    @{ Source = $PwshImage; Dockerfile = 'images/nanoserver-base-pwsh/Dockerfile'; Suffix = '-pwsh'; VersionTag = "ltsc$WindowsVersion-pwsh{0}" }
)
if ($PwshLtsImage) {
    # After the stable image, so a version both lines share keeps pointing at the stable image
    $plan += @{ Source = $PwshLtsImage; Dockerfile = 'images/nanoserver-base-pwsh/Dockerfile'; Suffix = '-pwshlts'; VersionTag = "ltsc$WindowsVersion-pwsh{0}" }
}
if ($Wow64Image) {
    $plan += @{ Source = $Wow64Image; Dockerfile = 'images/nanoserver-base-wow64/Dockerfile'; Suffix = '-wow64'; VersionTag = $null }
    $plan += @{ Source = $PwshWow64Image; Dockerfile = 'images/nanoserver-base-wow64/Dockerfile'; Suffix = '-pwsh-wow64'; VersionTag = "ltsc$WindowsVersion-pwsh{0}-wow64" }
}

function Get-PowerShellVersion([string] $Ref) {
    # Ask the tested image's own pwsh: POWERSHELL_VERSION is set only in the Dockerfile's download stage, so it isn't
    # in the final image, and this way the tag always matches the binary that ships
    $version = docker run --rm $Ref pwsh -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
    if ($LASTEXITCODE) { throw "running pwsh in $Ref failed: $LASTEXITCODE" }
    $version = "$version".Trim()
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "$Ref reports PowerShell '$version', not <major>.<minor>.<patch>" }
    $version
}

$env:DOCKER_CONFIG = Join-Path ([IO.Path]::GetTempPath()) "docker-config-$([guid]::NewGuid().ToString('n'))"
New-Item -ItemType Directory -Path $env:DOCKER_CONFIG | Out-Null
$failed = @()
$pushed = @()
$versionTags = @()
$cleanup = @()
try {
    if (-not (Invoke-WithRetry 'docker login' { $env:DOCKERHUB_TOKEN | docker login --username $env:DOCKERHUB_USERNAME --password-stdin })) {
        throw 'docker login failed after 3 attempts'
    }
    foreach ($p in $plan) {
        $labels = [ordered]@{
            'org.opencontainers.image.revision' = $Revision
            'org.opencontainers.image.source' = $RepositoryUrl
            'org.opencontainers.image.created' = $created
            'org.opencontainers.image.title' = "nanoserver-base$($p.Suffix)"
            # The Dockerfile header's first line is the image description (dockerfile-docs skill)
            'org.opencontainers.image.description' = (Get-Content -Path $p.Dockerfile -TotalCount 1) -replace '^# [\w.-]+: ', ''
            'org.opencontainers.image.documentation' = "$RepositoryUrl/blob/$Revision/README.md"
            'org.opencontainers.image.url' = "https://hub.docker.com/r/$Repository"
            'org.opencontainers.image.base.name' = $baseName
            'org.opencontainers.image.base.digest' = $baseDigest
        }
        $labelArgs = foreach ($label in $labels.GetEnumerator()) { '--label'; "$($label.Key)=$($label.Value)" }
        $labelled = "$($p.Source)-labelled"
        $cleanup += $labelled
        "FROM $($p.Source)" | docker build --memory 4g @labelArgs -t $labelled -
        if ($LASTEXITCODE) { throw "labelling $($p.Source) failed: $LASTEXITCODE" }
        $osBuild = docker image inspect $labelled --format '{{.OsVersion}}'
        $tags = @("ltsc$WindowsVersion$($p.Suffix)", "ltsc$WindowsVersion$($p.Suffix)-$osBuild-$sha7")
        if ($p.VersionTag) {
            $versionTag = $p.VersionTag -f (Get-PowerShellVersion $labelled)
            # The LTS image skips a version tag the stable image already has (both lines on the same release)
            if ($versionTag -notin $versionTags) { $tags += $versionTag; $versionTags += $versionTag }
        }
        foreach ($tag in $tags) {
            $ref = "${Repository}:$tag"
            $cleanup += $ref
            docker tag $labelled $ref
            if (-not $PSCmdlet.ShouldProcess($ref, 'docker push')) { continue }
            if (Invoke-WithRetry "docker push $ref" { docker push $ref }) { $pushed += $ref } else { $failed += $ref }
        }
    }
}
finally {
    docker logout | Out-Null
    Remove-Item -Recurse -Force $env:DOCKER_CONFIG
    foreach ($ref in $cleanup) { docker rmi --no-prune $ref 2>$null | Out-Null }
}

if ($PushedTagsPath) {
    # The tag alone: dependents compare it with their Dockerfiles' base tags
    @($pushed | ForEach-Object { ($_ -split ':', 2)[1] }) | Set-Content -LiteralPath $PushedTagsPath
}
$report = @($pushed | ForEach-Object { "Pushed $_" }) + @($failed | ForEach-Object { "**Failed** to push $_" })
$report | Out-Host
if ($env:GITHUB_STEP_SUMMARY) { $report | Add-Content -Path $env:GITHUB_STEP_SUMMARY }
if ($failed) { throw "push failed for $($failed.Count) tags: $($failed -join ', ')" }
