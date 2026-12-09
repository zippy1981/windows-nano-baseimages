# nanoserver-base-wow64

[nanoserver-base](../nanoserver-base/README.md) with WoW64, so 32-bit (x86) programs run on Nano Server. ltsc2025 only ([ADR 0013](../../docs/adr/0013-wow64-variants-for-ltsc2025-only.md)).

| Tag | Built on |
| --- | --- |
| `zippy1981/nanoserver-base:ltsc2025-wow64` | `ltsc2025` |
| `zippy1981/nanoserver-base:ltsc2025-pwsh-wow64` | `ltsc2025-pwsh` |

```dockerfile
FROM zippy1981/nanoserver-base:ltsc2025-wow64
RUN curl -fsSL -o C:\tools\bin\7zr.exe https://github.com/ip7z/7zip/releases/download/26.06/7zr.exe
```

## Why

Nano Server ships without WoW64, so every 32-bit program fails to start with `0xC0000135`. Some tools only ship 32-bit builds, such as 7-Zip's `7zr.exe`.

## What's added

Microsoft's Nano Server WoW64 Feature on Demand, `Microsoft.NanoServer.Datacenter.WOWSupport`. Nothing is copied in by hand. The [Dockerfile](Dockerfile) runs [wow64.cmd](wow64.cmd) as `ContainerAdministrator`, in two steps:

1. `wow64.cmd install` runs `dism /Online /NoRestart /Add-Capability`. DISM downloads the package from Windows Update and leaves it **Install Pending**, exiting with 3010.
2. `wow64.cmd verify` runs in the next `RUN`, which is a new container, so Windows has completed the install. It requires the capability to be **Installed** and the WoW64 files to be present, or the build fails.

Both steps stop TrustedInstaller, which holds `CBS.log` open, and delete the CBS and DISM logs in the same `RUN`, so the logs aren't in the image. The capability appends `%SystemRoot%\System32\Wbem` to the machine `PATH`. `install` saves the `PATH` first and `verify` puts it back, so it stays as the base image set it. The build needs internet access to Windows Update. The final user is `ContainerUser`, as in the base image.

The capability adds the five 64-bit `wow64*.dll` to `C:\Windows\System32`, and about 264 files to `C:\Windows\SysWOW64`, with their component store entries.

| Image | Size | Added |
| --- | --- | --- |
| `ltsc2025` | 541 MB | |
| `ltsc2025-wow64` | 1,009 MB | +468 MB |
| `ltsc2025-pwsh` | 811 MB | |
| `ltsc2025-pwsh-wow64` | 1,279 MB | +468 MB |

Most of the size is the component store (`WinSxS`), which Windows servicing needs, so it isn't trimmed.

## Known limitations

- **ltsc2025 only.** ltsc2019 and ltsc2022 haven't been tried.
- **The build downloads from Windows Update.** If it can't reach it, the build fails at the install step. It never produces an image without WoW64.
- **No 32-bit GDI.** The feature has no 32-bit `gdi32.dll`, so a program that imports it fails with `0xC0000135`. 32-bit programs that use kernel32, advapi32, msvcrt, oleaut32, shlwapi and user32's string functions work.

## Tests

`smoke-test.ps1` runs in CI on the ltsc2025 leg, as `ContainerUser`, against both tags. It checks that:

1. The five `wow64*.dll` are in `System32`.
2. The 32-bit `cmd.exe` runs, reports build 26100, and sees `PROCESSOR_ARCHITECTURE=x86` and `PROCESSOR_ARCHITEW6432=AMD64`.
3. jq's i386 build (`jq-windows-i386.exe` 1.8.2, a small MinGW program, pinned by the release's SHA-256) runs a filter.
4. 7-Zip's 32-bit `7zr.exe` 26.06 (pinned by SHA-256) reports its version, creates, tests and extracts a `.7z`, and extracts the Far Manager `.7z` from [tests/archives.json](../../tests/archives.json) with every file at the expected size.

Both downloads are checked to be PE machine `0x14C` (i386) before the test. The `-pwsh-wow64` tag also runs [the -pwsh smoke test](../nanoserver-base-pwsh/smoke-test.ps1).

Run it locally after `..\nanoserver-base\build.cmd 2025`:

```powershell
./images/nanoserver-base-wow64/smoke-test.ps1 -Image nanoserver-base:ltsc2025-wow64
```
