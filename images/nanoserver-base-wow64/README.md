# nanoserver-base-wow64

[nanoserver-base](../nanoserver-base/README.md) with WoW64, so 32-bit (x86) console programs run on Nano Server. ltsc2025 only ([ADR 0013](../../docs/adr/0013-wow64-variants-for-ltsc2025-only.md)).

| Tag | Built on |
| --- | --- |
| `zippy1981/nanoserver-base:ltsc2025-wow64` | `ltsc2025` |
| `zippy1981/nanoserver-base:ltsc2025-pwsh-wow64` | `ltsc2025-pwsh` |

```dockerfile
FROM zippy1981/nanoserver-base:ltsc2025-wow64
RUN curl -fsSL -o C:\tools\bin\7zr.exe https://github.com/ip7z/7zip/releases/download/26.06/7zr.exe
```

## Why

Nano Server ships no WoW64, so every 32-bit program fails to start with `0xC0000135`, even ones that need nothing but kernel32 and msvcrt. Some tools only ship 32-bit builds, such as 7-Zip's `7zr.exe`.

## What's added

The [Dockerfile](Dockerfile) takes these from a Server Core ltsc2025 stage, never from the host:

- The 64-bit WoW64 DLLs, in `C:\Windows\System32`: `wow64.dll`, `wow64base.dll`, `wow64con.dll`, `wow64cpu.dll` and `wow64win.dll`.
- The 32-bit counterparts of the files Nano Server ships, and what they import, in `C:\Windows\SysWOW64`, with their en-US `.mui` resources. [Wow64.psm1](Wow64.psm1) leaves out any file that can't load on Nano Server.
- Three generated 32-bit DLLs that contain nothing but forwarders, because Nano Server differs from Server Core:
  - `kernel32legacy.dll` and `advapi32legacy.dll`: Nano Server's api-set schema sends some kernel32 and advapi32 functions to these DLLs, which have no 32-bit builds. They forward to the 32-bit kernel32 and advapi32.
  - `user32.dll`: the real 32-bit user32 needs win32k, which a Nano Server container doesn't have. Like Nano Server's own 64-bit user32, it forwards the string and resource functions (`CharUpperW`, `LoadStringW` and others) and nothing else.

`C:\tools\licenses\wow64\manifest.json` lists every file, every forwarder, and every file left out with the reason. `NOTICE.txt` next to it says where the files came from.

The layer adds about 94 MB: `ltsc2025-wow64` is 634 MB against 540 MB for `ltsc2025`, and `ltsc2025-pwsh-wow64` is 904 MB against 810 MB.

## What works

- 32-bit console programs that use kernel32, advapi32, msvcrt, ucrtbase, oleaut32, combase, ws2_32, crypt32, bcrypt, winhttp and the other non-GUI system DLLs.
- The 32-bit `C:\Windows\SysWOW64\cmd.exe`, and the 32-bit system tools Nano Server ships 64-bit versions of.
- Process and Hyper-V isolation, as `ContainerUser`.

## Known limitations

- **No windows, GDI, OLE or shell.** There is no 32-bit `gdi32.dll`, `ole32.dll`, `shell32.dll`, `comctl32.dll` or `comdlg32.dll`, and `user32.dll` has only the forwarded functions. A program that imports anything else from user32 fails with `0xC0000139`, and one that needs gdi32 with `0xC0000135`. Nano Server's 64-bit versions of these are stubs too.
- **ltsc2025 only.** ltsc2019 and ltsc2022 haven't been tried.
- **Not supported by Microsoft.** A Server Core update can change the files. The build output lists what was kept and left out, and the smoke test runs real 32-bit programs, so a change shows up in CI.

## Tests

`smoke-test.ps1` runs in CI on the ltsc2025 leg, as `ContainerUser`, against both tags. It checks that:

1. The 32-bit `cmd.exe` runs, reports build 26100, and sees `PROCESSOR_ARCHITECTURE=x86` and `PROCESSOR_ARCHITEW6432=AMD64`.
2. 7-Zip's 32-bit `7zr.exe` 26.06, pinned by SHA-256 and checked to be PE machine `0x14C`, reports its version, creates, tests and extracts a `.7z`, and extracts the Far Manager `.7z` from [tests/archives.json](../../tests/archives.json) with every file at the expected size.
3. The manifest and NOTICE are there, and `user32.dll` forwards `CharUpperW`.

The `-pwsh-wow64` tag also runs [the -pwsh smoke test](../nanoserver-base-pwsh/smoke-test.ps1). [tests/Wow64.Tests.ps1](../../tests/Wow64.Tests.ps1) tests the PE and api-set parsing, and loads a generated forwarder in a real 32-bit process.

Run it locally after `..\nanoserver-base\build.cmd 2025`:

```powershell
./images/nanoserver-base-wow64/smoke-test.ps1 -Image nanoserver-base:ltsc2025-wow64
```
