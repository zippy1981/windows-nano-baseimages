---
name: windows-nano-compatibility
description: Check whether a Windows program or DLL will run on Nano Server and on ltsc2019, ltsc2022 and ltsc2025 - its PE imports, the API entry points it needs, the runtime DLLs it expects, and the mitigations it was linked with. Use before adding a tool to a nanoserver-base image, when a program fails with 0xC0000139 or 0xC0000135, when reviewing a new static build, or before claiming a tool works on a Windows version.
---

# Windows Nano compatibility

Nano Server is the smallest Windows image here. It has no VC++ runtime, no ICU, and no `where.exe` or `whoami.exe`. ltsc2019 is also older than the SDK most tools are built with. So "it runs on my machine" proves nothing for the images. Check the binary against what the image provides, then test it on all three versions.

## 1. Check what the binary imports

- **Static tools may import only Windows system DLLs.** `scripts/build-libarchive.sh` reads every static executable's imports and fails unless each is in `system_dll_re` (kernel32, kernelbase, ntdll, advapi32, bcrypt, crypt32, user32, ws2_32, msvcrt, ucrtbase, shell32, ole32, oleaut32, secur32, xmllite and `api-ms-win-*`). Add a DLL to that list only after confirming Nano Server ships it.
- **Shared builds ship their own DLLs.** Anything a shared build imports that isn't a system DLL must be in the zip next to the executable. The build checks the DLLs it packages.
- **Check the header.** Every executable must be a 64-bit PE (`PE32+ ... x86-64`). A zip entry that starts with something other than `MZ` is a bad extraction, not a valid program.
- **Check the mitigations** with `scripts/Test-PeHardening.ps1`. It reads the PE headers directly, so it runs on Linux as well as Windows.

## 2. Check the runtime DLLs

- **The VC++ runtime is not on Nano Server.** Copy `vcruntime140*.dll` and `msvcp140.dll` from a Server Core stage that ran `vc_redist`, never from the build host. The list is `images/nanoserver-base/redistributables.json` (ADR 0009). To add one, follow the `add-redistributable` skill.
- **`icu.dll` is not on Nano Server either.** A tool that needs it must ship it or avoid it.
- **Tools win over System32 through the machine PATH** (ADR 0006). Check that a shipped DLL is found from the tool's directory, not that it shadows a system one by accident.

## 3. Check the API surface

- **ltsc2019 lacks newer entry points.** A program built against a newer SDK can fail there with `0xC0000139` (entry point not found). Test on ltsc2019 with the same binary you ship. Don't assume a newer build fails the same way on 2022 or 2025, because it may not.
- **`0xC0000135`** means a DLL is missing. Find which one before adding anything.

## 4. Test every version

- Run the tool on **2019, 2022 and 2025**. A pass on one version is not a pass for the set.
- Use `%~$PATH:i` and `%USERNAME%` in cmd, not `where.exe` or `whoami.exe`, which Nano Server lacks.
- Build with `--memory 4g`. Hyper-V isolated builds default to 1 GB, which is too small.
- In a Dockerfile `RUN` step, build strings with single quotes and `+`, because Docker strips double quotes. Never end a line with a path backslash, which reads as a line continuation.

## 5. Report what you checked

Say which versions and which binary you tested, and what the import check found. Don't write "works on Nano Server" for a result you didn't run there.
