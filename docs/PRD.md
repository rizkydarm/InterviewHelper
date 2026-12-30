# PRD — InterviewNoteHelper

Companion to REQUIREMENTS.md (user decisions, Bahasa Indonesia).
This PRD is the technical product spec for the agent team.
Orchestration and roles: ORCHESTRATION.md. Agent rules: ../AGENTS.md.

## Product summary

Native macOS overlay for Japanese job interviews (mensetsu) over
Zoom. System audio → local Japanese speech-to-text → question
detection → agy (Helium Medium) selects the matching note ID from
the user's own Q&A list → overlay shows keywords + sentence
starters (display B). The app never generates answers; it only
retrieves the user's own notes. Local keyword search + manual
hotkey search are mandatory fallbacks. Target machine: MacBook
M1, 8 GB RAM, alongside Zoom. No local LLM, no Electron.

User's ranked difficulties drive priorities: A (can't catch fast
speech → readable transcript line), C/D (forgotten answer/wording
→ keyword + sentence starters), E (follow-up questions → top-3
candidates), F (nerves → calm UI, no alarms).

## Core user flow (Interview Mode)

1. User imports one Markdown file containing all Q&A notes.
   App parses it into notes with stable IDs, stores locally (SQLite).
2. User starts Interview Mode; overlay panel appears (always on
   top, non-activating, small font, draggable, hide/show hotkey).
3. App captures system audio only (ScreenCaptureKit), transcribes
   Japanese locally (Apple Speech; verify on-device support).
4. On detected question end, app sends transcript segment + note
   question list (IDs + questions only, never answers) to agy
   Helium Medium; agy returns matched ID + up to 2 alternatives
   + confidence, structured output.
5. Overlay renders display B for the matched note: title, small
   transcript line, numbered keyword + sentence-starter points.
   Hotkey expands to full answer (display C); hotkey opens manual
   search; number keys switch to alternative candidates.
6. If agy times out (>3 s), errors, or is offline: local keyword/
   fuzzy search results are shown instead, marked subtly as local.

## Markdown note format (proposed, pending user example)

One file, one note per `##` heading:

    ## 日本で働きたい理由
    Q: なぜ日本で働きたいですか？
    Keywords: 技術力, 成長環境, 長期的なキャリア
    - 日本の高い技術力に魅力を感じ…
    - エンジニアとして成長したい…
    ---
    Full answer text…

Parser must be tolerant: missing Keywords/Q lines degrade to
heading + body; malformed sections are reported, never silently
dropped. Fictional sample file ships in repo; real notes never do.

## Architecture

- `NoteCore` (pure Swift package, Linux-testable): models, Markdown
  parser, keyword/fuzzy matcher, matching prompt builder, response
  parser. Unit tests run on the VPS.
- `InterviewHelperApp` (macOS only, thin shell): SwiftUI + AppKit
  NSPanel overlay, menu-bar item, hotkeys, ScreenCaptureKit audio,
  Apple Speech, SQLite store, agy process/ACP client.
- agy integration: official CLI runtime only (`agy -p` headless or
  `agy acp` persistent session; benchmark decides). No OAuth token
  extraction, no raw inference proxying. Structured JSON output:
  `{matched_id, alternatives[], confidence}`.
- Privacy boundary: answers, full notes, and audio never leave the
  Mac. Only transcript segment + question list go to agy.

## Phases

- Phase 0 — Benchmark + skeleton. agy latency benchmark (headless
  vs ACP, Helium Medium, realistic question list size; p50/p95,
  quota cost per call); NoteCore package with parser + keyword
  matcher + tests; overlay panel skeleton; fictional sample notes.
  Gate: if agy p95 > 3 s, report to user and revisit full-agy
  decision before Phase 1.
- Phase 1 — Live Interview Mode. System-audio capture, Japanese
  STT, question-end detection, agy matching, display B/C, hotkeys,
  manual search, offline fallback. Verified on user's Mac.
- Phase 1.5 (undecided) — AI-generated question variations +
  keywords at import time, user-reviewed, stored locally.
- Phase 2 — Practice Mode (simulated interview, follow-up
  questions, answer review), settings UI, signing/notarization,
  distribution build if user wants it.

## Success metrics

- Latency question-end → overlay: p50 ≤1 s, p95 ≤3 s (Phase 0 gate).
- Match accuracy ≥90% top-1 on a held-out variation test set;
  correct note in top-3 ≥98%.
- Overlay glanceable: user can identify the note and first point
  within ~2 s without losing the interviewer's next sentence
  (user-tested, not assumed).
- Offline: transcript + keyword fallback + manual search work with
  network disabled.
- Resource use on M1 8 GB alongside Zoom: no swap pressure from
  the app; idle CPU negligible.

## Open items

macOS version and agy CLI presence/login on the user's Mac; real
Markdown example from user; mensetsu deadline; Apple Developer
Program status; Phase 1.5 go/no-go.
