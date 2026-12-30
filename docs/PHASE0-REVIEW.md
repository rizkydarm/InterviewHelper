# Phase 0 evidence review — P0-07

## Summary

- **Recommendation: enter Phase 1 with conditions.** Decision 4 resolves the failed Linux transport gate. Formal dispatch remains contingent on target-Mac sign-off and Muse's P0-08 verification.
- Reviewed local `main` at `e3a85c8` on the Linux VPS. The contracts, NoteCore, tests, benchmark report, scaffold and panel implementation are present.
- Persistent Helium Medium ACP is the primary matcher. At 3.000 s from detected question end, publish local results if ACP has no validated selection. Discard late results and keep manual hotkey search available.
- The Mac checklist is unfilled. Swift is unavailable on this VPS, and workflow definitions alone provide no run results.

## P0-01 through P0-06

| Task | Evidence and disposition |
| --- | --- |
| P0-01 | [CONTRACTS §§1–6](CONTRACTS.md) freezes grammar and stable IDs, request and response rules, display and native panel ownership, the benchmark protocol and unresolved decisions. Commit `1166a81` records Astra's contract freeze. Separate final architecture sign-off on the integrated changes is unverified in the local record. |
| P0-02 | [SwiftPM manifest](../NoteCore/Package.swift), [Markdown parser](../NoteCore/Sources/NoteCore/MarkdownNoteParser.swift), [keyword ranker](../NoteCore/Sources/NoteCore/KeywordMatcher.swift) and [fictional Japanese fixture](../NoteCore/Fixtures/sample-notes.md) are present. Parser diagnostics and recovery preserve usable sections. The locked grammar keeps missing-Q notes eligible locally through their titles and excludes them from outbound question entries. |
| P0-03 | [Benchmark report](BENCHMARK-P003.md) records Stage 1 for both routes and Stage 2 for ACP, the call ledger and aggregate quota observations. The measured gate failed and the user disposition is recorded in Requirements decision 4. Raw evidence limitations are below. |
| P0-04 | [HeliumContractTests](../NoteCore/Tests/NoteCoreTests/HeliumContractTests.swift) supplies the independent suite (50 test methods) alongside [NeonSmokeTests](../NoteCore/Tests/NoteCoreTests/NeonSmokeTests.swift) (7). Local commits `5cc9d6b` and `15ca527` establish separate test and implementation authorship. Coverage includes parser recovery and stable IDs, Japanese ranking, privacy and malformed response rejection. Helium substituted for unavailable DeepSeek. [Linux CI](../.github/workflows/ci.yml) runs `swift test --package-path NoteCore`. A fresh local run was blocked by the missing Swift executable. |
| P0-05 | The [app entry point](../InterviewHelperApp/Sources/InterviewHelperApp/InterviewNoteHelperApp.swift), [menu actions](../InterviewHelperApp/Sources/InterviewHelperApp/OverlayMenuContent.swift), [overlay view](../InterviewHelperApp/Sources/InterviewHelperApp/OverlayView.swift) and [fixture](../InterviewHelperApp/Sources/InterviewHelperApp/OverlayFixture.swift) provide a menu-bar toggle, adjustable type, display B and an optional fictional Japanese transcript. Commit `fc263e4` records Neon implementing the scaffold assigned to Helium in the [plan](PHASE0-PLAN.md). Build and launch evidence is pending. |
| P0-06 | The [panel](../InterviewHelperApp/Sources/InterviewHelperApp/OverlayPanel.swift) uses a non-activating AppKit panel that cannot become key or main, with status-bar level and full-screen auxiliary behavior. The [controller](../InterviewHelperApp/Sources/InterviewHelperApp/OverlayPanelController.swift) reuses one panel, preserves position and clamps it to the visible screen. [Mac CI](../.github/workflows/macos.yml) defines an unsigned build and logs Xcode version. The [Mac checklist](MAC-VERIFY-P006.md) has blank environment, result and sign-off fields. Zoom stacking, dragging, focus and repeated toggling still require target-Mac evidence. |

## Transport gate and decision

| Route | Notes | Steady p50 | Steady p95 | Max | Over 3 s | Top-1 / top-3 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| Headless | 60 | 9.77 s | 11.22 s | 11.65 s | 30/30 | 19/30, 21/30 |
| ACP | 30 | 2.15 s | 3.42 s | 3.53 s | 2/30 | 26/30, 26/30 |
| ACP | 60 | 2.14 s | 2.83 s | 3.62 s | 1/30 | 19/30, 21/30 |
| ACP | 100 | 2.43 s | 7.77 s | 14.79 s | 6/30 | 19/30, 21/30 |

- **Neither route passed.** For 30 samples, nearest-rank p95 is observation 29 in ascending order. The over-deadline counts corroborate each cell's pass/fail result. Headless was screened out at 60 notes (11.22 s also exceeds 1.20 × ACP's 2.83 s). ACP cleared only 60 notes. All steady responses were valid. ACP first calls took 3.1–3.7 s, with initialization around 0.2 s. Headless first calls took 9.7–9.9 s. The measured misses were latency misses. The report does not isolate their underlying service or context costs. [Report](BENCHMARK-P003.md), [gate protocol](CONTRACTS.md)
- **Budget and reproducibility.** The ledger sums to 139 of 200 attempts (7 exploratory + 68 Stage 1 + 64 Stage 2), leaving 61. Weekly quota fell from 77% to 72%. The report records user approval of the 5%-of-remaining-per-block rule, but raw samples and logs are cited as office registry copies. The tracked report does not show block-by-block forecasts or counters, CLI version, host load or exact idle intervals. The aggregate data supports the verdict. Exact percentile values and block-level quota compliance remain unverified from the checkout. Accuracy used Muse's paraphrase set and requires separate held-out testing in Phase 1. [Report](BENCHMARK-P003.md), [protocol](CONTRACTS.md)
- **Authorization.** [Requirements decision 4](REQUIREMENTS.md) and commit `44876bf` record the 2026-12-30 acceptance of persistent ACP after the misses at 30 and 100 notes. Full-list agy remains primary. [Contracts](CONTRACTS.md) and [Phase 1 plan](PHASE1-PLAN.md) require immediate local fallback on failure or unavailability, local top three at the absolute deadline, and rejection of late or superseded results. The Mac remeasurement and the separate p50 ≤ 1 s / p95 ≤ 3 s question-end-to-overlay targets remain open.

### Stale or incomplete language

| File | Finding |
| --- | --- |
| [REQUIREMENTS.md](REQUIREMENTS.md) | Decision 4 is explicit and current. |
| [PRD.md](PRD.md) | Architecture still says the benchmark decides between headless and ACP. Phase 0 still says to revisit full agy after a miss. Success metrics mislabel question-end-to-overlay p95 as a Phase 0 gate. The live fallback is consistent in intent, though the PRD's “>3 s” shorthand should read “at 3.000 s.” |
| [CONTRACTS.md](CONTRACTS.md) | §3 retains “If selected” and both adapter options for live transport. §5 preserves the valid historical measurement criteria and permits explicit user resolution, but omits the dated disposition and still calls the choice provisional for Mac follow-up. §5 calls for rechecking both routes at all three sizes. |
| [PHASE1-PLAN.md](PHASE1-PLAN.md) | Baseline and P1-06 apply decision 4 correctly. The risk table and acceptance checklist emphasize ACP without explicitly restating the Contracts §5 both-route, three-size Mac protocol. The plan's `1782f6b` snapshot is historical. The dispatch base is the P0-08 integrated SHA. |
| [PHASE0-PLAN.md](PHASE0-PLAN.md), [BENCHMARK-P003.md](BENCHMARK-P003.md) | The plan opening and failed-gate procedure read as pending. The report's options and user-resolution language predate decision 4. Preserve the measured failure in both references and read the pending decision language as historical. |

## Privacy and public repository hygiene

[MatchRequest](../NoteCore/Sources/NoteCore/MatchRequest.swift) contains transcript and question entries. [QuestionEntry](../NoteCore/Sources/NoteCore/QuestionEntry.swift) has only ID and question, with an internal initializer. [Note.questionEntry](../NoteCore/Sources/NoteCore/Note.swift) projects an explicit nonblank question. The [builder](../NoteCore/Sources/NoteCore/MatchPromptBuilder.swift) escapes input as JSON and emits only those payload fields. The Helium and Neon suites assert that local title, keyword, starter and answer sentinels are absent. Helium also checks free-text exclusion, missing-Q exclusion and hostile text escaping. Phase 1 still needs to verify the actual ACP payload and app logs with fictional inputs.

The tracked file inventory and inspected [Markdown fixture](../NoteCore/Fixtures/sample-notes.md), [overlay fixture](../InterviewHelperApp/Sources/InterviewHelperApp/OverlayFixture.swift) and [benchmark report](BENCHMARK-P003.md) show fictional sample content. A filename-only secret-pattern scan of the tracked snapshot found no matches for the checked private-key and token formats, excluding the CI workflow that defines the scan. This was a snapshot review with limited pattern coverage. Muse owns the final public diff and artifact check under [P0-08](PHASE0-PLAN.md).

## Entry conditions and deferrals

1. **Before formal dispatch, verify P0-05/P0-06 on the intended SHA.** Record a successful macOS build and complete the [target-Mac Zoom checklist](MAC-VERIFY-P006.md) on the M1 8 GB Mac. Record the observed macOS build, Swift version and Zoom version. Record Xcode or Command Line Tools version with the build evidence. The exact version is an evidence item and an early P1-01 SDK preflight input, with no separate version gate here.
2. **Before formal dispatch, close [P0-08](PHASE0-PLAN.md).** Muse should verify Linux NoteCore results for the integrated SHA, the architecture review record, Mac evidence, the public diff and decision 4, then record the integrated baseline. Capture the benchmark registry evidence if available and retain any unresolved evidence gaps. Helium's independent review and tests cover P0-04 while DeepSeek is unavailable. Waiting for DeepSeek is deferrable.
3. **Early Phase 1, verify agy access and measure on the target Mac.** Check user-authorized CLI installation/login in P1-01. Missing access blocks live ACP verification and remeasurement. Local implementation, mocked transport checks and packaging can proceed after entry. Use the [Contracts §5](CONTRACTS.md) Mac protocol alongside Zoom, with the separate quota budget. Record cold and steady times, fallback frequency, end-to-end latency and held-out accuracy while enforcing decision 4.
4. **Before Phase 1 import acceptance, validate representative notes.** Use a fictional equivalent or test the real file privately on the Mac. Development can use the locked grammar and fictional fixture now. [Contracts §§1 and 6](CONTRACTS.md), [P1-03](PHASE1-PLAN.md)
