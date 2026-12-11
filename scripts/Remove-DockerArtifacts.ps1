<#
.SYNOPSIS
Removes only the Docker containers and images whose names start with a given prefix, such as the leftovers of an
experiment, or the stale CI images that cancelled jobs left behind. It never prunes, and it refuses to touch shared
infrastructure.

.DESCRIPTION
Prefix mode (-Prefix). Experiments should name everything they create with a unique prefix (for example `cgo-exp-`).
This mode removes:
- containers whose name starts with the prefix (stopped or running)
- image tags whose repository starts with the prefix

By default an image is untagged with `docker rmi --no-prune`, which keeps its untagged parent layers, because those
may be the build cache other images share. Pass -IncludeParents to free that space too, for images that only the
experiment used.

With -Engine Linux it cleans the Linux engine that scripts/Get-HostCapabilities.ps1 finds (on this host, the WSL
distro's own Docker, which also runs the user's devcontainers). There a container or image must also carry the label
com.zippy1981.created-by=claude-code, so a matching name alone never removes someone else's work.

Stale mode (-TagLike with -OlderThanHours), Windows engine only. CI jobs that are cancelled or killed never reach
their own cleanup, so the self-hosted build job runs this first. It untags the images whose `<repository>:<tag>` matches
one of the wildcard patterns and that are older than the limit. It never touches containers, and it skips:
- anything under `zippy1981/` or `mcr.microsoft.com/`, and the runner and artifact cache images
- any image that a container, running or stopped, was created from
- any image younger than the limit. The age is the newer of the image's creation time and the time it was last tagged,
  because a rebuild that hits the cache keeps the old creation time but gets a new tag, and it may be another job's.
It untags with `docker rmi --no-prune` and without `-f`, so the daemon refuses an image that is still in use. A
failure to remove one image is a warning, not an error: another job may be sweeping at the same time.

Use -WhatIf to see what would be removed.

.PARAMETER Prefix
Prefix mode: the name prefix of the containers and images to remove. At least 4 characters.

.PARAMETER IncludeParents
Prefix mode: also remove the images' untagged parent layers.

.PARAMETER Engine
Prefix mode: Windows (the default) or Linux, as described above.

.PARAMETER TagLike
Stale mode: wildcard patterns (PowerShell -like) matched against `<repository>:<tag>`, for example
`nanoserver-base:ci-*`. Each must contain a colon.

.PARAMETER OlderThanHours
Stale mode: only images older than this many hours are removed. At least 1, so a concurrent job's fresh images are
never touched.

.EXAMPLE
./scripts/Remove-DockerArtifacts.ps1 -Prefix cgo-exp- -WhatIf
./scripts/Remove-DockerArtifacts.ps1 -Prefix mysql-spike -IncludeParents
./scripts/Remove-DockerArtifacts.ps1 -Prefix claude-mxe- -Engine Linux -WhatIf
./scripts/Remove-DockerArtifacts.ps1 -TagLike 'nanoserver-base:ci-*', 'nanoserver-base-downstream-test:*' -OlderThanHours 12 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Prefix')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Prefix')]
    [ValidateLength(4, 128)]
    [string]$Prefix,
    [Parameter(ParameterSetName = 'Prefix')]
    [switch]$IncludeParents,
    [Parameter(ParameterSetName = 'Prefix')]
    [ValidateSet('Windows', 'Linux')]
    [string]$Engine = 'Windows',
    [Parameter(Mandatory, ParameterSetName = 'Stale')]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern(':')]
    [string[]]$TagLike,
    [Parameter(Mandatory, ParameterSetName = 'Stale')]
    [ValidateRange(1, 8760)]
    [double]$OlderThanHours
)
$ErrorActionPreference = 'Stop'

if ($PSCmdlet.ParameterSetName -eq 'Stale') {
    # Shared infrastructure that the sweep never touches, whatever the patterns match
    $neverTouch = @('DEARING-HP-Z-nano', 'windows-nano-gh-runner', 'windows-nano-artifact-cache', 'zippy1981/', 'mcr.microsoft.com')
    # The image IDs that any container, running or stopped, was created from
    # A concurrent job can remove a container between the listing and the inspect; a container that's gone uses no
    # image, so its "no such object" error is dropped
    $inUse = @(docker ps -a -q --no-trunc | ForEach-Object { docker inspect --format '{{.Image}}' $_ 2>$null }) | Where-Object { $_ }
    $matched = 0
    $removed = 0
    $limit = [TimeSpan]::FromHours($OlderThanHours)
    $now = [DateTimeOffset]::UtcNow

    # Docker prints up to 9 fractional digits and .NET reads 7
    function ConvertTo-Time([string]$Text) {
        # .Created is RFC 3339 (2026-12-11T19:41:54.968086600Z). .Metadata.LastTagTime is Go's time.String():
        # 2026-12-11 14:41:54.9680866 -0500 EST, or 0001-01-01 00:00:00 +0000 UTC for an image never tagged.
        # Drop the zone name, put a colon in the offset, and keep the 7 fractional digits .NET reads.
        $t = $Text.Trim() -replace '\s+[A-Za-z]{2,5}$', '' -replace '([+-]\d{2})(\d{2})$', '$1:$2' -replace '(\.\d{7})\d+', '$1'
        [DateTimeOffset]::Parse($t, [Globalization.CultureInfo]::InvariantCulture)
    }

    foreach ($line in docker images --no-trunc --format '{{.ID}}|{{.Repository}}:{{.Tag}}') {
        $id, $image = $line -split '\|', 2
        if ($image -like '*<none>*') { continue }
        if (-not ($TagLike | Where-Object { $image -like $_ })) { continue }
        if ($neverTouch | Where-Object { $image.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }) { continue }
        $matched++
        if ($id -in $inUse) { Write-Information -InformationAction Continue "keeping ${image}: a container uses it"; continue }

        $times = (docker image inspect --format '{{.Created}}|{{.Metadata.LastTagTime}}' $image) -split '\|'
        if ($LASTEXITCODE -or $times.Count -ne 2) { Write-Warning "can't inspect $image, skipping it"; continue }
        try { $newest = ($times | ForEach-Object { ConvertTo-Time $_ } | Sort-Object -Descending | Select-Object -First 1) }
        catch { Write-Warning "can't read the times of $image ($($_.Exception.Message)); skipping it"; continue }
        $age = $now - $newest
        if ($age -le $limit) { Write-Information -InformationAction Continue "keeping ${image}: $([math]::Round($age.TotalHours, 1)) hours old"; continue }
        if ($PSCmdlet.ShouldProcess($image, 'docker rmi --no-prune')) {
            docker rmi --no-prune $image | Out-Null
            if ($LASTEXITCODE) { Write-Warning "couldn't remove $image (exit $LASTEXITCODE); it may be in use or already gone" }
            else { Write-Information -InformationAction Continue "removed stale image $image ($([math]::Round($age.TotalHours, 1)) hours old)"; $removed++ }
        }
    }
    # Always one line, so the log shows the sweep ran even when it had nothing to do
    Write-Information -InformationAction Continue "stale sweep ($($TagLike -join ', '), older than $OlderThanHours hours): $matched matching images, $removed removed"
    return
}

# The docker command for the chosen engine, and the label filter that the Linux engine also requires
$docker = @('docker')
$labelFilter = @()
if ($Engine -eq 'Linux') {
    $linux = (& "$PSScriptRoot/Get-HostCapabilities.ps1").linuxEngine
    if (-not $linux.available) { throw "No Linux engine on this host: $($linux.reason)" }
    $docker = @($linux.invoke)
    $labelFilter = @('--filter', 'label=com.zippy1981.created-by=claude-code')
}
function Invoke-Docker { $dockerArgs = @($docker | Select-Object -Skip 1); & $docker[0] @dockerArgs @args }

# Shared infrastructure that this script must never touch, whatever prefix it is given
$protected = @('DEARING-HP-Z-nano', 'windows-nano-gh-runner', 'windows-nano-artifact-cache', 'zippy1981/', 'mcr.microsoft.com')
foreach ($name in $protected) {
    if ($name.StartsWith($Prefix, [StringComparison]::OrdinalIgnoreCase) -or $Prefix.StartsWith($name, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing prefix '$Prefix': it overlaps protected '$name'"
    }
}

$containers = Invoke-Docker ps -a @labelFilter --format '{{.Names}}' |
    Where-Object { $_.StartsWith($Prefix, [StringComparison]::OrdinalIgnoreCase) }
$images = Invoke-Docker images @labelFilter --format '{{.Repository}}:{{.Tag}}' |
    Where-Object { $_ -notlike '*<none>*' -and $_.StartsWith($Prefix, [StringComparison]::OrdinalIgnoreCase) }

foreach ($container in $containers) {
    if ($PSCmdlet.ShouldProcess($container, 'docker rm -f')) {
        Invoke-Docker rm -f $container | Out-Null
        Write-Information -InformationAction Continue "removed container $container"
    }
}
foreach ($image in $images) {
    $rmiArgs = if ($IncludeParents) { @('rmi', $image) } else { @('rmi', '--no-prune', $image) }
    if ($PSCmdlet.ShouldProcess($image, "docker $($rmiArgs -join ' ')")) {
        Invoke-Docker @rmiArgs | Out-Null
        Write-Information -InformationAction Continue "removed image $image"
    }
}
if (-not $containers -and -not $images) { Write-Information -InformationAction Continue "Nothing matches '$Prefix'." }
