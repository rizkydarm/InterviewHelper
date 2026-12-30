# Orchestration — InterviewNoteHelper

Office: Herdr session `interview-helper` on muse-vps, Muse as
external director. Repo: github.com/rizkydarm/InterviewHelper
(public, code only — never personal notes or secrets).

## Team

| Role | Agent | Model | Owns |
|---|---|---|---|
| Director / Integrator / Verifier | Muse | — | Herdr, registry, merge gate, user reports |
| Leader / Project Manager | Sol | Codex gpt-6.2-sol | Breakdown, sequencing, status, first review |
| Senior Architect | Astra | Codex gpt-6.3-astra (high) | Architecture, hard problems, final review |
| Senior Programmer | Neon | agy gemini-4-neon-high | Core implementation |
| Worker / Programmer | Helium | agy gemini-helium-medium | UI, boilerplate, docs, bulk tasks |
| Tester / QA | DeepSeek | OpenCode deepseek-v4.1-flash-free | Tests, edge cases, independent review |

Quota/RAM rules: Astra+Sol share the Codex Plus quota; Neon+Helium
share the agy quota; DeepSeek free tier may be exhausted on the
shared egress IP (fallback order: free → KiosAPI → Ariaseta →
NaraRouter). Max 2 agents actively running at once on the VPS.

## Workflow per task

1. Sol breaks the phase into tasks with acceptance criteria.
2. Muse creates one Herdr worktree + branch per assigned agent
   (`feat/<task>-<agent>`), dispatches an English technical spec.
3. Agent implements in its worktree only, writes a short report file,
   never merges, never pushes to main.
4. DeepSeek tests/reviews from a different model family; Astra does
   final review on architecture-touching changes.
5. Muse verifies diff + test evidence, merges, updates the registry
   (`~/workspace/software-dev/catatan/Registri-Pekerjaan.md`), and
   reports to the user in Bahasa Indonesia.
6. macOS build verification happens on the user's Mac or macOS CI
   (GitHub Actions). Linux results never substitute for it.

## Phases (proposed, pending user confirmation)

- Phase 0: Architecture + skeleton. Swift package layout, pure-Swift
  notes model + Markdown/JSON import, keyword matching engine with
  unit tests (Linux-verifiable), AppKit menu-bar app + floating
  non-activating overlay panel skeleton (Mac-verified).
- Phase 1: Live transcript (on-device Speech, Japanese), question
  detection, auto-show matched note, hotkeys.
- Phase 2: Notion import/sync, settings UI, signing/notarization,
  distribution build.
