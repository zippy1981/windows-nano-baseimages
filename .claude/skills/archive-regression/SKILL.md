---
name: archive-regression
description: Test archive formats and compression methods the Windows tar and libarchive builds must handle - zip with Deflate64, 7z, streamed versus seekable input, and zips read from a pipe - through the cases in tests/archives.json and the nanoserver-base smoke test. Use when adding or changing an archive case, touching libarchive's zip or pipe handling, changing the smoke test, or when an archive extraction works on one Windows version but not another.
---

# Archive regression

Archive extraction is where this repo's tools have failed before: Deflate64 zips that the Windows `tar.exe` reads as zero bytes, and zips read from a pipe that lose their first 64 KB. The regression cases are the record of what works and what must keep working.

## 1. The cases

- `tests/archives.json` lists every archive the smoke test extracts. Each entry has a `url`, a `sha256`, a `pipe` flag and the executables that must come out.
- `kind: "fixes"` rows are archives the Windows `tar.exe` got wrong, recorded in windows-nano-demos. `kind: "regression"` rows already worked and must keep working. Keep both kinds.
- **Zips are checked entry by entry** against their central directory: path, size and SHA-256. **7z is checked** against `tests/expected/<file>.json`, because .NET can't read 7z.
- `pipe: true` means the smoke test streams the file from a `file:///` URL into tar through a real pipe. Keep pipe cases in the manifest. A zip read from a pipe is what broke before (issue 8, now fixed by `patches/libarchive/0002`).

## 2. Expected failures

- The smoke test has two markers: `expectedFailure` on an archive, and `pipeExpectedFailure` for piped zips. A marked case that starts passing **fails the check** on purpose, so the marker is removed in the same change as the fix.
- Don't add a marker to get a green check. Add one only for a case that fails for a known reason, with the issue number in the entry's note.
- When a fix lands, remove the marker in the same PR, and run the smoke test on all three versions.

## 3. Compression coverage

- **Deflate64 (zip method 9)** is read by libarchive through `patches/libarchive/0001-zip-read-deflate64-with-inflatelib.patch`, and by .NET through `System.IO.Compression`. Some release zips use it, so a new case must say which method it uses.
- **Windows PowerShell 5.1's `Expand-Archive`** can't read Deflate64, and `tar.exe` writes zero bytes silently. Unpack such zips with 7-Zip, and check that every `.exe` starts with `MZ`.
- Never pipe a zip into tar (CLAUDE.md). The `pipe: true` cases test libarchive's own pipe path in the smoke test; they don't make piping a zip safe in a build script.

## 4. Streamed versus seekable

- A seekable file lets libarchive read the central directory first. A pipe is streamed, so libarchive must read local headers in order. Patch 0002 (`windows-do-not-seek-pipes`) stops libarchive seeking on pipes. Any change to read paths must keep both modes passing.
- Test both: a file case with `pipe: false` and the same archive with `pipe: true`.

## 5. Run it

- The smoke test is `images/nanoserver-base/smoke-test.ps1`. `scripts/Test-LibarchivePackage.ps1` checks the libarchive package. Run both on 2019, 2022 and 2025. A case that passes on 2025 but fails on 2019 is a failure.
- Read the failing output before you change a case. A changed expected output is a regression, not a fixture update.

## Do not

- Do not remove a `regression` row to make a check pass.
- Do not change a `sha256` to match a download. A mismatch means the archive changed, so find out why first.
