# Contributing — InterviewNoteHelper

This repo is developed by a multi-agent team directed by Muse
(roles and workflow: docs/ORCHESTRATION.md; requirements:
docs/REQUIREMENTS.md; spec: docs/PRD.md). These rules bind human
and agent contributors equally.

## Branches

- `main` is protected: no force-push, no deletion, CI must be green.
- One agent, one worktree, one branch per task. Branch names:
  `feat/<task>-<agent>`, `fix/<task>-<agent>`, `test/<task>-<agent>`,
  `plan/<task>-<agent>`, `docs/<topic>`.
  Example: `plan/phase-0-sol`.
- Workers never commit to, push, or merge into `main`, and never
  merge their own work. Muse verifies diff + test evidence, merges,
  and pushes. The user may push directly as repo owner.

## Commits

Conventional Commits, English, imperative mood, one logical change
per commit:

- `feat: add keyword matcher to NoteCore`
- `fix: reject duplicate alternative IDs in match response`
- `test: cover malformed Markdown sections`
- `docs: Phase 0 execution plan (Sol)`
- `ci: add Swift Linux test workflow`
- `merge: Phase 0 plan from Sol`

Agent-authored work keeps the agent name in the commit subject or
body so authorship stays auditable in history.

## Project management

- Sol (PM) owns the plan, sequencing, and triage; Muse (Director)
  owns dispatch, verification, merging, and the local registry.
- GitHub Issues are the team board. Planned work is one issue per
  task with an `agent:*` owner label, acceptance criteria,
  dependencies, and a milestone per phase (Phase 0 = milestone 1,
  issues #1-#8). Status: open = backlog, branch created = in
  progress (comment the branch name), merged + CI green = closed.
- Bugs and errors found by anyone become a `bug` issue using the
  template: reproduction steps and evidence are mandatory, personal
  data and secrets are forbidden. Add `blocker` when dependent work
  cannot proceed, `needs-user-decision` when only the user can
  unblock, `mac-verify` when proof must come from the user's Mac.
- Bug-finding ownership: the Tester/QA role (DeepSeek; Helium while
  DeepSeek is unavailable) owns dedicated bug hunting — adversarial
  tests, edge cases, independent review of other agents' work.
  Astra finds architecture/contract defects in final review, Sol
  finds plan/sequencing/evidence defects in triage, and every
  implementer (Neon, Helium) must report defects it notices outside
  its own task instead of silently fixing or ignoring them. Worker
  agents have no GitHub access: they report findings with evidence
  in their task summary, and Muse verifies and files the issue.
  A finding without reproduction evidence is not filed.
- Decisions that change locked requirements are recorded in
  docs/REQUIREMENTS.md, not only in issue comments.

## Pull requests and review

- Internal agent work merges through Muse's verification gate, not
  GitHub PRs, while the team is one human + agents. External
  contributions, if ever accepted, go through PRs with green CI.
- Architecture-touching changes need Astra's review; NoteCore
  changes need DeepSeek's independent tests passing; benchmark or
  privacy-boundary changes need Sol's evidence review.

## CI

GitHub Actions (`.github/workflows/`):

- `ci.yml` — required docs present and Markdown sanity on every
  push/PR; Swift package tests on Linux once `NoteCore/` exists.
- `macos.yml` — macOS build once the app target exists; manual
  dispatch allowed. A green Linux CI never proves a macOS build;
  runtime behavior is verified on the user's Mac.

CI must stay green on `main`. A red `main` blocks new merges until
fixed or reverted.

## Hard rules

- This repo is public. Personal interview notes, real Q&A content,
  transcripts, credentials, tokens, and signing material must never
  be committed — in code, fixtures, docs, issues, or commit
  messages. Sample data is fictional.
- The app never generates interview answers; AI only selects among
  the user's own notes. Answers, full notes, and audio never leave
  the Mac; only a transcript segment + question list may go to agy.
- No local LLM, no Electron. Native Swift/SwiftUI/AppKit, target
  MacBook M1 8 GB, macOS 26.
- Locked decisions in docs/REQUIREMENTS.md change only with the
  user's explicit approval, recorded in that document.
