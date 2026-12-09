# nanoserver-base-wow64: nanoserver-base with WoW64, so 32-bit (x86) console programs run on Nano Server 2025.
#
# Published as zippy1981/nanoserver-base:ltsc2025-wow64, and as ltsc2025-pwsh-wow64 when built on the -pwsh image.
# ltsc2025 only (docs/adr/0013). Nano Server has no WoW64, so 32-bit programs fail with 0xC0000135. This adds the
# 64-bit WoW64 DLLs to C:\Windows\System32 and the 32-bit system files to C:\Windows\SysWOW64, from a Server Core
# stage of the same version, never from the host. Wow64.psm1 keeps only the 32-bit counterparts of what Nano Server
# ships that can load on it, and writes forwarder DLLs (user32.dll, kernel32legacy.dll and advapi32legacy.dll) that
# make up for what Nano Server's api-set schema and missing win32k change. Programs that need windows or GDI (user32, gdi32, ole32,
# shell32) still don't run. C:\tools\licenses\wow64\manifest.json lists every file, and what was left out and why.
#
# Licensing: the WoW64 files are Microsoft Windows files from the Server Core base image, used under the Windows
# container base image licence; C:\tools\licenses\wow64\NOTICE.txt says so. The forwarder DLLs are generated
# during the build and contain no code. The base image's licences are in C:\tools\licenses.
#
# Build from this folder after building nanoserver-base (..\nanoserver-base\build.cmd does it for 2025):
#   docker build --memory 4g --build-arg BASE_IMAGE=nanoserver-base:ltsc2025 -t nanoserver-base:ltsc2025-wow64 .
#   docker build --memory 4g --build-arg BASE_IMAGE=nanoserver-base:ltsc2025-pwsh -t nanoserver-base:ltsc2025-pwsh-wow64 .
# Each build argument is described where it is declared below.

# Windows Server LTSC version to build for. Only 2025 (the default) is supported, and other values fail the build.
# Set with --build-arg WINDOWS_VERSION=2025.
ARG WINDOWS_VERSION=2025
# The nanoserver-base image (or its -pwsh variant) to add WoW64 to. CI passes the image it has just built and tested.
# Set with --build-arg BASE_IMAGE=nanoserver-base:ltsc2025-pwsh.
ARG BASE_IMAGE=zippy1981/nanoserver-base:ltsc${WINDOWS_VERSION}
# The Server Core image the WoW64 files come from. It must be the same LTSC version as BASE_IMAGE; CI pins it to the
# digest it pulled. Set with --build-arg WOW64_IMAGE=mcr.microsoft.com/windows/servercore:ltsc2025-amd64.
ARG WOW64_IMAGE=mcr.microsoft.com/windows/servercore:ltsc${WINDOWS_VERSION}-amd64

# Collects what Wow64.psm1 needs to know about this Nano Server: its api-set schema, its user32 reverse forwarder,
# its kernel32legacy.dll and advapi32legacy.dll, and the names of the files in System32 and its forwarders and downlevel folders.
FROM ${BASE_IMAGE} AS nano

USER ContainerAdministrator
RUN mkdir C:\nano\forwarders && \
    copy C:\Windows\System32\apisetschema.dll C:\nano\ && \
    copy C:\Windows\System32\kernel32legacy.dll C:\nano\ && \
    copy C:\Windows\System32\advapi32legacy.dll C:\nano\ && \
    copy C:\Windows\System32\forwarders\user32.dll C:\nano\forwarders\ && \
    dir /b /a-d C:\Windows\System32 C:\Windows\System32\forwarders C:\Windows\System32\downlevel > C:\nano\system32-files.txt

FROM ${WOW64_IMAGE} AS wow64

SHELL ["powershell", "-NoLogo", "-NoProfile", "-Command", "$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue';"]

ARG WINDOWS_VERSION

COPY --from=nano C:/nano/ C:/nano/
COPY Wow64.psm1 C:/build/

# Prints what is kept, what is left out and why, and the forwarders. The 32-bit cmd.exe, kernel32, msvcrt, ucrtbase,
# advapi32 and oleaut32 must be kept, or the build fails.
RUN if (${env:WINDOWS_VERSION} -ne '2025') { throw ('WoW64 is only built for ltsc2025 (docs/adr/0013), not ' + ${env:WINDOWS_VERSION}) }; \
    Import-Module C:\build\Wow64.psm1; \
    $plan = Export-Wow64Layer -Wow64Directory C:\Windows\SysWOW64 -Wow64HostDirectory C:\Windows\System32 -NanoDirectory C:\nano -Destination C:\wow64; \
    'Kept ' + $plan.Keep.Count + ' 32-bit files. Left out ' + $plan.Dropped.Count + ':'; \
    $plan.Dropped.GetEnumerator() | ForEach-Object { '  ' + $_.Key + ': ' + ($_.Value -join '; ') }; \
    $plan.Forwarders.GetEnumerator() | ForEach-Object { 'Forwarder ' + $_.Key + ': ' + $_.Value.Count + ' exports' }; \
    $size = (Get-ChildItem -Recurse -File C:\wow64 | Measure-Object -Sum Length).Sum; \
    'Layer: ' + [Math]::Round($size / 1MB, 1) + ' MB'

FROM ${BASE_IMAGE}

COPY --from=wow64 C:/wow64/Windows/System32/ C:/Windows/System32/
COPY --from=wow64 C:/wow64/Windows/SysWOW64/ C:/Windows/SysWOW64/
COPY --from=wow64 C:/wow64/tools/licenses/wow64/ C:/tools/licenses/wow64/
