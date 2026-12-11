# 0013. WoW64 variants for ltsc2025 only, from the WOWSupport Feature on Demand

- Status: Proposed
- Date: 2026-12-09
- Deciders: zippy1981
- Related: [images/nanoserver-base-wow64](../../images/nanoserver-base-wow64/README.md), [ADR 0008](0008-images-build-on-self-hosted-runners-and-publish-from-main.md)

## Context

Nano Server ships without WoW64, so every 32-bit (i386) program fails to start with `0xC0000135`. Some tools only ship 32-bit builds. 7-Zip's `7zr.exe` is one: it's PE machine `0x14C`, and it imports x86-only names such as `MSVCRT!_except_handler3`. The owner asked for ltsc2025 bases, with and without PowerShell, that run 32-bit programs.

Nano Server ltsc2025 has Features on Demand. `dism /Online /Get-Capabilities`, run as `ContainerAdministrator` in a `nanoserver:ltsc2025` container, lists 14 `Microsoft.NanoServer.*` capabilities as Not Present. One of them is `Microsoft.NanoServer.Datacenter.WOWSupport~~~~`. The others include `CommandLine.Utilities`, `Globalization`, `PowerShell.Cmdlets` and `WinMgmt`.

Installing WOWSupport behaves like this in a container:

- `dism /Online /Add-Capability` downloads the package, reaches 100% and reports success, but leaves the capability **Install Pending**. Without `/NoRestart`, DISM then waits forever at its Y/N restart prompt. With it, DISM exits with 3010 (restart required).
- The next container started from that filesystem completes the install. The capability is then **Installed**, `SysWOW64` has about 264 files, and the five 64-bit `wow64*.dll` are in `System32`. In a Dockerfile, every `RUN` starts a new container, so the `RUN` after the install completes it.
- 7-Zip's 32-bit `7zr.exe` and the 32-bit `cmd.exe` then run, in process and Hyper-V isolation.

An earlier version of this change copied `SysWOW64` from a Server Core stage by hand. It had to generate forwarder DLLs for `kernel32legacy.dll`, `advapi32legacy.dll` and `user32.dll`, because Nano Server's api-set schema and its missing win32k differ from Server Core. That worked, but it shipped an unsupported mix of Server Core files and generated DLLs. It also raised a licensing question about moving Server Core files into a Nano Server image. The Feature on Demand is Microsoft's own, supported way to add the same thing.

## Decision

We will install the WOWSupport Feature on Demand with DISM and publish two more tags of `zippy1981/nanoserver-base`, for ltsc2025 only:

| Tag | Moves | Image |
| --- | --- | --- |
| `ltsc2025-wow64` | Yes | `ltsc2025` plus WOWSupport |
| `ltsc2025-wow64-<os-build>-<sha7>` | No | `ltsc2025` plus WOWSupport |
| `ltsc2025-pwsh-wow64` | Yes | `ltsc2025-pwsh` plus WOWSupport |
| `ltsc2025-pwsh-wow64-<os-build>-<sha7>` | No | `ltsc2025-pwsh` plus WOWSupport |
| `ltsc2025-pwsh<pwsh-ver>-wow64`, for example `ltsc2025-pwsh7.7.1-wow64` | Yes, on a rebuild of the same PowerShell version | `ltsc2025-pwsh<pwsh-ver>` plus WOWSupport (added 2026-12-11) |

The suffix comes last, after `-pwsh`, like the existing scheme, so `ltsc2025-pwsh` and `ltsc2025-pwsh-wow64` sort together.

One Dockerfile, `images/nanoserver-base-wow64`, builds on either base image, with no Server Core stage. It runs `wow64.cmd` as `ContainerAdministrator`:

1. `wow64.cmd install` runs `dism /Online /NoRestart /Add-Capability`, and treats 3010 as success.
2. `wow64.cmd verify`, in the next `RUN`, requires the capability to be **Installed**, the five `wow64*.dll` to be present and `SysWOW64\cmd.exe` to exist. Otherwise the build fails.
3. Both steps stop TrustedInstaller, which holds `CBS.log` (about 40 MB) open. They then delete the CBS and DISM logs, and `C:\Windows\Temp`, in the same `RUN`, so the logs never reach a layer. No installed file is deleted by hand.
4. Installing the capability appends `%SystemRoot%\System32\Wbem` to the machine `PATH`. `install` saves the `PATH` value and its registry type first, and `verify` puts it back, so the machine `PATH` stays as ADR 0006 and the -pwsh image set it.

### Downloads during the build

The package isn't in the Nano Server image. DISM fetches it from Windows Update (Microsoft's content delivery network) during `docker build`. This differs from the rest of this repo in two ways:

- **No pin and no SHA-256.** Windows Update serves the WOWSupport package that matches the base image's build, and DISM checks the package's Microsoft signature before installing it. The Nano Server base itself is pinned by digest in CI (ADR 0008), so the same base digest gets the same package.
- **CI needs outbound access to Windows Update.** The self-hosted runners already reach GitHub, Docker Hub and Microsoft's registry. On this host each image's install took about 20 minutes (the package is 31 MB to download and 85 MB installed), and the step that completes it a few more. If Windows Update is unreachable, `Add-Capability` fails with a DISM error code and the build fails at that step. It never produces an image without WoW64. A runner behind a proxy or WSUS would need `/Source` and `/LimitAccess` with a local FoD repository, which we don't need today.

### Why ltsc2025 only

CLAUDE.md requires every image to build and work on 2019, 2022 and 2025. This variant is an exception, because the owner asked for 2025 only. It hasn't been tried on ltsc2019 or ltsc2022, whose Nano Server images may not offer the capability at all. The Dockerfile fails the build for any other `WINDOWS_VERSION`, and the workflow builds it only in the 2025 leg.

## Consequences

- **What runs:** 32-bit programs run as `ContainerUser`, in process and Hyper-V isolation. The smoke test runs 7-Zip's `7zr.exe` (information, a round trip and the Far Manager `.7z`), jq's i386 MinGW build, and the 32-bit `cmd.exe`.
- **Support and licensing:** the installed files are Windows' own, installed by Windows' own servicing stack. This settles the support and licensing questions the hand-copied version raised.
- **Size:** each image grows by 468 MB: `ltsc2025` goes from 541 MB to 1,009 MB, and `ltsc2025-pwsh` from 811 MB to 1,279 MB. The hand-trimmed copy added 94 MB.
  - **Where it goes:** the install layer is 435 MB and the completion layer 31 MB. Most of it is the component store (`WinSxS`, about 215 MB more) and the `SysWOW64` payload (88 MB), which servicing needs.
  - **What the cleanup saved:** deleting the logs took the completion layer from 72 MB to 31 MB.
  - **What it can't save:** the install layer still holds `CBS.log` (41 MB). TrustedInstaller is still busy with the pending install when DISM exits, so it doesn't stop and its log can't be deleted. Killing the servicing process to save 41 MB isn't worth the risk.
  - **Why it can't be trimmed later:** Windows images can't be squashed, so deleting files in a later layer doesn't shrink them.
- **Build time and network:** the build depends on Windows Update being reachable, and the 2025 leg takes about 25 minutes longer per image. The job timeout goes from 120 to 180 minutes. See the section on downloads.
- **Related options:** the other Nano Server Features on Demand (`CommandLine.Utilities`, `Globalization`, `PowerShell.Cmdlets`, `WinMgmt` and the rest of the 14) can be added the same way, if an image needs them. `Globalization` might, for example, supply the `icu.dll` that Edit looks for, which hasn't been checked. Each one is its own decision.

## Alternatives considered

- **Copy Server Core's `SysWOW64` by hand, trimmed by an import analysis, plus generated forwarder DLLs:** this was the first version of this change. It added only 94 MB, and 7zr and `cmd.exe` worked. But it was unsupported, needed forwarders for `kernel32legacy.dll`, `advapi32legacy.dll` and `user32.dll`, left out GDI, OLE and shell DLLs, and moved Server Core files into a Nano Server image.
- **Copy all of Server Core's `SysWOW64` unchanged:** 376 MB, and `cmd.exe` still fails because Nano Server's schema sends some kernel32 functions to `kernel32legacy.dll`.
- **Run `StartComponentCleanup /ResetBase` after the install:** Nano Server supports it, and it shrank `WinSxS` from 596 MB to 521 MB in a test container. But it can only run after the install completes, in a later layer, so it adds a layer of deletions instead of making the image smaller. Windows layers can't be squashed.
- **Server Core as the base:** about 5.6 GB, against Nano Server's 0.5 GB.
