# Sunset the local host-capabilities skill

## Goal

This repo stops carrying its own copy of the `host-capabilities` skill and its two probe scripts. It installs the published [`host-container-capabilities`](https://github.com/kothar-hq/host-container-capabilities) skill instead, pinned in `skills-lock.json`, and keeps only what is specific to this repo: the routing table, the labels and the cleanup script.

## Context

- The local skill is `.claude/skills/host-capabilities/SKILL.md`, with `scripts/Get-HostCapabilities.ps1` and `scripts/host-capabilities.sh` ([ADR 0010](../docs/adr/0010-route-container-work-by-probed-host-capabilities.md)).
- `kothar-hq/host-container-capabilities` 0.9.0 is that skill made project-neutral. It's installable from GitHub with the skills CLI, and from npm. 1.0 will follow shortly.
- What changed in the published skill:
  - The probe scripts are inside the skill (`<skill>/scripts/`), not in this repo's `scripts/`.
  - The cache and overrides files are `.claude/host-container-capabilities.<platform>.local.json` and `.claude/host-container-capabilities.overrides.local.json`. `.gitignore` already covers them (`.claude/*.local.json`).
  - The labels come from overrides. The defaults are `io.github.kothar-hq.created-by=agent` and `io.github.kothar-hq.session`, not this repo's `com.zippy1981.created-by=claude-code` and `com.zippy1981.session`.
  - The runner container count needs `runnerContainerPattern` (`DEARING-HP-Z-*` here). Without it `windowsEngine.runnerContainers` is `null`.
  - The suggested container name prefix is `agent-<task>-<tag>`, not `claude-<task>-<tag>`.
  - The routing table is generic. This repo's table (Nano Server images, `build-libarchive.sh`, MXE, the linters) isn't in it.
- These files mention the local skill or its scripts: `CLAUDE.md`, `.claude/agents/README.md`, `.claude/agents/windows-host-doctor.md`, `.claude/skills/safe-docker-cleanup/SKILL.md`, `docs/adr/0010-…md`, `docs/adr/README.md`, `scripts/Remove-DockerArtifacts.ps1` and `.gitignore`.
- This repo has no `skills-lock.json` yet. windows-nano-demos has one, written by `npx skills add`.

## Decisions

- **Install from GitHub with the skills CLI**, not from npm: `npx skills add kothar-hq/host-container-capabilities` writes `skills-lock.json` with the source and a content hash, and this repo has no `package.json` to hold an npm dependency.
- **Keep this repo's labels and name prefix.** `Remove-DockerArtifacts.ps1` and the `safe-docker-cleanup` skill key on `com.zippy1981.*` and `claude-`. The published skill reads the labels from the overrides file, which is per host and gitignored, so the labels can't be committed today. This is blocked on a committed, project-level config in the published skill ([kothar-hq/host-container-capabilities#8](https://github.com/kothar-hq/host-container-capabilities/issues/8), in its 1.0 milestone).
- **The routing table moves to `CLAUDE.md`.** The published skill says to follow the project's own table when there is one.
- **Wait for 1.0 before deleting the local skill.** 0.9 is installed alongside it first, to compare the two reports on this host.
- An ADR records the change and supersedes the parts of ADR 0010 that name the local scripts.

## Plan

### Phase 1: Install 0.9 alongside the local skill

- [ ] **planning**: run `npx skills add kothar-hq/host-container-capabilities --agent claude-code --yes` and commit `skills-lock.json` and the installed skill. Accept: `npx skills experimental_install --frozen-lockfile --dry-run` reports nothing to change.
- [ ] **windows-host-doctor**: run both probes on the shared host and compare the reports. Accept: `windowsEngine`, `linuxEngine`, `wsl` and `github` agree, apart from `runnerContainers` and the new `policy` label fields.
- [ ] **windows-host-doctor**: the same comparison inside the WSL distro, with the sh probes. Accept: the reports agree.

### Phase 2: Move what is specific to this repo

- [ ] **planning**: wait for the committed project config upstream (labels, name prefix, runner pattern: [#8](https://github.com/kothar-hq/host-container-capabilities/issues/8)), then commit this repo's values. Accept: the config is committed here, or the owner decides to accept the upstream defaults.
- [ ] **planning**: move the routing table from the local `SKILL.md` to a "Routing container work" section in `CLAUDE.md`. Accept: every row of the table survives, and markdownlint passes.
- [ ] **powershell-author**: `Remove-DockerArtifacts.ps1 -Engine Linux` keeps working with whichever labels were decided. Accept: PSScriptAnalyzer is clean, and a labelled throwaway container on the WSL engine is removed while an unlabelled one is left.
- [ ] **adr**: a new ADR, "Use the published host-container-capabilities skill", which supersedes ADR 0010's probe paragraphs. Accept: `docs/adr/README.md` lists it.

### Phase 3: Remove the local skill (after 1.0)

- [ ] **planning**: `npx skills update host-container-capabilities` to 1.0, and commit the lock. Accept: the lock's hash changes and the install check from phase 1 passes.
- [ ] **planning**: delete `.claude/skills/host-capabilities/`, `scripts/Get-HostCapabilities.ps1` and `scripts/host-capabilities.sh`, and point `CLAUDE.md`, `.claude/agents/README.md`, `windows-host-doctor.md` and the `safe-docker-cleanup` skill at the installed skill. Accept: `git grep -i 'Get-HostCapabilities\|skills/host-capabilities'` finds only ADR 0010 and this plan.
- [ ] **workflow-author**: if `lint-scripts.yml` lints the deleted scripts by name, drop those entries. Accept: actionlint passes and the workflow is green.
- [ ] **markdown-fixer**: markdownlint over the changed docs. Accept: `npx -y markdownlint-cli --dot '**/*.md'` passes.
- [ ] **planning**: delete the stale `.claude/host-capabilities.*.local.json` files on each host (they're gitignored, so this is per host). Accept: only `host-container-capabilities.*` files remain.

## Risks

- **The labels diverge:** if a session uses the upstream default labels, `Remove-DockerArtifacts.ps1` won't remove what it created. Mitigation: phase 2 settles the labels before the local skill is removed. Until then the overrides file on the shared host sets `createdByLabel`, `sessionLabelKey` and `runnerContainerPattern` to this repo's values.
- **A skill installed from another repo is third-party content:** its text steers the agent. Mitigation: `skills-lock.json` pins a content hash, the repo is owned by the same person, and updates are explicit commits that are reviewed.
- **The installed skill and the local one both trigger:** in phases 1 and 2 two skills have nearly the same description. Mitigation: the local skill stays the documented one in `CLAUDE.md` until phase 3. Keep phases 1 to 3 short.
- **The skills CLI's lock commands are experimental** (`experimental_install`). Mitigation: the installed skill is committed, so a session doesn't need the CLI to use it.
