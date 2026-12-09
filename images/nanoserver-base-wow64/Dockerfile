# nanoserver-base-wow64: nanoserver-base with WoW64, so 32-bit (x86) programs run on Nano Server 2025.
#
# Published as zippy1981/nanoserver-base:ltsc2025-wow64, and as ltsc2025-pwsh-wow64 when built on the -pwsh image.
# ltsc2025 only (docs/adr/0013). Nano Server ships without WoW64, so 32-bit programs fail with 0xC0000135. This adds
# Microsoft's Nano Server WoW64 Feature on Demand, Microsoft.NanoServer.Datacenter.WOWSupport, with DISM. DISM
# downloads the package from Windows Update while the image builds, so the build needs internet access. DISM leaves
# the install pending, and it completes when the next RUN starts a new container, which then checks it's Installed.
#
# Licensing: WOWSupport is part of Windows, installed from Microsoft's own source under the Windows container base
# image licence. Nothing else is added. The base image's licences are in C:\tools\licenses.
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

FROM ${BASE_IMAGE}

ARG WINDOWS_VERSION

# DISM needs an administrator. The script is a few hundred bytes and stays in C:\tools\wow64 for reference.
USER ContainerAdministrator
COPY wow64.cmd C:/tools/wow64/

RUN if not "%WINDOWS_VERSION%"=="2025" (echo WoW64 is only built for ltsc2025 ^(docs/adr/0013^), not %WINDOWS_VERSION%& exit /b 1)
RUN C:\tools\wow64\wow64.cmd install
# A new container: Windows has completed the pending install, so the capability must now be Installed
RUN C:\tools\wow64\wow64.cmd verify

USER ContainerUser
