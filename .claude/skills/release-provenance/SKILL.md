---
name: release-provenance
description: Verify where every shipped binary, source archive and toolchain comes from before a release - pinned versions and SHA-256 hashes, upstream checksums, licences and source offers, the CycloneDX SBOM, the vulnerability scan with its fail threshold, and the release assets a user downloads. Use before cutting or changing a vX.Y.Z or static-X.Y.Z release, when pinning or bumping a download, when writing an SBOM or scan step, or when asked whether a release is trustworthy.
---

# Release provenance

A release is only as good as its pins. Every download is pinned by version and SHA-256, the hash is checked in the build, and each published release says what went into it. Work from the pins outward: source, toolchain, binaries, SBOM, scan, then the published assets.

## 1. Pins

- Pin every download by **version and SHA-256**, in one `ENV` block per tool. Check the hash in the build. Never use `latest`.
- **Prefer upstream's published checksums.** Compute the hash yourself only when upstream publishes none, and say so in the pin's comment.
- Images check downloads with `images/nanoserver-base/Save-VerifiedFile.ps1`. It fails unless the SHA-256 matches. `scripts/build-libarchive.sh` verifies the libarchive source the same way, before it builds.
- A hash in a Dockerfile `ENV` is an input to the build. Changing it changes the image, so change it with the version, in one commit.

## 2. Toolchain

- MXE is pinned by commit in `mxe/Dockerfile` and bumped by `scripts/Update-ToolPin.ps1` with a 7-day cooldown. Record the commit in the release notes (see `mxe-cross-build`).
- `mxe/record-mxe-info.sh` writes the linked packages and their versions into the image, and copies each package's licence files. Check that a new package appears there before you ship it.

## 3. Licences

- Every image and every zip carries the licence files of what it ships.
- Copyleft code ships its source, or the release tarball, inside the artifact. The LGPL `libiconv` source tarball is copied into `/opt/mxe/sources/`. The image's Dockerfile header must say so.
- A licence file missing from a zip is a failed release, not a warning.

## 4. SBOM

- `scripts/New-LibarchiveSbom.ps1` writes the CycloneDX SBOM for a libarchive build from its manifest. Every linked dependency needs a CPE mapping, or it belongs in the `$buildOnly` list with a reason. The script throws on an unmapped package, which is the safe failure.
- Tools that are built but not linked into the binaries are build-only. The GCC runtime and mingw-w64 are listed without a CPE, and the script's comment says why.

## 5. Scan

- `scripts/scan-sbom.sh` runs Grype over an SBOM and writes SARIF. Its `--fail-on <severity>` fails only on a vulnerability that **has a fixed version** at that severity or worse. Without `--fail-on` it only reports.
- A vulnerability with no fix is reported, not failed. Say so in the release notes, and watch for the upstream fix. Don't pin an older version to make a finding go away.
- ADR 0014 covers what is scanned: the source, the binaries and the images.

## 6. Published assets

- `vX.Y.Z` is the full package. `static-X.Y.Z` is the static tools only, and the images download it. Each release's assets are the zip and its `.cdx.json` SBOM.
- Verify a published asset by downloading it with `gh release download` and comparing its SHA-256 with the pin the images use.
- **Never rebuild a published release silently.** A rebuild replaces its assets and changes its pin. It needs an explicit decision, recorded in an ADR or the issue. An upstream fix alone is not a reason to rebuild.

## 7. Review checklist

Before a release, confirm: every pin has a version and a hash; every hash checks in the build; licences and source ship in each artifact; the SBOM has no unmapped package; the scan passes at its threshold; the assets match the pins; and the release notes name the MXE commit and any finding left open.
