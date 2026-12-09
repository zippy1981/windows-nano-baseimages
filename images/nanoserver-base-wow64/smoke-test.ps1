<#
.SYNOPSIS
Smoke-tests a nanoserver-base-wow64 image: 32-bit programs run under WoW64 as ContainerUser. The 32-bit cmd.exe runs
and sees an x86 process on an AMD64 machine, and 7-Zip's 32-bit 7zr.exe reports its version, round-trips a file
through a new .7z, and extracts the Far Manager .7z from tests/archives.json file for file.

.DESCRIPTION
Runs on the CI runner (or any Windows Docker host) with PowerShell 7. Everything runs in one container through a
generated run.cmd, so it works on the images with and without PowerShell. Files go in and out with docker cp, never
bind mounts. 7zr.exe is downloaded once into -CacheDirectory and checked against its pinned SHA-256 and its PE
machine type (i386), so the test really runs a 32-bit program.

The base image's own checks are run by images/nanoserver-base/smoke-test.ps1 (and the -pwsh one) against the base
images; this script only checks what the WoW64 layer adds. The test fails, with a list of every problem, if any check
fails.

.PARAMETER Image
The image to test, for example nanoserver-base:ci-2025-wow64-<sha>.

.PARAMETER CacheDirectory
Where 7zr.exe and the test archive are cached. Defaults to the folder the base smoke test uses, under
RUNNER_TOOL_CACHE or TEMP.

.EXAMPLE
./images/nanoserver-base-wow64/smoke-test.ps1 -Image nanoserver-base:ltsc2025-wow64
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'CI log output and GitHub workflow commands (::error::) go to the host on purpose')]
param(
    [Parameter(Mandatory)]
    [string] $Image,

    [string] $CacheDirectory = (Join-Path ($env:RUNNER_TOOL_CACHE ? $env:RUNNER_TOOL_CACHE : $env:TEMP) 'nanoserver-base-test-archives')
)

$ErrorActionPreference = 'Stop'
$repoRoot = Resolve-Path (Join-Path $PSScriptRoot '../..')
Import-Module (Join-Path $repoRoot 'tests/ArchiveTest.psm1') -Force

# 7-Zip's 32-bit console 7zr.exe. 7-Zip publishes no checksums, so the SHA-256 was computed from the release asset.
$sevenZip = [pscustomobject]@{
    version = '26.06'
    url = 'https://github.com/ip7z/7zip/releases/download/26.06/7zr.exe'
    sha256 = 'e80db2dad715a6c5adabe292d31ed54e11f4e9b99ca349827b50573b175891bc'
}
# The .7z the base smoke test extracts with tar, with its expected file list in tests/expected
$far = (Get-Content -Raw (Join-Path $repoRoot 'tests/archives.json') | ConvertFrom-Json).archives | Where-Object name -EQ 'far'
Save-TestArchive -Archive $sevenZip, $far -CacheDirectory $CacheDirectory
$sevenZipPath = Join-Path $CacheDirectory (Get-ArchiveFileName $sevenZip)
$farFile = Get-ArchiveFileName $far

# The test must run a 32-bit program: IMAGE_FILE_MACHINE_I386 in the PE header
$bytes = [IO.File]::ReadAllBytes($sevenZipPath)
$machine = [BitConverter]::ToUInt16($bytes, [BitConverter]::ToInt32($bytes, 60) + 4)
if ($machine -ne 0x14C) { throw ('7zr.exe has PE machine 0x{0:X}, expected 0x14C (i386)' -f $machine) }

$failures = [Collections.Generic.List[string]]::new()
$summary = [Collections.Generic.List[string]]::new()
$ntStatus = @{
    '-1073741515' = '0xC0000135 (a DLL is missing)'
    '-1073741511' = '0xC0000139 (an entry point is missing)'
    '-1073741502' = '0xC0000142 (a DLL failed to initialise)'
    '-1073740671' = '0xC0000481 (an api-set has no host)'
}

# Each check is one command in run.cmd, with its output in C:\r\<name>.out and its exit code in C:\r\<name>.exit
$commands = [ordered]@{
    'user' = 'echo %USERNAME%'
    'cmd32-ver' = 'C:\Windows\SysWOW64\cmd.exe /d /c ver'
    # A 32-bit process sees PROCESSOR_ARCHITECTURE=x86, and the real architecture in PROCESSOR_ARCHITEW6432
    'cmd32-arch' = 'C:\Windows\SysWOW64\cmd.exe /d /c echo %%PROCESSOR_ARCHITECTURE%% %%PROCESSOR_ARCHITEW6432%%'
    '7zr-i' = 'C:\test\7zr.exe i'
    '7zr-a' = 'C:\test\7zr.exe a -bd C:\w\roundtrip.7z C:\test\payload.txt'
    '7zr-t' = 'C:\test\7zr.exe t -bd C:\w\roundtrip.7z'
    '7zr-x' = 'C:\test\7zr.exe x -bd -oC:\w\roundtrip C:\w\roundtrip.7z'
    'roundtrip' = 'findstr /x /c:"wow64 round trip" C:\w\roundtrip\payload.txt'
    '7zr-far' = "C:\test\7zr.exe x -bd -oC:\w\far C:\test\$farFile"
    'wow64-manifest' = 'type C:\tools\licenses\wow64\manifest.json'
    'wow64-notice' = 'type C:\tools\licenses\wow64\NOTICE.txt'
}
$lines = [Collections.Generic.List[string]]::new()
$lines.Add('@echo off')
$lines.Add('mkdir C:\r C:\w')
foreach ($c in $commands.GetEnumerator()) {
    $lines.Add("$($c.Value) > C:\r\$($c.Key).out 2>&1")
    $lines.Add(">C:\r\$($c.Key).exit echo %ERRORLEVEL%")
}
# bsdtar from the base image lists what 7zr extracted, with sizes, for comparison on the runner
$lines.Add('tar -cf C:\r\far.mtree --format=mtree --options=!all,type,size -C C:\w\far .')

$stage = Join-Path ([IO.Path]::GetTempPath()) "nanoserver-base-wow64-smoke-$([guid]::NewGuid().ToString('n'))"
$results = Join-Path $stage 'r'
$test = New-Item -ItemType Directory -Path (Join-Path $stage 'test')
Set-Content -Path (Join-Path $test 'run.cmd') -Value $lines -Encoding ascii
Set-Content -Path (Join-Path $test 'payload.txt') -Value 'wow64 round trip' -Encoding ascii
Copy-Item -Path $sevenZipPath -Destination (Join-Path $test '7zr.exe')
Copy-Item -Path (Join-Path $CacheDirectory $farFile) -Destination (Join-Path $test $farFile)
$container = "nanoserver-base-wow64-smoke-$([guid]::NewGuid().ToString('n').Substring(0, 12))"

try {
    docker create --name $container --user ContainerUser $Image cmd /S /C C:\test\run.cmd | Out-Null
    if ($LASTEXITCODE) { throw "docker create failed: $LASTEXITCODE" }
    docker cp $test.FullName "${container}:C:\test"
    if ($LASTEXITCODE) { throw "docker cp of the test files failed: $LASTEXITCODE" }
    docker start --attach $container
    if ($LASTEXITCODE) { $failures.Add("run.cmd exited with $LASTEXITCODE") }
    docker cp "${container}:C:\r" $results
    if ($LASTEXITCODE) { throw "docker cp of the results failed: $LASTEXITCODE" }
}
finally {
    docker rm -f $container 2>$null | Out-Null
}

function Read-Result([string] $Name) {
    $outFile = Join-Path $results "$Name.out"
    $exitFile = Join-Path $results "$Name.exit"
    [pscustomobject]@{
        Output = (Test-Path $outFile) ? @(Get-Content $outFile) : @()
        Exit = (Test-Path $exitFile) ? (Get-Content -Raw $exitFile).Trim() : 'not run'
    }
}

function Test-Command([string] $Name, [string] $Pattern, [string] $Description) {
    $r = Read-Result $Name
    $text = $r.Output -join "`n"
    if ($r.Exit -ne '0') {
        $why = $ntStatus[$r.Exit] ? $ntStatus[$r.Exit] : "exit code $($r.Exit)"
        $failures.Add("${Name}: $($commands[$Name]) failed with $why. Output: $text")
    }
    elseif ($Pattern -and $text -notmatch $Pattern) {
        $failures.Add("${Name}: expected $Description, got: $text")
    }
    $first = $r.Output | Where-Object { $_.Trim() } | Select-Object -First 1
    $summary.Add("| ``$($commands[$Name])`` | $($r.Exit) | ``$($first -replace '\|', '\|')`` |")
}

$summary.Add('| Command | Exit | First line of output |')
$summary.Add('| --- | --- | --- |')
Test-Command 'user' '(?i)\AContainerUser\s*\z' 'ContainerUser'
Test-Command 'cmd32-ver' 'Microsoft Windows \[Version 10\.0\.26100\.' 'the 32-bit cmd.exe on build 26100'
Test-Command 'cmd32-arch' '(?m)^x86 AMD64\s*$' 'x86 AMD64'
Test-Command '7zr-i' "7-Zip \(r\) $([regex]::Escape($sevenZip.version)) \(x86\)" "7-Zip $($sevenZip.version) (x86)"
Test-Command '7zr-a' 'Everything is Ok' 'Everything is Ok'
Test-Command '7zr-t' 'Everything is Ok' 'Everything is Ok'
Test-Command '7zr-x' 'Everything is Ok' 'Everything is Ok'
Test-Command 'roundtrip' 'wow64 round trip' 'the extracted payload'
Test-Command '7zr-far' 'Everything is Ok' 'Everything is Ok'
Test-Command 'wow64-notice' 'Windows container base image' 'the WoW64 NOTICE'
Test-Command 'wow64-manifest' '"syswow64"' 'the WoW64 manifest'

# 7zr extracted every file of the Far Manager archive at the size its headers give
$mtree = Join-Path $results 'far.mtree'
$actual = (Test-Path $mtree) ? (ConvertFrom-Mtree -Line @(Get-Content $mtree)) : @{}
$expected = Get-ExpectedFile -Entry $far -CacheDirectory $CacheDirectory -ExpectedDirectory (Join-Path $repoRoot 'tests/expected')
$problems = @(Compare-ExtractedFile -Expected $expected -Actual $actual)
foreach ($p in $problems | Select-Object -First 20) { $failures.Add("far: $p") }
if ($problems.Count -gt 20) { $failures.Add("far: ... and $($problems.Count - 20) more") }
$summary.Add('')
$summary.Add("7zr extracted $($actual.Count) of the $($expected.Count) files in $farFile$($problems ? " with $($problems.Count) problems" : ', all at the expected size').")

# The manifest written during the build: the forwarders that make 7zr work must be there
$manifestText = (Read-Result 'wow64-manifest').Output -join "`n"
try {
    $manifest = $manifestText | ConvertFrom-Json
    if ($manifest.forwarders.'user32.dll'.CharUpperW -notmatch '^api-ms-win-core-string-l2-1-0\.CharUpperW$') { $failures.Add('manifest: user32.dll does not forward CharUpperW') }
    if (-not $manifest.forwarders.'kernel32legacy.dll'.PSObject.Properties.Count) { $failures.Add('manifest: kernel32legacy.dll has no forwarders') }
    if ($manifest.syswow64 -notcontains 'cmd.exe') { $failures.Add('manifest: cmd.exe is not in SysWOW64') }
    $summary.Add("WoW64 layer: $(@($manifest.syswow64).Count) files in SysWOW64, $(@($manifest.leftOut.PSObject.Properties).Count) left out, user32.dll forwards $(@($manifest.forwarders.'user32.dll'.PSObject.Properties).Count) functions.")
}
catch { $failures.Add("manifest: not valid JSON: $($_.Exception.Message)") }

$report = @("### Smoke test: $Image", '') + $summary
$report | ForEach-Object { Write-Host $_ }
if ($env:GITHUB_STEP_SUMMARY) { $report | Add-Content -Path $env:GITHUB_STEP_SUMMARY }
Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue

if ($failures.Count) {
    $failures | ForEach-Object { Write-Host "::error::$_" }
    throw "$($failures.Count) smoke test failures in $Image"
}
Write-Host "All smoke tests passed for $Image"
