<#
.SYNOPSIS
    Measures what a curl.exe can do on Nano Server: its version, help and option inventory, PE imports, and runtime
    behaviour against a controlled HTTPS server, as ContainerUser (issue 11).

.DESCRIPTION
    Runs on a Windows host or self-hosted runner with Docker in Windows-containers mode. It:

      1. creates a throwaway PKI (New-CurlTestPki.ps1) and starts Caddy (pinned by version and upstream SHA-512) in
         its own Nano Server container on the default nat network, serving tests/curl/Caddyfile;
      2. creates a probe container from -Image, copies the probe scripts, assets and an optional candidate
         curl.exe in with docker cp (no bind mounts), and maps the *.curl.test names to the server in its hosts file;
      3. records the inventory: where curl resolves, curl --version and -V, --help, --help all, --help category and
         every category page, --manual, and the OS build;
      4. runs every probe in probes.json as ContainerUser: first with the test CA untrusted, then again after the
         test CA is added to the LocalMachine Root store with certoc.exe (as ContainerAdministrator);
      5. copies the curl.exe out, reads its PE header and imports, and writes everything under -OutputDirectory:
         raw/ (every command, stdout, stderr and exit code), inventory.json, results.json and summary.md.

    A probe that doesn't meet its expectation is recorded as FAIL and doesn't stop the run. Without -Strict (the
    baseline), the script exits non-zero only when it can't run the probes. With -Strict (a candidate), every probe
    must pass except those listed for this Windows version in -KnownFailures, and those must still fail, so a fixed
    limitation gets its entry removed.

.PARAMETER WindowsVersion
    The LTSC version: 2019, 2022 or 2025.

.PARAMETER Image
    The image to probe. Defaults to mcr.microsoft.com/windows/nanoserver:ltsc<version>-amd64, the inbox baseline.

.PARAMETER Candidate
    A curl.exe on this machine to test instead of the image's own. It's copied to C:\probe\candidate\curl.exe.

.PARAMETER Curl
    The curl command the probes run inside the container. Defaults to C:\Windows\System32\curl.exe, or the
    candidate when -Candidate is given. Use curl.exe to test whatever PATH resolves.

.PARAMETER ServerImage
    The Nano Server image Caddy runs in. Defaults to the Nano Server base for -WindowsVersion.

.PARAMETER OutputDirectory
    Where the results go. Replaced if it exists.

.PARAMETER CacheDirectory
    Where the Caddy download is kept between runs.

.PARAMETER Isolation
    docker --isolation for both containers: process or hyperv. Defaults to the engine's default.

.PARAMETER Strict
    Fail unless every probe passes, apart from the known failures.

.PARAMETER KnownFailures
    A JSON file of probes that are expected to fail, each with the Windows versions it fails on and why. Only used
    with -Strict. Defaults to tests/curl/known-failures.json.

.EXAMPLE
    ./tests/curl/Invoke-CurlProbe.ps1 -WindowsVersion 2022 -OutputDirectory ./out/curl-baseline/ltsc2022

.EXAMPLE
    ./tests/curl/Invoke-CurlProbe.ps1 -WindowsVersion 2019 -Candidate ./out/curl/curl.exe -OutputDirectory ./out/probe-2019
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'CI log output goes to the host on purpose')]
param(
    [Parameter(Mandatory)]
    [ValidateSet('2019', '2022', '2025')]
    [string] $WindowsVersion,

    [string] $Image,

    [string] $Candidate,

    [string] $Curl,

    [string] $ServerImage,

    [Parameter(Mandatory)]
    [string] $OutputDirectory,

    [string] $CacheDirectory = (Join-Path ($env:RUNNER_TOOL_CACHE ? $env:RUNNER_TOOL_CACHE : [IO.Path]::GetTempPath()) 'curl-probe-cache'),

    [ValidateSet('', 'process', 'hyperv')]
    [string] $Isolation = '',

    [switch] $Strict,

    [string] $KnownFailures = (Join-Path $PSScriptRoot 'known-failures.json')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
Import-Module (Join-Path $PSScriptRoot 'CurlProbe.psm1') -Force

# Caddy, the test server (Apache-2.0). Upstream publishes SHA-512 checksums only.
$caddyVersion = '2.11.9'
$caddySha512 = '98753d5d42650383d00619ac70917a217141f9e92314185bf6c1b8b439cfcfdf8393da0ebb4675c8cb3b23d29a19aabe99dc5aca64fa1bfc3a1ba22509b06871'

if (-not $Image) { $Image = "mcr.microsoft.com/windows/nanoserver:ltsc$WindowsVersion-amd64" }
if (-not $ServerImage) { $ServerImage = "mcr.microsoft.com/windows/nanoserver:ltsc$WindowsVersion-amd64" }
if (-not $Curl) { $Curl = $Candidate ? 'C:\probe\candidate\curl.exe' : 'C:\Windows\System32\curl.exe' }

$tag = -join ((1..4) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
$labels = @('--label', 'com.zippy1981.created-by=claude-code', '--label', "com.zippy1981.session=$tag", '--label', 'com.zippy1981.purpose=curl-probe')
$isolationArgs = $Isolation ? @('--isolation', $Isolation) : @()
$serverName = "claude-curl-srv-$tag"
$probeName = "claude-curl-probe-$tag"

if (Test-Path $OutputDirectory) { Remove-Item -Recurse -Force -LiteralPath $OutputDirectory }
$out = (New-Item -ItemType Directory -Force -Path $OutputDirectory).FullName
$raw = (New-Item -ItemType Directory -Path (Join-Path $out 'raw')).FullName
$stage = (New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "curl-probe-$tag")).FullName

function Invoke-Docker {
    $output = & docker @args 2>&1
    if ($LASTEXITCODE) { throw "docker $($args -join ' ') failed ($LASTEXITCODE): $output" }
    $output
}

# --- Caddy ---------------------------------------------------------------------------------------------------------
$null = New-Item -ItemType Directory -Force -Path $CacheDirectory
$caddyZip = Join-Path $CacheDirectory "caddy_${caddyVersion}_windows_amd64.zip"
if (-not (Test-Path $caddyZip) -or (Get-FileHash -Algorithm SHA512 $caddyZip).Hash -ne $caddySha512) {
    Write-Host "Downloading Caddy $caddyVersion"
    Invoke-WebRequest -Uri "https://github.com/caddyserver/caddy/releases/download/v$caddyVersion/caddy_${caddyVersion}_windows_amd64.zip" -OutFile $caddyZip -MaximumRetryCount 3
    if ((Get-FileHash -Algorithm SHA512 $caddyZip).Hash -ne $caddySha512) { throw "$caddyZip doesn't match the pinned SHA-512" }
}

# --- Stage the server and the probe files --------------------------------------------------------------------------
$srv = (New-Item -ItemType Directory -Path (Join-Path $stage 'srv')).FullName
Expand-Archive -Path $caddyZip -DestinationPath (Join-Path $stage 'caddy')
Copy-Item (Join-Path $stage 'caddy/caddy.exe'), (Join-Path $PSScriptRoot 'Caddyfile') $srv
& (Join-Path $PSScriptRoot 'New-CurlTestPki.ps1') -OutputDirectory (Join-Path $srv 'pki') | Out-Null
$www = (New-Item -ItemType Directory -Path (Join-Path $srv 'www')).FullName
[IO.File]::WriteAllText((Join-Path $www 'range.txt'), "0123456789abcdefghijklmnopqrstuvwxyz`n")
[IO.File]::WriteAllText((Join-Path $www 'big.txt'), (-join (1..200 | ForEach-Object { 'line {0:d4} the quick brown fox jumps over the lazy dog' -f $_ + "`n" })))

$probe = (New-Item -ItemType Directory -Path (Join-Path $stage 'probe')).FullName
$assets = (New-Item -ItemType Directory -Path (Join-Path $probe 'assets')).FullName
Copy-Item -Recurse (Join-Path $srv 'pki') (Join-Path $assets 'pki')
[IO.File]::WriteAllText((Join-Path $assets 'upload.txt'), 'upload body for probes')
[IO.File]::WriteAllText((Join-Path $assets 'partial-seed.txt'), '0123456789')
[IO.File]::WriteAllText((Join-Path $assets 'curlrc.txt'), "url = `"http://server.curl.test:8080/hello`"`nsilent`nshow-error`n")
[IO.File]::WriteAllText((Join-Path $assets 'netrc.txt'), "machine server.curl.test login probe password probe-pass`n")
# The IDN probe reads its URL from a UTF-8 config file, so the code page cmd reads the script in does not matter
[IO.File]::WriteAllText((Join-Path $assets 'idn.txt'), "url = `"https://b$([char]0xFC)cher.curl.test:8443/hello`"`n", [Text.UTF8Encoding]::new($false))
# A second client PFX made by OpenSSL, when it is installed, to tell a PFX-format problem from a Schannel one
$openssl = Get-Command openssl -ErrorAction SilentlyContinue
if ($openssl) {
    & $openssl pkcs12 -export -in (Join-Path $assets 'pki/client.pem') -inkey (Join-Path $assets 'pki/client.key') -passout pass:probe `
        -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 -out (Join-Path $assets 'pki/client-openssl.p12')
    if ($LASTEXITCODE) { throw "openssl pkcs12 failed: $LASTEXITCODE" }
}
if ($Candidate) {
    $null = New-Item -ItemType Directory -Path (Join-Path $probe 'candidate')
    Copy-Item -LiteralPath $Candidate (Join-Path $probe 'candidate/curl.exe')
}
$scripts = (New-Item -ItemType Directory -Path (Join-Path $probe 'p')).FullName

$utf8 = [Text.UTF8Encoding]::new($false)
$oem = [Text.Encoding]::GetEncoding(437)
function Add-ProbeScript([string] $Id, [string] $Body) {
    # cmd reads a batch file in the OEM code page, and Nano Server has no chcp, so the scripts are written in code
    # page 437. ContainerUser can't write its own %TEMP% under docker exec, so each script works in C:\pw, which it
    # can create (as the image smoke tests create C:\r).
    [IO.File]::WriteAllText((Join-Path $scripts "$Id.cmd"), "@echo off`r`nif not exist C:\pw mkdir C:\pw`r`n$Body`r`nexit /b %ERRORLEVEL%`r`n", $oem)
}

# Inventory commands, in cmd-file syntax (%% is a literal %)
$categories = 'auth', 'connection', 'curl', 'deprecated', 'dns', 'file', 'ftp', 'global', 'http', 'imap', 'important', 'ldap', 'output', 'pop3', 'post', 'proxy', 'scp', 'sftp', 'smtp', 'ssh', 'telnet', 'tftp', 'timeout', 'tls', 'upload', 'verbose'
$inventoryCommands = [ordered]@{
    'user' = 'echo %USERNAME%'
    'where' = 'where.exe curl.exe'
    'path-curl' = 'for %%i in (curl.exe) do @echo %%~$PATH:i'
    'ver' = 'ver'
    'os-build' = 'reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion"'
    'curl-files' = 'dir C:\Windows\System32\curl* C:\Windows\System32\libcurl*'
    'version' = "`"$Curl`" --version"
    'V' = "`"$Curl`" -V"
    'help' = "`"$Curl`" --help"
    'help-all' = "`"$Curl`" --help all"
    'help-category' = "`"$Curl`" --help category"
    'manual' = "`"$Curl`" --manual"
}
foreach ($c in $categories) { $inventoryCommands["help-$c"] = "`"$Curl`" --help $c" }
foreach ($i in $inventoryCommands.GetEnumerator()) { Add-ProbeScript "inv-$($i.Key)" $i.Value }

$probes = @((Get-Content -Raw (Join-Path $PSScriptRoot 'probes.json') | ConvertFrom-Json).probes)
function Expand-Probe($Probe, [string] $Ip) {
    # Outside the trust group, --ssl-no-revoke: the test CA has no CRL or OCSP endpoint, and Schannel fails closed
    # without one (the trust probes measure that). An older curl that lacks the option fails these probes visibly.
    $c = ($Probe.group -eq 'trust') ? "`"$Curl`"" : "`"$Curl`" --ssl-no-revoke"
    $Probe.cmd.Replace('%', '%%').Replace('{curl}', $c).Replace('{assets}', 'C:\probe\assets').Replace('{tmp}', 'C:\pw').
    Replace('{S}', 'https://server.curl.test:8443').Replace('{H}', 'http://server.curl.test:8080').Replace('{ip}', $Ip)
}

$summary = [Collections.Generic.List[string]]::new()
$results = [Collections.Generic.List[object]]::new()

try {
    # --- Server ----------------------------------------------------------------------------------------------------
    Invoke-Docker create --name $serverName @labels @isolationArgs $ServerImage C:\srv\caddy.exe run --config C:\srv\Caddyfile --adapter caddyfile | Out-Null
    Invoke-Docker cp $srv "${serverName}:C:\srv" | Out-Null
    Invoke-Docker start $serverName | Out-Null
    $ip = (Invoke-Docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $serverName | Select-Object -First 1).Trim()
    if ($ip -notmatch '^\d+\.\d+\.\d+\.\d+$') { throw "No IPv4 address for $serverName ($ip)" }
    Write-Host "Caddy $caddyVersion is at $ip"

    foreach ($p in $probes) { Add-ProbeScript $p.id (Expand-Probe $p $ip) }
    $names = 'server.curl.test proxy.curl.test mtls.curl.test xn--bcher-kva.curl.test'
    [IO.File]::WriteAllText((Join-Path $scripts 'setup-hosts.cmd'), "@echo off`r`n>>C:\Windows\System32\drivers\etc\hosts echo $ip $names`r`ntype C:\Windows\System32\drivers\etc\hosts`r`n", $utf8)
    # Nano Server has neither certutil nor (on every version) certoc, so the test CA goes into the LocalMachine Root
    # store as a registry blob: one CERT_CERT_PROP_ID (32) property holding the DER certificate, under its SHA-1
    # thumbprint. That's the store's own format, so Schannel and CryptoAPI see it as a normal root.
    $der = [IO.File]::ReadAllBytes((Join-Path $assets 'pki/ca.cer'))
    $thumb = [Security.Cryptography.SHA1]::HashData($der) | ForEach-Object { $_.ToString('X2') } | Join-String
    $blob = [BitConverter]::GetBytes([uint32]32) + [BitConverter]::GetBytes([uint32]1) + [BitConverter]::GetBytes([uint32]$der.Length) + $der
    $reg = @('Windows Registry Editor Version 5.00', '', "[HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\SystemCertificates\ROOT\Certificates\$thumb]",
        ('"Blob"=hex:' + (($blob | ForEach-Object { $_.ToString('x2') }) -join ',')), '') -join "`r`n"
    [IO.File]::WriteAllText((Join-Path $assets 'trust-ca.reg'), $reg, [Text.UnicodeEncoding]::new($false, $true))
    [IO.File]::WriteAllText((Join-Path $scripts 'trust.cmd'), "@echo off`r`nreg import C:\probe\assets\trust-ca.reg`r`nif errorlevel 1 exit /b %ERRORLEVEL%`r`nreg query HKLM\SOFTWARE\Microsoft\SystemCertificates\ROOT\Certificates\$thumb`r`nexit /b %ERRORLEVEL%`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $scripts 'certtools.cmd'), "@echo off`r`nfor %%i in (certoc.exe certutil.exe) do @echo %%i=%%~`$PATH:i`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $scripts 'wait.cmd'), "@echo off`r`nC:\Windows\System32\curl.exe -sS --retry 30 --retry-delay 1 --retry-connrefused --retry-all-errors -o NUL -w `"%%{http_code}`" http://server.curl.test:8080/hello`r`nexit /b %ERRORLEVEL%`r`n", $utf8)

    # --- Probe container -------------------------------------------------------------------------------------------
    Invoke-Docker create --name $probeName --user ContainerUser @labels @isolationArgs $Image ping -t localhost | Out-Null
    Invoke-Docker cp $probe "${probeName}:C:\probe" | Out-Null
    Invoke-Docker start $probeName | Out-Null

    function Invoke-InContainer([string] $Id, [string] $Script, [string] $User = 'ContainerUser') {
        $errFile = Join-Path $raw "$Id.stderr.txt"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $stdout = & docker exec -u $User $probeName cmd /S /C "C:\probe\p\$Script.cmd" 2>$errFile
        $exit = $LASTEXITCODE
        $sw.Stop()
        $text = ($stdout -join "`n")
        Set-Content -LiteralPath (Join-Path $raw "$Id.stdout.txt") -Value $text -NoNewline
        Set-Content -LiteralPath (Join-Path $raw "$Id.exit.txt") -Value $exit -NoNewline
        Copy-Item -LiteralPath (Join-Path $scripts "$Script.cmd") (Join-Path $raw "$Id.cmd")
        [pscustomobject]@{ stdout = $text; stderr = ((Get-Content -Raw -LiteralPath $errFile) ?? ''); exit = $exit; ms = $sw.ElapsedMilliseconds }
    }

    $hosts = Invoke-InContainer 'setup-hosts' 'setup-hosts' 'ContainerAdministrator'
    if ($hosts.exit) { throw "Couldn't write the hosts file: $($hosts.stdout) $($hosts.stderr)" }
    $wait = Invoke-InContainer 'wait-for-server' 'wait'
    if ($wait.stdout -ne '200') { throw "The test server didn't answer: $($wait.stdout) $($wait.stderr)" }

    # --- Inventory -------------------------------------------------------------------------------------------------
    $inv = [ordered]@{}
    foreach ($k in $inventoryCommands.Keys) {
        if ($k -like 'help-*' -and $k -notin 'help-all', 'help-category') {
            $cat = $k.Substring(5)
            if (-not $inv.Contains('help-category') -or $inv['help-category'].stdout -notmatch "(?m)^\s+$([regex]::Escape($cat))\s") { continue }
        }
        $inv[$k] = Invoke-InContainer "inv-$k" "inv-$k"
    }

    # --- Probes ----------------------------------------------------------------------------------------------------
    function Test-Probe($p) {
        $r = Invoke-InContainer $p.id $p.id
        $e = $p.expect
        $ok = $true
        if ($e.PSObject.Properties['exit'] -and $r.exit -ne $e.exit) { $ok = $false }
        if ($e.PSObject.Properties['exitNot'] -and $r.exit -eq $e.exitNot) { $ok = $false }
        if ($e.PSObject.Properties['match'] -and $r.stdout -notmatch $e.match) { $ok = $false }
        $results.Add([pscustomobject][ordered]@{
                id = $p.id; phase = $p.phase; group = $p.group; feature = $p.feature
                command = (Expand-Probe $p $ip).Replace('%%', '%'); exit = $r.exit; ms = $r.ms
                result = $ok ? 'PASS' : 'FAIL'
                stdout = ($r.stdout.Length -gt 400) ? $r.stdout.Substring(0, 400) + '...' : $r.stdout
                stderr = ($r.stderr.Length -gt 400) ? $r.stderr.Substring(0, 400) + '...' : $r.stderr.Trim()
            })
        Write-Host ("{0,-4} {1,-36} exit {2}" -f ($ok ? 'PASS' : 'FAIL'), $p.id, $r.exit)
    }
    foreach ($p in $probes | Where-Object phase -EQ 'before-trust') { Test-Probe $p }
    $certTools = Invoke-InContainer 'cert-tools' 'certtools'
    $trust = Invoke-InContainer 'trust-test-ca' 'trust' 'ContainerAdministrator'
    Write-Host "reg import of the test CA into LocalMachine Root: exit $($trust.exit)"
    foreach ($p in $probes | Where-Object phase -EQ 'after-trust') { Test-Probe $p }
}
finally {
    $exe = Join-Path $out 'curl.exe'
    if (& docker ps -aq --filter "name=^$probeName$") {
        & docker stop -t 2 $probeName 2>$null | Out-Null
        $source = $Candidate ? 'C:\probe\candidate\curl.exe' : ($Curl -like 'C:\*' ? $Curl : 'C:\Windows\System32\curl.exe')
        & docker cp "${probeName}:$source" $exe 2>$null | Out-Null
        & docker container remove -f $probeName 2>$null | Out-Null
    }
    & docker logs $serverName *> (Join-Path $raw 'caddy.log')
    & docker container remove -f $serverName 2>$null | Out-Null
    Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
}

# --- Write the results -----------------------------------------------------------------------------------------------
$imageInfo = (Invoke-Docker image inspect $Image) | ConvertFrom-Json
$osBuild = if ($inv.Contains('os-build')) {
    $reg = $inv['os-build'].stdout
    $get = { param($n) if ($reg -match "(?m)^\s+$n\s+REG_\w+\s+(.+)$") { $Matches[1].Trim() } }
    $ubr = & $get 'UBR'
    '10.0.{0}.{1}' -f (& $get 'CurrentBuild'), ($ubr -match '^0x' ? [Convert]::ToInt32($ubr, 16) : $ubr)
}
$version = ConvertFrom-CurlVersion -Text ($inv['V'].stdout ?? '')
$helpAll = ($inv.Contains('help-all') -and -not $inv['help-all'].exit) ? (ConvertFrom-CurlHelp -Text $inv['help-all'].stdout) : $null
$helpShort = ConvertFrom-CurlHelp -Text ($inv['help'].stdout ?? '')
$cats = @(if ($inv.Contains('help-category') -and -not $inv['help-category'].exit) { ConvertFrom-CurlHelpCategory -Text $inv['help-category'].stdout })
$categoryOptions = [ordered]@{}
foreach ($c in $cats) { if ($inv.Contains("help-$($c.name)")) { $categoryOptions[$c.name] = @((ConvertFrom-CurlHelp -Text $inv["help-$($c.name)"].stdout).options.long) } }
$pe = (Test-Path $exe) ? (Get-PEInfo -Path $exe) : $null

$inventory = [ordered]@{
    windows_version = $WindowsVersion
    image = $Image
    image_id = $imageInfo[0].Id
    image_digest = @($imageInfo[0].RepoDigests) | Select-Object -First 1
    image_os_version = $imageInfo[0].OsVersion
    os_build = $osBuild
    isolation = $Isolation ? $Isolation : 'engine default'
    user = $inv['user'].stdout.Trim()
    curl = $Curl
    where_exe = [ordered]@{ exit = $inv['where'].exit; stdout = $inv['where'].stdout; stderr = $inv['where'].stderr.Trim() }
    path_resolves_to = $inv['path-curl'].stdout.Trim()
    version = $version
    help_exit = $inv['help'].exit
    help_all_exit = $inv['help-all'].exit
    help_all_option_count = $helpAll ? @($helpAll.options).Count : $null
    help_option_count = @($helpShort.options).Count
    help_categories = $cats
    help_category_options = $categoryOptions
    manual = [ordered]@{ exit = $inv['manual'].exit; bytes = $inv['manual'].stdout.Length; first_line = ($inv['manual'].stdout -split "`n" | Select-Object -First 1) }
    pe = $pe
    cert_tools = $certTools.stdout.Trim()
    trust_install = [ordered]@{ command = 'reg import trust-ca.reg (LocalMachine Root, as ContainerAdministrator)'; exit = $trust.exit; stdout = $trust.stdout.Trim(); stderr = $trust.stderr.Trim() }
    caddy = $caddyVersion
}
$inventory | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $out 'inventory.json')
if ($helpAll) { $helpAll | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $out 'options.json') }
else { $helpShort | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $out 'options.json') }
$results | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $out 'results.json')

$pass = @($results | Where-Object result -EQ 'PASS').Count
$summary.Add("### curl probe: $Image")
$summary.Add('')
$summary.Add("| | |")
$summary.Add('| --- | --- |')
$summary.Add("| Image | ``$($inventory.image_digest)`` |")
$summary.Add("| OS build | $osBuild |")
$summary.Add("| curl | ``$Curl`` |")
$summary.Add("| curl -V | ``$($version.first_line)`` |")
$summary.Add("| TLS | $($version.tls -join ', ') |")
$summary.Add("| Protocols | $($version.protocols -join ' ') |")
$summary.Add("| Features | $($version.features -join ' ') |")
$summary.Add("| Options in --help all | $($inventory.help_all_option_count ?? "n/a (exit $($inventory.help_all_exit))") |")
$summary.Add("| PE | $($pe ? "$($pe.architecture), imports $($pe.imports -join ' ')" : 'not copied') |")
$summary.Add("| Probes passed | $pass of $($results.Count) |")
$summary.Add('')
$summary.Add('| Probe | Feature | Exit | Result |')
$summary.Add('| --- | --- | --- | --- |')
foreach ($r in $results) { $summary.Add("| ``$($r.id)`` | $($r.feature) | $($r.exit) | $($r.result) |") }
$summary | Set-Content (Join-Path $out 'summary.md')
if ($env:GITHUB_STEP_SUMMARY) { $summary | Add-Content $env:GITHUB_STEP_SUMMARY }
Write-Host "$pass of $($results.Count) probes passed. Results in $out"

if ($Strict) {
    $known = @((Get-Content -Raw $KnownFailures | ConvertFrom-Json).failures | Where-Object { $WindowsVersion -in $_.windows })
    $problems = [Collections.Generic.List[string]]::new()
    foreach ($r in $results) {
        $k = $known | Where-Object id -EQ $r.id
        if ($k -and $r.result -eq 'PASS') { $problems.Add("$($r.id) is listed as a known failure on $WindowsVersion ($($k.reason)) but passed; remove it from $(Split-Path -Leaf $KnownFailures)") }
        elseif (-not $k -and $r.result -ne 'PASS') { $problems.Add("$($r.id) failed: exit $($r.exit), $($r.stdout) $($r.stderr)") }
    }
    foreach ($k in $known) { if ($k.id -notin $results.id) { $problems.Add("$($k.id) is a known failure but didn't run") } }
    if ($problems.Count) {
        $problems | ForEach-Object { Write-Host "::error::$_" }
        throw "$($problems.Count) probe problems on ltsc$WindowsVersion"
    }
    Write-Host "Every probe passed on ltsc$WindowsVersion, apart from $($known.Count) known failures"
}
