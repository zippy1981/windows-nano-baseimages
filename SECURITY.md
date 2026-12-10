# Security policy

## Reporting a vulnerability

Please report security problems privately, through GitHub's
[private vulnerability reporting](https://github.com/zippy1981/windows-nano-baseimages/security/advisories/new),
not in a public issue. That covers this repo's build scripts and workflows, the libarchive builds in its
releases, and the `zippy1981/nanoserver-base` images on Docker Hub.

A vulnerability in a tool the images ship unchanged (jq, yq, Microsoft Edit, PowerShell, or Windows itself)
belongs with that project. Tell us too if the images need a new version.

## What is supported

Only the latest release of each kind (`vX.Y.Z` and `static-X.Y.Z`), and the current `ltsc2019`, `ltsc2022`
and `ltsc2025` tags (with and without `-pwsh`) and `ltsc2025-wow64` and `ltsc2025-pwsh-wow64`, get fixes.
Older tags aren't rebuilt. Release packages built since [ADR 0014](docs/adr/0014-scan-source-binaries-and-images.md)
carry signed build provenance: check a download with `gh attestation verify <zip> --repo zippy1981/windows-nano-baseimages`.

## How this repo is scanned

[ADR 0014](docs/adr/0014-scan-source-binaries-and-images.md) describes the scans and what each one blocks.
In short:

- The source: CodeQL and zizmor audit the workflows, gitleaks searches the history for secrets, and
  OpenSSF Scorecard rates the repo's practices.
- The binaries: every libarchive build checks each executable and DLL for ASLR and DEP, and scans an SBOM
  of each package for known vulnerabilities before anything is released. The SBOMs are published with the
  releases. The tools the images download (jq, yq, Microsoft Edit, PowerShell and the libarchive release)
  are checked the same way, weekly and whenever a pin changes.
- The images: every published tag is scanned from Docker Hub after each publish and weekly. A fixable
  high-severity vulnerability in what this repo adds fails the scan. Findings in Windows' own files, which
  only a newer Nano Server base fixes, are listed in the run's summary, and the scan warns when an image's
  base is behind Microsoft's current one. In the `ltsc2025-wow64` and `ltsc2025-pwsh-wow64` tags, the files
  of the WoW64 Feature on Demand are Windows' own too.

Results are in the repo's code scanning alerts.
