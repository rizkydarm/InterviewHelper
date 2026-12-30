# Phase 1 execution plan — InterviewNoteHelper MVP

## Baseline and authorization

The 2026-12-30 directive authorizes Muse to dispatch and integrate through delivery of a downloadable GitHub Actions artifact, with at most two active agents and no per-task approval within scope. This plan assigns future work. Muse owns GitHub operations, the office registry, integration and user reporting.

Local `main` at `1782f6b` contains the P0-05 SwiftPM menu-bar app, a fixture-driven `OverlayCoordinator`, AppKit panel shell and existing display B types. `NoteCore` already exposes the Markdown parser, keyword ranker, question projection, prompt builder and selection validator. Linux CI exercises NoteCore. The macOS workflow builds on `macos-26` but does not assemble an app bundle. Base implementation branches on the P0-08 integrated head, not the P0-05 snapshot.

1. Neon completes P0-06 and supplies macOS build evidence and the user Mac Zoom smoke check for one reusable, draggable, floating panel with focus preserved.
2. Sol completes P0-07 by checking the Phase 0 diff, Linux and Mac evidence, and benchmark disposition. Decision 4 already resolves the ACP gate failure and requires a 3.000 s local fallback. No renewed transport approval is needed.
3. Muse completes P0-08, verifies and integrates Phase 0, records the integrated SHA and evidence, and dispatches Phase 1. Record access to the M1 macOS 26 Mac and whether agy is installed and authorized. Missing CLI/login blocks real ACP verification, while implementation, mock verification and packaging can proceed.

[REQUIREMENTS](REQUIREMENTS.md) governs locked decisions. [CONTRACTS](CONTRACTS.md) binds the Markdown, matching and display boundaries. The PRD and Phase 0 plan still describe the old transport gate and later settings/signing; apply decision 4 and the current directive for MVP settings and ad-hoc CI packaging. PRD and CONTRACTS specify SQLite and this plan retains it. The locked CONTRACTS grammar supersedes provisional template language for this MVP. Surface exceptions to Muse and obtain a recorded user decision for any change to locked scope.

## Dispatch and gates

Each row is one worktree, branch and issue. Muse dispatches in English with the acceptance criteria and integrated dependency SHA, checks diffs and platform-tagged evidence, and alone integrates other agents' work. Workers return the branch, checks, results, unverified items and reproducible defects. Helium covers QA while DeepSeek is unavailable. Sol reviews benchmark/privacy evidence and Astra reviews architecture changes before those changes enter protected main. Use candidate branches for combined review and CI, preserving each task's ownership. Keep fixtures fictional and all public reports free of notes, transcripts and credentials.

| Task | Owner | Dependencies | Acceptance criteria | Verification venue | Runs |
| --- | --- | --- | --- | --- | ---: |
| P1-01 — Confirm subsystem interfaces and Mac preflight | Astra | P0-08 | Specify audio buffer ownership, import revision and match cancellation interfaces. Confirm SDK availability and probe system audio, ja-JP assets, agy executable discovery and exact ACP exchange using fictional data on target Mac. Record missing capabilities and the Mac latency measurement procedure. | macOS CI for SDK compile probes; user Mac for runtime | 1 |
| P1-02 — Implement persistent ACP transport | Neon | P1-01 | Implement the typed request boundary, persistent CLI lifecycle, protocol handshake, validated text response, cancel and crash recovery. Fake child tests cover split frames, unrelated notifications, invalid output, missing CLI, crashes and stale updates. | Linux CI for portable protocol tests; macOS CI for app build; user Mac for installed CLI | 2 |
| P1-03 — Build local note import and settings | Helium | P1-01 | Import one CONTRACTS UTF-8 file with diagnostics and atomic replacement. Recover the same IDs, notes, transcript preference and text size after relaunch. Preserve previous import on read, parse rejection or write failure. | Linux CI for parser regression; macOS CI for store/build; user Mac for picker and persistence | 1 |
| P1-04 — Capture system audio and detect Japanese question ends | Neon | P1-01 | System-only ScreenCaptureKit audio converts to SpeechAnalyzer format; ja-JP assets and denied permissions have actionable status. Final segments and silence yield deduplicated questions; stopping or stream failure drains/cancels resources. | Linux CI for pure detection logic; macOS CI for SDK build; user Mac with Zoom | 2 |
| P1-05 — Wire display B/C, manual search and hotkeys | Helium | P1-01 | Use live-state interfaces with fictional inputs. Overlay stays non-activating, offers quiet ranked candidates, transcript toggle and text size, and shows locally stored full answers. Explicit manual search works offline and restores focus. Verify chords and collision behavior. | macOS CI for build/UI state checks; user Mac over Zoom | 1 |
| P1-06 — Integrate live match coordinator and offline fallback | Neon | P1-02–P1-05 | Bind real services to the app and replace fixture startup. Every eligible detected question tries ACP with all valid Q entries. Immediate failure or absolute 3.000 s deadline publishes local top three once. Supersession, manual override, stop and reimport cannot be overwritten by stale results. | Linux CI for deterministic clock/privacy tests; macOS CI build; user Mac end to end | 2 |
| P1-07 — Package signed release app in Actions | Helium | P1-01; final verification on P1-06 candidate | Existing workflow builds Release for Apple silicon, bundles, verifies ad-hoc signature, archives and uploads. Validate pristine unzip and report artifact name, URL, SHA and expiry. | macOS CI; user Mac for first launch | 1 |
| P1-08 — Run independent MVP QA | Helium | P1-06, P1-07 | Adversarially exercise Neon's live pipeline, including denied permission, offline/missing CLI, corrupt response, timeout and fast successive questions. Collect scripted regressions and target Mac evidence for the checklist. Muse independently verifies Helium-owned UI, store and packaging. | Linux CI, macOS CI and user Mac | 1 |
| P1-09 — Review readiness, metrics and privacy | Sol | P1-08 | Inspect the execution trace, recompute latency/accuracy metrics and verify failure, privacy and packaging evidence against scope. Record blockers with reproduction and assign fixes. | Linux CI evidence, macOS CI evidence and user Mac measurements | 1 |
| P1-10 — Approve architecture and lifecycle on candidate | Astra | P1-06, P1-07; close findings against QA fixes | Verify session and stream teardown, revision isolation, outbound allowlist, deadline and native focus behavior. Review fixes before main integration. | Linux CI and macOS CI evidence; user Mac runtime evidence | 1 |
| P1-11 — Integrate, verify artifact and hand off | Muse | P1-08–P1-10 and fixes | Integrate the verified candidate, ensure protected main CI is green, obtain and check downloadable artifact from the intended main SHA, record Mac acceptance and post artifact instructions to user. | Linux CI, macOS CI, user Mac | 1 |

Baseline **14 runs**, excluding Phase 0, Mac scheduling, fixes and infrastructure reruns. Actual integration and CI waits do not consume an active worker slot. Schedule P1-01 first. Then run P1-02, P1-03, P1-04 and P1-05 in order to avoid Neon/Helium quota contention. P1-07 preparation can run after P1-05 and its CI job can run during P1-06; reserve the final packaging check for the integrated candidate. Dispatch P1-08 and P1-10 as the worker parallel pair once the live candidate exists. Then run P1-09, close findings, and run P1-11. Muse may pair non-conflicting verification and registry work with a worker within the same two-agent cap. Keep Astra and Sol separate on their shared quota and Neon and Helium separate on theirs. A fix goes to the owning agent branch, with affected checks rerun and Muse verifying before integration.

## Implementation notes

### ACP client

Use a single actor-owned `Process` for `agy acp` and one initialized session per healthy process, started asynchronously when Interview Mode starts. Resolve an executable on the Mac using an optional locally selected absolute path, inherited PATH and known installer locations such as `/opt/homebrew/bin` and `/usr/local/bin`. Validate the file is executable, use direct argument passing and a dedicated empty working directory, and preserve the user's normal CLI login environment. Never scrape tokens or auto-install/login. Surface missing binary, logged-out CLI, offline state and quota failures as quiet status with local/manual paths usable. Probe handshake on the actual installed version.

Frame newline-delimited JSON-RPC over stdin/stdout and drain stderr separately. Negotiate `initialize`, create `session/new` with the empty cwd and no MCP servers, then `session/set_model` with `gemini-helium-medium`. Require successful model selection. Send one `session/prompt` at a time with CONTRACTS prompt v1 as a text content block. Buffer partial reads through complete frames. Correlate RPC IDs and session/process generations, append only assistant message text chunks from `session/update` in order, and wait for the matching successful terminal prompt response before passing the assembled text to `MatchResponseParser`. Bound frame and accumulated text sizes. Reject tool/permission requests and unexpected protocol state. Use synthetic split frames and response IDs to test framing, with P1-01 confirming the installed CLI's wire shape.

Accept only `MatchRequest` with the current transcript segment and all explicit Q-line entries with their IDs. Keep answers, titles, keywords, files, audio, history fields and diagnostics outside the transport. Display the import disclosure that transcript segments and Q lines go to Google via agy. Do not give the CLI file paths, attachments or access through app-supplied tools. Log timings, synthetic identifiers or categorical errors only.

On timeout or supersession send `session/cancel` without blocking the UI. Quarantine canceled output until the prompt terminates. If the CLI stalls, fails framing or exits, close pipes, terminate/reap the child if needed, and recreate the session with bounded backoff for later questions. Never replay the expired question or wait for a restart before fallback. Stop and quit tear down the process. Mac preflight checks initialization and first-call versus steady behavior with fictional data and authorized CLI access.

### Capture and transcription

Start explicitly from Interview Mode. Use `SCShareableContent` with an appropriate display filter for Zoom playback, exclude this app's audio, and configure `SCStreamConfiguration` for audio capture only in the app's outputs (`capturesAudio = true`, `captureMicrophone = false`, `excludesCurrentProcessAudio = true`; request a supported rate/channel layout, initially 48 kHz stereo). Register only the audio output and avoid screen frames, screen snapshots and microphone input. Confirm the supported configuration on macOS 26 and test against real Zoom playback. Explain the system audio recording grant before prompting. On denial or revocation show the relevant System Settings recovery path and restart guidance where macOS requires it. Manual search remains available.

Check `SpeechTranscriber` support and equivalent locale for `ja-JP`, choose the progressive/volatile transcription configuration, and provision the matching local assets through `AssetInventory`. Show download progress or a recovery state before starting. Asset provisioning can require network access; transcription uses the local analyzer. Check whether Speech privacy authorization applies to the selected APIs on the user Mac and provide the corresponding usage string if required. Never request microphone access.

On a dedicated audio queue, extract PCM and timing from valid `CMSampleBuffer` values, copy into owned `AVAudioPCMBuffer` storage, and use a reusable `AVAudioConverter` to the analyzer's supported format. Feed timestamped `AnalyzerInput` through a bounded async pipeline, with explicit reset/status if discontinuities cannot be handled. Stream, asset and analyzer callbacks are scoped to an interview generation. Stop releases capture, drains or cancels analysis and discards buffers. Avoid persisting recorded audio or transcript history.

Volatile results revise the preview and never trigger matching. Accumulate adjacent final ranges into a candidate utterance. Use a final segment plus an initial 500 ms silence gap as the end heuristic, measuring silence from audio activity, not the absence of callbacks. Recognize Japanese question punctuation and endings such as `ですか`, `ますか` and common interview prompts such as `教えてください`; calibrate against fictional Zoom samples including pauses within a sentence. Emit once per finalized audio range and suppress repeated callbacks for the same range and normalized text. A later genuine repeat with a new range is eligible. Track speech-end, detected-end and overlay update independently so the silence gap and recognition delay remain visible in end-to-end measurements.

### Matching and overlay

At detected end, stamp an absolute monotonic deadline and capture interview generation, question token and import revision. Start the ACP attempt and compute/cache `KeywordMatcher.rank(..., limit: 3)` against the same segment without publishing it while ACP is pending. A single serialized coordinator commits a validated ACP result ready by the deadline or local results immediately on error/unavailability or at expiry, whichever applies. Define exact-boundary behavior as accepting a validated result already registered by the deadline, with fallback winning if none is registered. Make the deadline independent of cancellation completion. Test just before, exactly at and after the boundary with a controlled clock. Use current token/revision checks at commit and UI publication, including manual selection, changed imports and stop. A local no-hit state retains the transcript and search access. Measure timer and render jitter separately from the hard decision cutoff.

Publish immutable view state on the main actor. Use display B for numbered keywords and sentence starters, display C for the selected note's full answer with a clear absent-answer state, and up to three quiet candidates including the primary match. Resolve all IDs through the current local import. Preserve transcript toggle, adjustable text, and the P0-06 panel's non-key focus behavior. Candidate switching and answer toggle do not open a new panel or activate the app.

Proposed default chords use an explicit global shortcut registration API such as `RegisterEventHotKey` verified on macOS 26. Use Control–Option–Command–O for overlay show/hide, Control–Option–Command–A for B/C, Control–Option–Command–F for manual search, and Control–Option–Command–1/2/3 for candidates. Escape dismisses only focused manual search. Register only these chords, leave unmodified typing alone, report registration collisions and offer equivalent menu actions. Check all chords with Zoom and Japanese IME on the target Mac. Only explicit search opens a separate focusable surface; return focus to the prior app on dismissal. Manual search ranks local notes including missing-Q notes and makes manual selection authoritative for the active question.

### Import and persistence

Use a single-file picker for UTF-8 Markdown and the existing `MarkdownNoteParser`. Honor CONTRACTS section headings, `Q:`, `Keywords:`, bullet starters and `---` full answers. Show status, imported count and diagnostics with severity, line and section, using local actionable messages without content dumps. Keep supported partial sections per parser contract; reject unreadable/undecodable or unusable imports and keep the previous active dataset. Missing Q remains searchable by title locally and stays out of ACP. Validate with a fictional representative file or a private on-device trial.

Use SQLite in the app's private per-user Application Support directory, with restrictive permissions, a schema version and a single transaction for replacement, preserving parser IDs and ordering. Keep a single active dataset with needed local note fields and diagnostics and load it as an immutable in-memory snapshot. A flat atomic file could suffice for one import but SQLite already appears in the PRD and CONTRACTS and gives a clear transaction boundary for ordered notes and diagnostics. Avoid storing a second raw Markdown copy. Publish the new revision only after commit. Store small scalar preferences such as transcript visibility, text size and optional CLI path in bundle-scoped UserDefaults with safe defaults. No background capture on relaunch. No syncing or telemetry.

## Release packaging and handoff

P1-07 extends `.github/workflows/macos.yml`, keeping Linux CI separate and macOS PR build checks. Build on `macos-26` using SwiftPM Release for Apple silicon (`--arch arm64`) and locate the output with the same build flags and `--show-bin-path`. Check the architecture and deployment target. Use read-only repository permissions, no signing secrets, and artifact uploads on successful main push and manual main dispatch. Keep an unambiguous association to the commit and run attempt.

Stage this layout with a checked-in plist template in the app package as part of implementation:

```text
InterviewNoteHelper.app/
  Contents/
    Info.plist
    MacOS/InterviewHelperApp
    Resources/                 (only required runtime resources)
```

Use a proposed stable bundle ID `com.rizkydarm.InterviewNoteHelper`, `CFBundlePackageType=APPL`, `CFBundleExecutable=InterviewHelperApp`, user-facing name and version/build fields, `LSMinimumSystemVersion=26.0` and `LSUIElement=true`. Check relevant privacy metadata against the APIs used. Validate plist and executable mode, then sign the assembled bundle with `codesign --force --sign -` and verify with `codesign --verify --strict --verbose=2`. Archive with `ditto -c -k --keepParent` to preserve bundle layout and metadata; unpack into a clean directory and verify again before upload. Name the zip and Actions artifact `InterviewNoteHelper-macOS26-arm64-<shortSHA>` (zip has `.zip` extension), retain 30 days and fail upload if the file is missing. Use the Actions artifact uploader and record the run and artifact URLs, exact SHA, expiry and zip checksum. Use a main manual rerun if the artifact expired or packaging was canceled.

Muse gives the user the successful Actions run link and artifact name. Sign in to GitHub if required, open the run's **Artifacts** section, download the named archive, then expand it and the inner app zip if present. Move `InterviewNoteHelper.app` into Applications, then Control-click/right-click and choose **Open** for the first launch. macOS 26 may require **System Settings → Privacy & Security → Open Anyway** after the first blocked launch. Record actual behavior on the target Mac. This personal-use build uses ad-hoc signing; Developer ID and notarization are outside Phase 1.

## Risks and verification

| Risk | Response and owner |
| --- | --- |
| agy CLI presence/login on target Mac unknown | P1-01 checks executable and user-authorized login early. P1-02/P1-06 keep the app usable locally and show the missing prerequisite. Leave real ACP acceptance pending until verified. |
| ScreenCaptureKit/Speech permission behavior | Verify from a clean launch of the packaged bundle on the Mac, including denial and recovery. CI compile cannot prove prompts, audio routing or available transcription assets. P1-04 owns remediation. |
| ja-JP model download or unsupported asset | Test first-run asset installation online and subsequent transcription offline. Provide progress and retry state with manual search available. P1-04 owns. |
| ACP tails and accuracy | P0-03 Linux ACP p50 2.15/2.14/2.43 s and p95 3.42/2.83/7.77 s at 30/60/100 notes, max 14.79 s. First prompt took 3.1–3.7 s. Headless p95 was 11.22 s at 60. Re-measure on target Mac with fictional lists and authorized quota, record cold and steady separately and report fallback frequency. Keep the locked cutoff and transport. Sol reviews evidence. |
| macOS runner queue, cancellation or toolchain drift | Log runner/SDK version, keep manual dispatch, track the intended main SHA, and rerun canceled or failed infrastructure jobs until a verified artifact exists. Muse verifies run and artifact after upload. |
| M1 8 GB with Zoom | Bound buffering and queues, reuse converters and a single healthy session, stop resources when idle. Compare Activity Monitor memory pressure, swap change, CPU and Zoom usability with app idle/stopped and active. P1-08 records results and routes regressions. |

### Definition of done and user Mac checklist

- On the M1 macOS 26 Mac, download the main CI artifact and launch the extracted menu-bar app. Check first-launch Gatekeeper behavior and relaunch from Applications.
- Import one CONTRACTS Markdown file. Check warnings, missing-Q local recovery, failed replacement preserving the old import, and notes and display settings surviving quit/relaunch.
- Over Zoom, check the floating draggable panel, ordinary typing, hotkeys and focus restoration. Check display B, full answer C, quiet candidates, transcript toggle and adjustable type. Verify glanceability in about two seconds.
- Exercise permission denial and recovery, first-run Japanese assets, Zoom system playback and microphone exclusion. Speak locally without remote playback to verify no microphone input. Check Japanese volatile preview, final question detection, stop/restart, and offline recognition after installation.
- With authorized agy login, verify Helium Medium, outbound fields and valid ID resolution. Force missing CLI, network failure, quota/error and delayed responses in controlled checks. Verify immediate or 3.000 s fallback, top three, late discard and offline manual search. Test stale results after rapid questions, manual selection and reimport.
- Record detected-end-to-decision and spoken-end-to-visible latency, first and steady ACP times, fallback counts, and top-1/top-3 on fictional held-out variations. Compare against PRD targets (overlay p50 ≤1 s, p95 ≤3 s; top-1 ≥90%, top-3 ≥98%) and report misses with reproduction. Decision 4 accepts ACP tail misses with enforced fallback. Any other unresolved acceptance miss stays visible to Muse with its disposition before claiming full acceptance.
- Record M1 memory pressure, swap and idle/active CPU alongside Zoom. Verify Linux CI, macOS release CI, signature, archive extraction and availability of the main-SHA artifact. File and resolve blocking defects through Muse. Delivery of the downloadable artifact and completion of Mac acceptance are separately recorded if Mac access or agy login is pending.

Scope ends with Interview Mode and personal-use packaging. Practice Mode, Notion sync, local LLM and generated answers are outside the MVP.

## Issues for Muse to create

Use the matching dispatch row as each issue body, including dependencies, acceptance and venue. Link blockers after issue numbers exist.

| Title | Owner label | Milestone |
| --- | --- | --- |
| P1-01 Confirm subsystem interfaces and Mac preflight | `agent:astra` | Phase 1 |
| P1-02 Implement persistent ACP transport | `agent:neon` | Phase 1 |
| P1-03 Build local note import and settings | `agent:helium` | Phase 1 |
| P1-04 Capture system audio and detect Japanese question ends | `agent:neon` | Phase 1 |
| P1-05 Wire display B/C, manual search and hotkeys | `agent:helium` | Phase 1 |
| P1-06 Integrate live match coordinator and offline fallback | `agent:neon` | Phase 1 |
| P1-07 Package signed release app in Actions | `agent:helium` | Phase 1 |
| P1-08 Run independent MVP QA | `agent:helium` | Phase 1 |
| P1-09 Review readiness, metrics and privacy | `agent:sol` | Phase 1 |
| P1-10 Approve architecture and lifecycle on candidate | `agent:astra` | Phase 1 |
| P1-11 Integrate, verify artifact and hand off | `agent:muse` | Phase 1 |
