# InterviewNoteHelper — Agent Instructions

Native macOS app: a floating overlay that shows the user's own
pre-written interview Q&A notes (small font, always on top, over Zoom),
with live transcript question detection in a later phase. It is a
memory aid for the user's own memorised notes. It must never generate
answers for the user during an interview. Locked decision
(REQUIREMENTS.md): primary matching is full agy (Helium Medium)
selecting a note ID from the question list; local keyword search and
manual hotkey search are mandatory fallbacks. Answers, full notes,
and audio never leave the Mac.

## Hard constraints

- Development office is a Linux VPS (Herdr panes + git worktrees).
  macOS builds, simulator, signing, and notarization happen only on
  the user's Mac or macOS CI. Never claim a macOS build passed from
  Linux; report exactly what was verified and where.
- The GitHub repo is public. Personal notes, Q&A content, credentials,
  and signing material must never enter this repo. Sample notes in
  repo must be fictional.
- One agent per worktree/branch. No agent merges its own work.
  Muse (director) verifies diff + tests before merge.
- Prompts between agents are English, purely technical. User reports
  are Bahasa Indonesia (handled by Muse, not by worker agents).
- Keep modules small and testable on Linux where possible: matching
  logic, note parsing, and data models as pure Swift packages with
  unit tests; AppKit/SwiftUI shell kept thin.

## Roles

- Sol (Codex gpt-6.2-sol): Leader / Project Manager. Task breakdown,
  sequencing, status, integration checklist, first-pass review.
- Astra (Codex gpt-6.3-astra, high): Senior Architect. Architecture
  decisions, hard problems, final code review. Used sparingly.
- Neon (agy gemini-4-neon-high): Senior Programmer. Core
  implementation: overlay panel, matching engine, speech pipeline.
- Helium (agy gemini-helium-medium): Worker/Programmer. UI
  components, boilerplate, docs, mechanical/bulk tasks.
- DeepSeek (OpenCode opencode/deepseek-v4.1-flash-free): Tester/QA.
  Test plans, unit tests, edge cases, independent review.
- Muse: Director/Integrator/Verifier. Herdr operation, registry,
  merge gate, user reporting. Max 2 agents running concurrently
  (VPS RAM); Astra+Sol share Codex quota, Neon+Helium share agy quota.

Full orchestration rules: docs/ORCHESTRATION.md.
