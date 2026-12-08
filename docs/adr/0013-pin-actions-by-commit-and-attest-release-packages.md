# 0013. Pin third-party actions by commit SHA and attest release packages

- Status: Accepted
- Date: 2026-12-08
- Deciders: zippy1981
- Related: `docs/security/audit-2026-12.md`, `.github/workflows/build-libarchive.yml`, `.github/workflows/nanoserver-base.yml`, `.github/dependabot.yml`

## Context

The repo is public. Its workflows reference actions by tag (`actions/checkout@v7`), and the release job publishes packages that people download and run. In March 2026 attackers force-pushed malicious code onto the mutable version tags of `aquasecurity/trivy-action`, so anyone whose workflow used a tag ran the attacker's code with that workflow's secrets. A tag names whatever commit its owner last pointed it at.

The self-hosted Windows runners sit on the host's Docker engine. Their workflow must never run code from a fork, and it must not leave a token behind on a machine that outlives the job.

## Decision

We will:

- Reference every action by its full commit SHA, with the release it came from in a trailing comment (`uses: actions/checkout@<sha> # v7`). Dependabot keeps the SHAs current through its weekly pull requests, which pass the same checks.
- Set `persist-credentials: false` on every checkout that doesn't push, and on every checkout that runs on a self-hosted runner.
- Keep self-hosted jobs off pull requests from forks and off Dependabot's pull requests.
- Attach signed build provenance (`actions/attest-build-provenance`) to each package that a release publishes, so `gh attestation verify` ties a download to the workflow run and commit that built it.
- Pin tools that a workflow installs with a lock file that has integrity hashes, not with a bare `npm install -g`.

## Consequences

- An action update is a reviewed pull request that changes one SHA, not a silent change under a tag.
- Dependabot's weekly update for actions has to keep working, and each bump must still pass the required checks.
- Releases carry provenance, but a package published before this decision has none. Immutable releases (a repository setting, not a workflow) would stop a published asset from being replaced; enabling it is the owner's decision.
- `watch-tool-versions.yml` keeps its checkout credentials, because it pushes a branch. Its job runs only this repo's scripts on a discarded GitHub-hosted runner. That exception is recorded in its workflow with a zizmor suppression.

## Alternatives considered

- Keep tags and rely on Dependabot alone: a tag can still be moved between Dependabot's runs, so this leaves the March 2026 window open.
- Pin by tag plus a digest check in every job: the workflow would still run the moved code before the check.
- Keep the runners' tokens and rely on the runner being wiped: the runners are persistent, so they aren't wiped between jobs.
