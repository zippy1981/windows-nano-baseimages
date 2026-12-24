---
name: mxe-cross-build
description: Make and use this repo's MXE cross-compile environment reproducibly - the pinned MXE commit and package set in mxe/Dockerfile, the static and shared x86_64-w64-mingw32 targets, the tree- image tag that builds pull, and the checks a new package needs. Use when changing mxe/, adding or removing an MXE package, bumping the MXE pin, dispatching the MXE image on a branch, or when a build fails to pull its MXE image.
---

# MXE cross-build

The MXE image is the Linux environment that builds the Windows binaries. It is built on GitHub-hosted runners and cached in GHCR (ADR 0002). Builds pull it by the tree hash of `mxe/` (ADR 0011), so a rebase or squash merge doesn't invalidate it.

## 1. Know what the image is pinned to

- `mxe/Dockerfile` pins the MXE commit (`ARG MXE_COMMIT=...`) and the package set (`ARG MXE_PACKAGES=...`). Both are build inputs, so a change to either changes the `tree-` hash.
- The MXE pin is bumped by `scripts/Update-ToolPin.ps1`, which picks the newest MXE master commit at least 7 days old. Don't hand-edit it unless you're fixing a bad bump, and say why.
- The image's header says which targets it holds: `x86_64-w64-mingw32.static` and `x86_64-w64-mingw32.shared`. The static target builds the tools the images download.

## 2. Find the image a build will pull

- `scripts/mxe-image-tag.sh` prints the reference. With no argument it prints `ghcr.io/<owner>/mxe-libarchive:tree-<hash of mxe/ at HEAD>`. `--tree <commit>` and `<commit>` select other images.
- `mxe-image.yml` tags each image `sha-<commit>` and `tree-<hash>`, and `latest` only on the default branch.

## 3. Changing mxe/ on a branch

- **Dispatch `mxe-image.yml` on the branch before you build anything from it.** Without that, the build fails with `failed to resolve reference ... tree-<hash>: not found`. The image takes about an hour on a hosted runner, and a dispatch from a branch pushes only the `sha-` and `tree-` tags, never `latest`.
- **Wait for the MXE image, then rerun the failed build job.** A build job that starts before its image exists fails at the pull step, and a rerun is the fix.

## 4. Adding a package

- Add it to `MXE_PACKAGES`, in the image's header comment, and note which build needs it.
- **Check the libarchive SBOM.** `record-mxe-info.sh` writes every linked package into the manifest, and `scripts/New-LibarchiveSbom.ps1` throws on any package it has no CPE for. A package that the build compiles but libarchive doesn't link (a dependency of one tool, for example) goes in the script's `$buildOnly` list, and the comment above that list says why. Test that with a manifest that includes the new package, before the scan job sees it.
- Licences: `record-mxe-info.sh` copies each package's licence files into `/opt/mxe/licenses/<package>/`. Check that the new package appears there.

## 5. Verify

- Run `scripts/mxe-image-tag.sh` and confirm the tag exists in GHCR before you rely on it.
- After a build, the libarchive job's `build` check is the real test: it validates the PE files and their imports (see `windows-nano-compatibility`).
- Lint shell and PowerShell the way the `Lint scripts` workflow does. Use `host-capabilities` first to find where the Linux tools can run.

## Do not

- Do not build MXE on the self-hosted Windows runners. It's Linux-only and built on hosted runners (ADR 0008).
- Do not rebuild `static-X.Y.Z` releases from a changed MXE image without a decision. The release's assets and its pin change with it (see `release-provenance`).
