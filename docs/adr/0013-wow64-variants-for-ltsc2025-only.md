# 0013. WoW64 variants for ltsc2025 only

- Status: Proposed
- Date: 2026-12-09
- Deciders: zippy1981
- Related: [images/nanoserver-base-wow64](../../images/nanoserver-base-wow64/README.md), [ADR 0008](0008-images-build-on-self-hosted-runners-and-publish-from-main.md), [ADR 0009](0009-the-visual-cpp-runtime-is-copied-into-system32-from-the-redistributable.md)

## Context

Nano Server has no WoW64, so every 32-bit (i386) program fails to start with `0xC0000135`. Some tools only ship 32-bit builds. 7-Zip's `7zr.exe` is one: it's PE machine `0x14C`, and it imports x86-only names such as `MSVCRT!_except_handler3`. The owner asked for ltsc2025 bases, with and without PowerShell, that run 32-bit programs.

A spike on ltsc2025 (build 26100), in both process and Hyper-V isolation, found:

1. **The kernel side works.** Copying Server Core's `C:\Windows\SysWOW64` and the five 64-bit WoW64 DLLs (`wow64.dll`, `wow64base.dll`, `wow64con.dll`, `wow64cpu.dll`, `wow64win.dll`) into the image is enough for a 32-bit program that uses only kernel32 and msvcrt. No registry change is needed. The files must be in the image, not copied into a running container, because `\KnownDlls32` is built from `SysWOW64` when the container starts.
2. **Nano Server's api-set schema differs from Server Core's.** It sends 27 kernel32 contracts (the ANSI, legacy and obsolete ones) to `kernel32legacy.dll`, and some advapi32 contracts to `advapi32legacy.dll`. Neither has a 32-bit build, so the 32-bit `ucrtbase.dll`, and everything that imports it, including `cmd.exe`, fails with `0xC0000135`.
3. **The 32-bit user32 and gdi32 can't initialise.** `gdi32.dll` imports `api-ms-win-gdi-internal-uap-l1-1-0`, which has no host in Nano Server's schema (`0xC0000481`). With that patched out, both fail in DllMain (`0xC0000142`) in both isolation modes, because a Nano Server container has no win32k session. 7zr imports user32 for one function, `CharUpperW`.
4. **Nano Server's own answer is reverse forwarders.** Its 64-bit `user32.dll`, `gdi32.dll` and others are small DLLs in `System32\forwarders`. Nano Server's `user32.dll` forwards 31 string and resource functions (`CharUpperW`, `LoadStringW` and the like) to api-set contracts hosted in kernelbase, and stubs the rest.

## Decision

We will publish two more tags of `zippy1981/nanoserver-base`, for ltsc2025 only:

| Tag | Moves | Image |
| --- | --- | --- |
| `ltsc2025-wow64` | Yes | `ltsc2025` plus WoW64 |
| `ltsc2025-wow64-<os-build>-<sha7>` | No | `ltsc2025` plus WoW64 |
| `ltsc2025-pwsh-wow64` | Yes | `ltsc2025-pwsh` plus WoW64 |
| `ltsc2025-pwsh-wow64-<os-build>-<sha7>` | No | `ltsc2025-pwsh` plus WoW64 |

The suffix comes last, after `-pwsh`, like the existing scheme, so `ltsc2025-pwsh` and `ltsc2025-pwsh-wow64` sort together.

One Dockerfile, `images/nanoserver-base-wow64`, adds a layer on top of either base image. Its Server Core stage runs `Wow64.psm1`, which reads the files as data and never runs them:

- **The files** are the 32-bit counterparts of what Nano Server ships in `System32` (including `forwarders` and `downlevel`), plus their imports, recursively. A file is left out if any static import can't load on Nano Server: a contract with no host in Nano Server's schema, a DLL that's left out, or a function the target doesn't export. That repeats until nothing changes. The en-US `.mui` of each kept file is copied with it.
- **`kernel32legacy.dll` and `advapi32legacy.dll`** are generated 32-bit DLLs that contain only an export table of forwarders. Their names are Nano Server's 64-bit export list plus every name a kept file imports through their contracts. Each forwards to the 32-bit kernel32 or advapi32, or wherever the Server Core schema says those forward it, so nothing loops back through a legacy DLL.
- **`user32.dll`** is a generated forwarder with the forwarded exports of Nano Server's own `forwarders\user32.dll` whose targets exist in 32 bits (24 today). The stubbed exports aren't copied, so a program that needs a real window fails with `0xC0000139` instead of misbehaving.
- **No `gdi32.dll`**, and nothing that needs it or the rest of user32: `ole32`, `shell32`, `comctl32`, `comdlg32` and a handful more. `C:\tools\licenses\wow64\manifest.json` lists every kept file, every forwarder, and every file left out with the reason.

The layer is computed at build time, not committed as a list, so a new Server Core build can add or remove files without a pull request. The build prints the list, the smoke test checks the files that matter, and the build fails if `cmd.exe`, kernel32, kernelbase, ntdll, msvcrt, ucrtbase, advapi32 or oleaut32 would be left out.

### Why ltsc2025 only

CLAUDE.md requires every image to build and work on 2019, 2022 and 2025. This variant is an exception, because the owner asked for 2025 only. ltsc2019 and ltsc2022 would need their own spike: their api-set schemas and forwarders differ, and ltsc2019's Nano Server is older still. The Dockerfile fails the build for any other `WINDOWS_VERSION`, and the workflow builds it only in the 2025 leg.

## Consequences

- 32-bit console programs that use kernel32, advapi32, msvcrt, ucrtbase, oleaut32, combase, ws2_32, crypt32, bcrypt, winhttp and the like run, as `ContainerUser`, in process and Hyper-V isolation. The smoke test runs 7-Zip's 32-bit `7zr.exe` (information, a round trip and the Far Manager `.7z`) and the 32-bit `cmd.exe`.
- Programs that create windows, use GDI, COM's OLE layer or the shell don't run. That matches Nano Server's 64-bit side, where those calls are stubs.
- The layer is about 89 MB of files (265 in `SysWOW64`, plus 1.2 MB of 64-bit DLLs), and adds about 94 MB to each image: `ltsc2025-wow64` is 634 MB against 540 MB, and `ltsc2025-pwsh-wow64` 904 MB against 810 MB.
- The generated forwarders aren't Microsoft files. They're small and contain no code, and the Pester tests load one in a real 32-bit process.
- **Licensing:** the files are Microsoft's, copied from the Server Core image into a Nano Server image. Like the Visual C++ DLLs in ADR 0009, this treats the published image as covered by the Windows container base image licence. `C:\tools\licenses\wow64\NOTICE.txt` says where the files came from. The owner should confirm this reading before the tags are published.
- Microsoft doesn't support WoW64 on Nano Server. A Server Core update could change the schema or the forwarders; the build output and the smoke test are what catch that.

## Alternatives considered

- **Copy all of `SysWOW64` (376 MB) unchanged:** larger, and `cmd.exe` still fails, because of `kernel32legacy.dll`.
- **Copy `kernel32.dll` as `kernel32legacy.dll`:** works for `cmd.exe`, but loads a second, renamed kernel32 into every 32-bit process.
- **Patch the import table of Microsoft's 32-bit `gdi32.dll`:** gets past the missing contract, but then fails in DllMain with `0xC0000142`, and it ships modified Microsoft binaries.
- **Replace Nano Server's `apisetschema.dll` with Server Core's:** would change what every 64-bit program loads, and points contracts at DLLs Nano Server doesn't have.
- **Server Core as the base:** about 5.6 GB, against Nano Server's 0.5 GB.
- **A committed allowlist of SysWOW64 files:** reviewable, but it goes stale with every monthly Server Core update.
