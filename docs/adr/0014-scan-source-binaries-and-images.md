# 0014. Scan the source, the binaries and the images

- Status: Proposed
- Date: 2026-12-08
- Deciders: zippy1981
- Related: [0003](0003-libarchive-release-scheme.md), [0008](0008-images-build-on-self-hosted-runners-and-publish-from-main.md), [0012](0012-carry-patches-on-libarchive-releases.md), [0013](0013-wow64-variants-for-ltsc2025-only.md), [SECURITY.md](../../SECURITY.md)

## Context

This repo publishes code other people run: libarchive builds as GitHub releases, and Nano Server images on Docker Hub that bundle bsdtar, jq, yq, Microsoft Edit, PowerShell and the Visual C++ runtime. Its workflows hold a Docker Hub token and a token for windows-nano-demos, and some run on self-hosted runners that share a host with another repo (0008).

Before this decision nothing looked for security problems. A first audit (2026-12-08) found:

- Every action pinned by tag, not by commit, so a moved tag would run new code with the job's token.
- Checkouts that left the token in `.git/config`, one of them on a self-hosted runner whose workspace outlives the job.
- Dependabot's pull requests come from this repo's own branches, so the fork guard on the self-hosted job doesn't stop them. Once Dependabot updates actions, its pull requests would run on the shared host with whatever action version it picked.
- The release packages carried no build provenance, so a download couldn't be traced to the run and commit that built it.
- An unpinned `npm install` in a required check.
- The `v3.8.11` packages ship OpenSSL 4.1.0's `libcrypto.a`, with 18 vulnerabilities fixed in 4.1.1, one of them critical. The static tools the images use don't contain OpenSSL (libarchive uses Windows CNG), but do contain zlib 1.3.2 and libxml2 2.15.4, which have unfixed advisories.
- yq 4.54.3 in the images is built with Go 1.27.3, which has an advisory fixed in 1.27.4.

None of these would have been noticed, because the binaries carry no package metadata and nothing scanned the images.

## Decision

We will scan three things, with tools that run in pinned containers or as SHA-pinned actions, and report everything to GitHub code scanning as SARIF.

1. **The source** (`scan-source.yml`, `codeql.yml`, `scorecard.yml`), on every pull request, on `main` and weekly:
   - zizmor audits the workflows. A finding fails the check.
   - CodeQL's `actions` language analyses the workflows for injection and unsafe triggers.
   - gitleaks searches the whole history for secrets. A finding fails the check. `.gitleaks.toml` allowlists test fixtures, one rule and one path at a time.
   - Dependency review fails a pull request that adds an action with a known vulnerability.
   - OpenSSF Scorecard rates the repo's practices and publishes the score.
2. **The binaries** this repo builds or downloads:
   - Every libarchive build checks each `.exe` and `.dll` for ASLR (with relocations), 64-bit ASLR and DEP (`scripts/Test-PeHardening.ps1`), and fails without them.
   - Every libarchive build writes a CycloneDX SBOM per package from its manifest, with the NVD CPE of each linked library (`scripts/New-LibarchiveSbom.ps1`), and scans it with Grype. The static tools' SBOM lists only the libraries whose code is in the executables. A vulnerability with a fix, of high severity or worse, in the static tools fails the build. In the full packages it's reported, not blocking.
   - The SBOMs are attached to the releases, so anyone can scan what they downloaded.
   - The third-party tools the Dockerfiles pin are downloaded, checked against their pins, catalogued with Syft and scanned with Grype, on pull requests that change a pin and weekly.
3. **The images** (`scan-images.yml`): each published tag is catalogued with Syft straight from Docker Hub, on a hosted Linux runner, and scanned with Grype, weekly and after each publish. Findings in files this repo adds (`C:\tools`, PowerShell and the Visual C++ DLLs) are reported separately from Windows' own files, which only a newer Nano Server base fixes. The `ltsc2025-wow64` and `ltsc2025-pwsh-wow64` tags (0013) are scanned too. The `SysWOW64` and `WinSxS` files their Feature on Demand adds are Windows' own, so their findings are informational like the rest of Windows. The scan also reports how far the image's base is behind the current Nano Server.

Alongside the scans, the workflows are hardened:

- Every action is pinned by commit SHA, with its version in a comment, and every checkout that doesn't push sets `persist-credentials: false`.
- The self-hosted job in `nanoserver-base.yml` skips Dependabot's pull requests (`github.actor != 'dependabot[bot]'`) as well as forks'.
- The `release` job of `build-libarchive.yml` attests its three packages with `actions/attest-build-provenance`, so `gh attestation verify` ties a download to its run and commit. Only that job gets `id-token: write` and `attestations: write`.

The scanners report. Fixes go through the usual pull requests: a tool pin bump, an MXE bump for a linked library, or a rebuild on a newer base.

Amended 2026-12-11, after the PowerShell advisories of December 2026:

- **A finding shown not to apply can be suppressed, narrowly.** The suppression goes in a rule in `.grype.yaml`, which `scripts/scan-sbom.sh --config` passes to Grype. Each rule names one advisory, one package and one file location, and gives the evidence in its `reason` and in a comment. The scan summary lists every suppressed finding with its reason, so suppressions are never silent. A rule is removed as soon as its reason stops being true. The first rules cover the private copies of `System.Text.Json` and `Microsoft.Bcl.Cryptography` 10.0.14 in PowerShell 7.7's bundled PSResourceGet: PowerShell runs on .NET 11 and was shown to load the runtime's own `System.Text.Json` instead.
- **On a pull request, the image scans only report.** They read the tags already published on Docker Hub, not what the pull request builds, so their findings aren't the pull request's to fix. The scheduled scan and the scan after each publish still fail on a fixable high finding. The binary scans check the pinned downloads a pull request changes, so they still fail there.
- **The binary scan covers both PowerShell release lines** (`powershell` and `powershell-lts`, ADR 0015).

## Consequences

- New advisories show up in code scanning within a week, without anyone checking upstream by hand.
- The static tools can't be released with a known, fixable high-severity vulnerability. A new advisory against an MXE library blocks libarchive releases until MXE is bumped, which is the point.
- Grype matches C libraries by CPE, from versions this repo records rather than from the binaries, so a wrong version in the manifest means a wrong result. `New-LibarchiveSbom.ps1` fails on a dependency it has no CPE mapping for, so a new library can't be skipped silently.
- Windows' own files (for example `winsqlite3.dll`) match advisories that Microsoft may already have backported. Those findings are informational.
- Every scanner is pinned by version and digest, and Dependabot proposes updates to the actions after a seven-day cooldown.
- With every action pinned to a commit SHA, the repo setting that requires SHA pinning can be turned on.
- A Dependabot pull request that touches `nanoserver-base.yml` gets no image build or smoke test. The images are built and tested again when it reaches `main`.
- Releases built from now on carry provenance. Packages published before this decision have none.

## Alternatives considered

- **Trivy** for both source and images: its GitHub Actions and images were compromised in March 2026, and it scans little of a Windows image. Grype and Syft cover the same ground here.
- **Scanning the images on the self-hosted runners before publishing**: it needs Windows scanner builds on the shared host, and the runners already run untrusted upstream downloads. Scanning the published tags from a hosted runner keeps the host out of it, at the cost of finding problems after publishing rather than before.
- **Gating images on any vulnerability**: Windows' own files always match something, so the gate would always be red. The gate is on what this repo adds.
