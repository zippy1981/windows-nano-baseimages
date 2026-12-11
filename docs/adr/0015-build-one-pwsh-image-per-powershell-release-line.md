# 0015. Build one PowerShell image per PowerShell release line

- Status: Proposed
- Date: 2026-12-11
- Deciders: zippy1981
- Related: [ADR 0008](0008-images-build-on-self-hosted-runners-and-publish-from-main.md), [images/nanoserver-base-pwsh](../../images/nanoserver-base-pwsh/Dockerfile), [PowerShell/PowerShell#28635](https://github.com/PowerShell/PowerShell/issues/28635)

## Context

`watch-tool-versions.yml` bumped the one PowerShell pin to whichever release was published last. That brought in 7.7.0 and then 7.7.1, which can't start when `PSModulePath` is already set and the Documents folder is empty, as it is on Nano Server ([PowerShell/PowerShell#28635](https://github.com/PowerShell/PowerShell/issues/28635)). Tested on the published 7.7.1 images, it fails on ltsc2019 and ltsc2022, and works on ltsc2025. Every `pwsh` started from another `pwsh` fails. That includes each `shell: pwsh` step on windows-nano-demos' self-hosted runner image, whose entrypoint is a PowerShell script. 7.6.x doesn't have the bug. The smoke test runs `pwsh` only at the top level, so it passed.

PowerShell maintains two release lines at once: the newest stable release, and an LTS release. PowerShell ships patches for both on the same day. Their `tools/metadata.json` names the current one of each (`StableReleaseTag`, `LTSReleaseTag`). Downstream images had no way to stay on the LTS line, or on one release, while still getting new Nano Server bases.

## Decision

- **Two pins, one per release line,** in `images/nanoserver-base-pwsh/Dockerfile`. `POWERSHELL_VERSION` and `POWERSHELL_SHA256` hold the stable line, and `POWERSHELL_LTS_VERSION` and `POWERSHELL_LTS_SHA256` hold the LTS line. `--build-arg POWERSHELL_CHANNEL=stable|lts` picks one. The default is `stable`.
- **The watcher bumps each line from PowerShell's `metadata.json`,** as two tools, `powershell` and `powershell-lts`, each with its own pull request. It no longer uses "newest release by date".
- **CI builds and smoke-tests both** for every Windows version. It publishes:

| Tag | Moves | Image |
| --- | --- | --- |
| `ltsc<ver>-pwsh` | Yes | The newest stable PowerShell (unchanged) |
| `ltsc<ver>-pwshlts` | Yes | The newest LTS PowerShell |
| `ltsc<ver>-pwshlts-<os-build>-<sha7>` | No | The newest LTS PowerShell |
| `ltsc<ver>-pwsh<pwsh-ver>` | Yes, on a rebuild of the same version | That PowerShell version, from either line |

- **When both lines are on the same release,** `ltsc<ver>-pwsh<pwsh-ver>` points at the stable image.
- **The WoW64 variant stays on the stable line.** No one has asked for an LTS WoW64 image.

## Consequences

- Each Windows version builds one more image. The PowerShell layer is about 270 MB, and the base layers are shared.
- Downstream images that need a working nested `pwsh` today, such as windows-nano-demos' runner, can use `ltsc<ver>-pwshlts`. They stay on it until #28635 is fixed in a stable release.
- When PowerShell makes a new LTS (an even minor version), `ltsc<ver>-pwshlts` moves to it through an ordinary bump pull request.
- The scan (ADR 0014) covers the `-pwshlts` tags too.

## Alternatives considered

- **Pin back to 7.6.x and stop following stable:** fixes the crash, but leaves no image for people who want the newest PowerShell.
- **Keep one pin, and add a nested-`pwsh` smoke test:** that would have caught #28635. But on 7.7.x it would block every publish of the PowerShell images until upstream fixes it. A separate test like that is still worth adding.
- **Build every PowerShell release:** too many images for little benefit. The `ltsc<ver>-pwsh<pwsh-ver>` tags already keep each published version pullable.
