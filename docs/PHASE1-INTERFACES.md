# Phase 1 subsystem interfaces · P1-01 · #12

Freeze for P1-02 through P1-06 against the scaffold at `9854637`. This is
an implementation contract. Mac verification is outstanding. Retrieve the
user's own notes only. Never generate, repair or complete an answer.

## Authority and discrepancies for Muse

- [REQUIREMENTS decision 4](REQUIREMENTS.md) settles the live route left
  conditional in [CONTRACTS §3](CONTRACTS.md) and the PRD. Use persistent
  official `agy acp`, Helium Medium, for every eligible question. The Linux
  tail miss stands. Local fallback is mandatory **at** 3.000 s or earlier
  on failure. No live headless route or local score gate.
- CONTRACTS §3 says initialize before Interview Mode. The binding
  [Phase 1 implementation notes](PHASE1-PLAN.md) say start asynchronously
  when it starts. Dispatch initialization first on explicit Start, then
  start capture without awaiting readiness. A question during warmup
  attempts the transport and falls back immediately if unavailable. Retain
  the §3 session reset on accepted import.
- The plan emphasizes ACP measurements. CONTRACTS §5 and the
  [Phase 0 review](PHASE0-REVIEW.md) retain **both** routes at all three
  sizes for Mac measurement only. Report misses to Muse. No automatic
  transport change. The review's entry evidence remains a separate check.
- The plan carries §1 grammar into MVP and brings scalar preferences and
  ad-hoc packaging forward from the §6 deferrals. Chords remain proposals
  pending Mac checks and Muse/user disposition. Escalate changes to locked
  scope through Muse.

## Build and ownership

Keep the existing SwiftPM packages, one macOS 26 executable and one
Foundation-only NoteCore library. Both manifests use tools 5.9 without
explicit language, isolation or strict-concurrency overrides. Use explicit
isolation, immutable `Sendable` crossings and ordinary `throws` with the
closed error sets below. Signature fragments omit bodies. Struct fields
listed in order are `let` with the corresponding labeled initializer.
App names are internal. New cross-module NoteCore values and entry points
are public. Keep existing NoteCore factories and access control intact.

Paths below are relative to `InterviewHelperApp/Sources/InterviewHelperApp/`
(app), `NoteCore/Sources/NoteCore/` (core) and the corresponding
`Tests/InterviewHelperAppTests/` or `Tests/NoteCoreTests/` (tests).
Each row owns its named files and its own test files. No shared stub file.

| Task | App files | Portable files and checks |
| --- | --- | --- |
| P1-02 Neon | `ACP/MatchTransport.swift`, `ACP/ACPClient.swift`, `ACP/ACPChild.swift`. Sole edit to `InterviewHelperApp/Package.swift` to add the app test target depending on the executable and NoteCore. App `ACPClientTests.swift`. | Core `ACPFrames.swift`, `ACPTurn.swift`, tests `ACPFramesTests.swift`, `ACPTurnTests.swift` |
| P1-03 Helium | `Import/NoteStore.swift`, `Import/SQLiteNoteStore.swift`, `Import/SettingsStore.swift`, `Import/ImportPicker.swift`. App `NoteStoreTests.swift`. | Existing parser regression suite, new core test `ImportRoundTripTests.swift` |
| P1-04 Neon | `Audio/InterviewAudioService.swift`, `Audio/SystemAudioService.swift`, `Audio/AudioInputBridge.swift`. App `SystemAudioTests.swift`. | Core `QuestionDetector.swift`, tests `QuestionDetectorTests.swift` |
| P1-05 Helium | New `OverlayState.swift`, `ManualSearchController.swift`, `HotkeyService.swift`. Edit `OverlayCoordinator.swift`, `OverlayMenuContent.swift`, `OverlayView.swift`, `OverlayPanelController.swift` and `OverlayFixture.swift` as needed. App `OverlayStateTests.swift`. | No core edits |
| P1-06 Neon | New `Live/MatchCoordinator.swift`, `Live/LiveSession.swift`, `Live/DisplayProjection.swift`. Sole edit to `AppDelegate.swift`. App `MatchCoordinatorTests.swift`. | Core `MatchDecision.swift`, tests `MatchDecisionTests.swift`, `LiveRequestPrivacyTests.swift` |

P1-02–05 each define their own protocols, values and concrete adapters
below using only the baseline and their own files. No sibling imports or
temporary copies. P1-05 drives its surface with fictional values until
P1-06 binds it. App tests from sibling branches become discoverable with
the P1-02 manifest on the combined candidate. P1-07 owns workflow and
bundle metadata. This partition does not change the plan's dispatch limits.

Run `swift test --package-path NoteCore` on Linux. Put byte framing, pure
turn reduction over synthetic frames, detection over text/ranges/activity,
and the decision reducer over injected time there. No processes, transport
sessions, actor-bound state, Apple frameworks, storage or UI in NoteCore.
App tests use `@testable import InterviewHelperApp` and run with
`swift test --package-path InterviewHelperApp` on macOS. Keep actual
pipe/child tests, SQLite, framework bridges and focus checks on the Mac side.

## P1-02 · ACP

```swift
protocol MatchTransport: Sendable {
    func match(_ request: MatchRequest) async throws -> MatchSelection
}
enum MatchTransportError: Error, Sendable, Equatable {
    case unavailable, offline, quotaExceeded, processFailed, protocolFailure, timeout
}
enum ACPStatus: Sendable, Equatable {
    case stopped, starting, ready, missingCLI, loggedOut, offline, quota
    case error(MatchTransportError)
}
protocol ACPTransport: Actor, MatchTransport {
    func start(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus>
    func restart(generation: UInt64, cliPath: String?) -> AsyncStream<ACPStatus>
    func stop(generation: UInt64) async
}
```

`actor ACPClient: ACPTransport` has `init()`. Actor calls from outside
require `await`. P1-06 allocates a strictly increasing **ACP generation**
per lifecycle command, including stop. Accept only newer commands, even
across suspension. A stale start/restart returns a finished stream.
Return one single-consumer status stream immediately, yield current status
then changes, coalesce to latest, finish on replacement or stop. P1-06
tags consumption with the command generation. Restart retires the previous
session even if healthy. Stop is safe when already stopped.

One actor owns one child, one initialized session per healthy child, one
in-flight prompt. Discover executable via optional absolute path, inherited
PATH, then known installer paths including `/opt/homebrew/bin/agy` and
`/usr/local/bin/agy`. Check executability. Launch directly with argument
`acp`, normal login environment and dedicated empty cwd. No shell, token
access, automatic installation or login. Drain stderr separately and discard
content. Never log prompts, frames, paths, user text or raw errors.

1. Bound frame and assembled response sizes. Decode complete LF-delimited
   JSON-RPC frames across arbitrary reads. Negotiate `initialize`,
   `session/new` with empty cwd and no MCP servers, then require successful
   `session/set_model` for `gemini-helium-medium` before `.ready`.
2. Preserve the exact §3 method above. Task ownership supplies cancellation.
   Generation, revision, token and deadline never enter `MatchRequest`.
   Reject blank transcript, empty list or duplicate IDs before I/O
   (`.protocolFailure`). Derive the allowed set from this request alone.
   Send one `session/prompt` text block from
   `MatchPromptBuilder.build(transcript:questions:)`. No extra context,
   history, files, tools or attachments. Deny permission/tool requests.
3. Fence callbacks by child incarnation, session and RPC ID where present.
   Associate untagged session updates only with the sole active turn.
   Ignore unrelated notifications. Concatenate only assistant message text
   in order. On matching terminal success, pass the entire result once to
   `MatchResponseParser.parse(_:allowedIDs:)`. Propagate `MatchResponseError`
   unchanged. No threshold, partial selection, JSON repair or generated text.
4. Missing CLI, logged out, starting, stopped or quarantined → `.unavailable`.
   Offline → `.offline`, quota → `.quotaExceeded`, exit/I/O → `.processFailed`,
   invalid framing/state/model → `.protocolFailure`. Preserve distinct quiet
   statuses when known. Reserve `.timeout` for the coordinator's deadline
   classification. The transport has no live decision timer.
5. P1-06 cancels the **specific match Task**. Check cancellation before
   dispatch. A cancellation handler targets only the captured child/turn,
   completes its waiter once with `CancellationError`, sends `session/cancel`
   asynchronously and drains/discards until terminal. Never reuse an
   ambiguous stream. Keep any cancellation-drain watchdog independent
   of match decisions. On stall, corruption or exit, retire the incarnation,
   close pipes, terminate/reap and recover with bounded backoff for future
   questions only. Never queue behind recovery or replay. Stop/quit cancels
   recovery and tears down the child. A delayed cancel cannot hit a new turn.

## P1-04 · System playback and local Japanese speech

```swift
struct TranscriptSegment: Sendable, Equatable {
    let text: String
    let range: Range<Duration>
}
struct DetectedQuestion: Sendable, Equatable {
    let segment: TranscriptSegment
    let speechEnd: ContinuousClock.Instant
    let detectedEnd: ContinuousClock.Instant
}
enum AudioPermission: Sendable, Equatable { case systemAudio, speech }
enum AudioFailure: Error, Sendable, Equatable {
    case denied(AudioPermission), unsupportedLocale, assets, capture
    case conversion, discontinuity, analysis
}
enum AudioStatus: Sendable, Equatable {
    case stopped, checking, needsPermission(AudioPermission)
    case needsAssets, downloading(fraction: Double?), listening, failed(AudioFailure)
}
enum AudioEvent: Sendable, Equatable {
    case status(AudioStatus)
    case volatile(TranscriptSegment), final(TranscriptSegment)
    case questionEnd(DetectedQuestion)
}
protocol InterviewAudioService: Actor {
    func start(generation: UInt64) -> AsyncStream<AudioEvent>
    func stop(generation: UInt64) async
}
```

`actor SystemAudioService: InterviewAudioService` has `init()`. P1-06
allocates monotonically increasing **interview generations** for start
and stop, independent of ACP. Same stale-command rule as ACP. Each start
returns a fresh ordered single-consumer stream before provisioning. Scope
all callbacks and the consumer to that generation. Emit status through
startup, terminal `.failed` or `.stopped` then finish. Unexpected end
is a capture failure. Stop, stream cancellation, denial/revocation and
failure release capture, cancel/drain analyzer work, finish continuations
once and discard buffers. Retry by explicit start with a fresh generation.

- Explain system recording access before prompting. Show Settings recovery
  and restart guidance on denial. Check `SpeechTranscriber` equivalent
  `ja-JP` locale and progressive results, provision local assets through
  `AssetInventory`, report progress (nil if unknown) or retry. Speech
  permission only if required on target. No remote STT. No microphone
  input, permission request, usage key or fallback.
- Use a ScreenCaptureKit display filter covering Zoom playback. Set
  `capturesAudio = true`, `captureMicrophone = false`,
  `excludesCurrentProcessAudio = true`. Register only audio output, no
  screen frames or snapshots. Initially request 48 kHz stereo where supported.
  On a dedicated serial queue validate timing and copy borrowed sample PCM
  into owned storage before callback return. Confine the reusable converter
  there. Transfer timestamped, analyzer-format buffers once to a bounded
  `AnalyzerInput` pipeline. Never recycle while consumed. Coalesce previews
  only. On unrecoverable gaps/overflow report `.discontinuity` and reset
  via teardown. Never silently lose a final or question. No recording or
  transcript history.
- Ranges are half-open offsets from this stream's audio origin. Map last
  speech activity onto the same monotonic clock as detection. Volatile text
  replaces preview only. Merge adjacent final ranges and require a final
  plus initially 500 ms of audio inactivity, measured from signal activity,
  never callback gaps. Recognize Japanese punctuation and endings including
  `ですか`, `ますか`, `教えてください`. Deduplicate normalized text/range
  callbacks, emit once per finalized range, allow repeats in new ranges.
  Stamp `detectedEnd` at detection before enqueue. Only `.questionEnd`
  authorizes matching. Keep the original segment text for the request.

## P1-03 · Local import and settings

```swift
struct StoredDiagnostic: Sendable, Equatable {
    let severity: ImportDiagnostic.Severity
    let code: ImportDiagnostic.Code
    let line: Int
    let sectionLine: Int?
    let message: String
}
struct NoteSnapshot: Sendable, Equatable {
    let revision: UInt64
    let notes: [Note]
    let diagnostics: [StoredDiagnostic]
}
enum NoteStoreError: Error, Sendable, Equatable {
    case unreadable, invalidUTF8, rejected([StoredDiagnostic])
    case open, incompatibleSchema, corrupt, write
}
protocol NoteStore: Actor {
    func current() throws -> NoteSnapshot
    func importFile(_ url: URL) throws -> NoteSnapshot
}
struct AppSettings: Sendable, Equatable {
    let isTranscriptVisible: Bool
    let textSize: OverlayTextSize
    let cliPath: String?
}
@MainActor protocol SettingsStore: AnyObject {
    func load() -> AppSettings
    func save(_ settings: AppSettings)
}
@MainActor protocol ImportPicker: AnyObject {
    func chooseMarkdown() async -> URL?
    func chooseCLI() async -> URL?
}
```

Inject `actor SQLiteNoteStore: NoteStore` with `init(directory: URL? = nil)`,
main-actor `DefaultsSettingsStore: SettingsStore` with
`init(defaults: UserDefaults = .standard)` and main-actor
`AppImportPicker: ImportPicker` with `init()`. Nil directory selects private
per-user Application Support. P1-06 calls `try await store.current()` at
launch and serializes picker/import commands. Cancellation of a picker
returns nil. Before import disclose that **the current transcript segment
and explicit Q lines with IDs go to Google via agy**. Answers, complete
notes and audio stay local. Show count, severity, code, line, section line
and actionable messages locally, without excerpts.

- One local UTF-8 `.md`. Read and decode strictly off the UI actor. Let
  `MarkdownNoteParser.parse(_:)` handle BOM and line endings once.
  Accept iff `notes` is nonempty, retaining partial and empty titled
  sections, missing-Q warnings, skipped-section errors and diagnostic
  order. Map every diagnostic to `StoredDiagnostic`. No usable sections
  throws `.rejected` with the attempted diagnostics.
- The actor serializes read, parse, transaction and cache swap without
  suspension. SQLite schema version, restrictive directory/file permissions
  including sidecars, one active dataset. Revision zero means never imported.
  Atomically replace ordered IDs, titles, normalized section bodies, ordered
  diagnostics and incremented revision in one transaction even for identical
  input. No second raw file copy. On failure roll back, retain old snapshot,
  revision and active selection. Never expose a candidate before commit.
- `Note` and `ImportDiagnostic` initializers are internal to NoteCore.
  Rehydrate notes by re-parsing ordered `## <title>` and stored `body`
  lines, inserting bare `##` boundaries for skipped ordinal gaps. Bound
  gaps by the stored count of `emptyTitle` diagnostics before expansion. Preserve
  body blank lines including a terminal LF by supplying the line terminator
  separately. Validate ordinals, counts, IDs, titles and bodies on reload,
  fail closed on mismatch. Use persisted diagnostics for original line
  positions. Never make a public question decoder or renumber the notes.
- Bundle UserDefaults keys `isTranscriptVisible`, `textSize`, `cliPath`
  default to true, `OverlayTextSize.small.rawValue`, absent. Validate on
  read, clear invalid paths, store only an optional absolute CLI path.
  No sync, telemetry, saved transcript, search text or automatic capture.

## P1-05 · Presentation and shortcuts

Keep `DisplayB`, `DisplayRow`, `Candidate`, `DisplaySource` and
`OverlayTextSize` as defined. These additions let the app show a line of
transcript without fabricating a selected ID.

```swift
enum OverlayContent: Sendable, Equatable {
    case empty(transcript: String?, noHit: Bool)
    case selected(DisplayB, fullAnswer: String?, expanded: Bool)
}
struct SearchState: Sendable, Equatable {
    let version: UInt64
    let query: String
    let results: [Candidate]
}
struct OverlayState: Sendable, Equatable {
    let content: OverlayContent
    let search: SearchState?
    let isRunning: Bool
    let isTranscriptVisible: Bool
    let textSize: OverlayTextSize
    let audioStatus: String?
    let acpStatus: String?
    let importMessages: [String]
}
enum HotkeyAction: Sendable, Hashable {
    case toggleOverlay, toggleAnswer, openSearch, dismissSearch
    case selectCandidate(Int)
}
enum OverlayAction: Sendable, Equatable {
    case shortcut(HotkeyAction), start, stop, importNotes, chooseCLI, resetCLI
    case setTranscriptVisible(Bool), setTextSize(OverlayTextSize)
    case queryChanged(String), chooseResult(version: UInt64, id: NoteID)
}
enum HotkeyError: Error, Sendable, Equatable {
    case collision(HotkeyAction), failed(HotkeyAction)
}
@MainActor protocol HotkeyService: AnyObject {
    func register(_ send: @escaping @MainActor (HotkeyAction) -> Void) -> [HotkeyError]
    func unregister()
}
@MainActor protocol OverlaySurface: AnyObject {
    func bind(_ send: @escaping @MainActor (OverlayAction) -> Void)
    func render(_ state: OverlayState)
    func showOverlay()
    func hideOverlay()
    func toggleOverlay()
    func unbind()
}
```

`@Observable @MainActor final class OverlayCoordinator: OverlaySurface`
retains `init()`, adds `init(hotkeys: any HotkeyService)` using
`GlobalHotkeys()` by default, and owns registration, panel visibility,
focus and `ManualSearchController`. Bind once at launch. Unbind unregisters
successful chords, closes search and releases callbacks. Use weak captures.
Menus and keys send the same actions. Settings bindings send intents,
including the current menu picker. Rendering never sends settings back.
Replace the fixture getter with stored immutable input. Carry
`OverlayContent` through both `show(display:textSize:)` and
`update(display:textSize:)` and the hosting view. Updating a hidden panel
must not show it. Keep one draggable non-key, non-main panel in place.

| Proposed shortcut | Action |
| --- | --- |
| Control–Option–Command–O | `.toggleOverlay` |
| Control–Option–Command–A | `.toggleAnswer` |
| Control–Option–Command–F | `.openSearch` |
| Control–Option–Command–1, 2, 3 | `.selectCandidate(1)`, `.selectCandidate(2)`, `.selectCandidate(3)` |
| Escape, focused search only, never global | `.dismissSearch` |

Use explicit registration (proposed `RegisterEventHotKey`). Report every
failed chord quietly in the menu, retain successful ones, offer equivalent
menu actions, never install a typing monitor or substitute another chord.
Ignore unavailable slots. Only explicit search opens a separate focusable
text surface. Present on nil → non-nil search, update in place without
resetting IME composition, close on nil and restore the prior foreground
app. Window close and Escape send dismissal. Selection also dismisses.

P1-06 projects every selected ID through the current snapshot. Title,
optional small transcript (nil when hidden), then numbered `Note.points`
from 1 in order, omitting nil parts. Resolve C solely from `Note.fullAnswer`
of the same ID and revision. Disable expansion and indicate absence if nil.
Reset to B on selection change. Render literal text. Preserve candidate
order, highlight `DisplayB.id`, include the primary, maximum three. Show
`.agy` for primary then alternatives, `.local` for ranked fallback,
`.manual` for explicit choices. No-hit shows quiet local status, transcript
if enabled and access to search. Reserve `.fixture` for tests/previews.

## P1-06 · Live coordination

Declare `MatchToken`, `MatchEvent` and `MatchDecision` in NoteCore's
`MatchDecision.swift`. Only P1-06 uses this pure reducer. It has no
dependency on app phases, transport errors, timers or tasks.

```swift
struct MatchToken: Sendable, Equatable {
    let interview: UInt64
    let question: UInt64
    let revision: UInt64
}
enum MatchEvent: Sendable, Equatable {
    case validated(MatchSelection), failed, expiry, invalidate
}
enum MatchDecision: Sendable, Equatable {
    case pending, agy(MatchSelection), local, discarded
    func applying(_ event: MatchEvent, token: MatchToken, active: MatchToken?,
                  now: ContinuousClock.Instant, deadline: ContinuousClock.Instant) -> MatchDecision
}
```

The app owns the following declarations.

```swift
enum MatchPhase: Sendable, Equatable {
    case idle, listening, matching(MatchToken), fallback(MatchToken), manual
}
protocol MatchClock: Sendable {
    var now: ContinuousClock.Instant { get }
    func sleep(until deadline: ContinuousClock.Instant) async throws
}
@MainActor final class MatchCoordinator {
    init(transport: any ACPTransport, audio: any InterviewAudioService,
         store: any NoteStore, settings: any SettingsStore, picker: any ImportPicker,
         surface: any OverlaySurface, clock: any MatchClock)
    private(set) var phase: MatchPhase
    func launch()
    func send(_ action: OverlayAction)
    func shutdown() async
}
```

`AppDelegate` keeps its existing `coordinator: OverlayCoordinator` for
`InterviewNoteHelperApp`, retains one `MatchCoordinator` and injects the
adapters above plus a `ContinuousClock` wrapper. Launch binds actions,
loads settings and snapshot and renders idle, replacing fixture startup.
Quit coordinates asynchronous shutdown before termination. No blocking
waits. The live coordinator owns all task handles, current revision,
question counter, selection, settings and search version. Its small,
serialized main-actor transitions include the final UI check and synchronous
`surface.render(_:)` in the same turn. Use worker isolation for ranking,
request preparation, parsing and I/O. Never hold the main actor for them.

| Input | Transition and effect |
| --- | --- |
| Start from idle | Show panel, start ACP then audio as above, enter listening (includes provisioning). Repeated start while running is a no-op. Status updates are independent of selection. |
| Volatile or final | Revise transcript only. Do not change the active match token or use the preview as a request. |
| Fresh question end | Retire previous decision, tasks and choice, allocate a never-reused question number and capture interview generation, revision, immutable notes and exact segment. Enter matching, reset C and old candidates. |
| Valid winner | Commit once, ordered IDs `[matchedID] + alternatives`, select first, return to listening with the result visible. |
| Failure or expiry | Enter fallback for this token. Commit cached ranked IDs once or show local no-hit. Remain in fallback while listening for the next question. |
| Open search | Enter manual, preserve the underlying automatic phase and display. Give search precedence until dismissal. Automatic questions still run against their own segments, with the latest outcome held behind search. |
| Explicit search choice or valid candidate slot | Invalidate pending automatic work for the current question before publishing manual selection. Preserve candidate order for slot changes. Close search. Manual choice holds until the next genuine question, replacement or stop. |
| Dismiss without choice | Restore latest underlying state, including an earlier manual choice if still current. Never replay an old request. |
| Successful import | In one main-actor turn install the committed snapshot, retire active token, clear search, transcript, selection and candidates. Reset ACP via restart if running, otherwise leave stopped. Return to listening or idle. Failed import changes diagnostics only. |
| Stop, terminal capture failure or quit | Invalidate generations first, cancel work and consumers, clear content and search, enter idle, stop both services. Retain actionable failure status. Manual search still works while idle. Quit also unbinds and awaits teardown. |

Treat `.manual` as a presentation override with an underlying running
flag and automatic phase. Search is local even with no audio or CLI. On
every open, query edit or close advance a monotonic version. Clear stale
rows immediately. Rank the query with `KeywordMatcher.rank(_:in:limit:)`
over all notes including missing-Q titles, limit `notes.count`. Publish
only for the open version and revision. Accept a click only in that exact
result list and version. Use the chosen note as the sole manual search
candidate. Ignore overlay slot/answer commands while search has focus.
Overlay visibility, size and transcript toggles never restart matching.
Save preferences on change. Changing CLI path while running retires the
ACP attempt, commits local fallback if still pending and restarts ACP.

### Decision ordering

1. The clock is monotonic. Set `D = detectedEnd + .seconds(3)` once,
   including event delivery and preparation time. Arm an independent
   sleeper and compute `KeywordMatcher.rank(segment.text, in: notes, limit: 3)`
   concurrently with the ACP attempt. Cache privately. Build
   `MatchRequest(transcript: segment.text, questions: notes.compactMap(\.questionEntry))`
   in file order. Only this speech segment plus all projected IDs and Q
   lines may cross the boundary. Invalid input, including no Qs, falls
   back locally. Never send an already expired or superseded attempt.
2. Reduce from `.pending` per token. Ignore events whose token differs
   from the active token. Invalidate the old pending decision to
   `.discarded` before replacing the active token. A terminal decision
   never changes. Run effects only on the first transition out of pending.
   **Registration** occurs when the coordinator receives a fully validated
   selection for that still-pending token. Check the clock then, before any
   suspension. Wire arrival, first chunk and background completion do
   not count. A validated result registered at `now <= D` wins. At equality
   the first serialized event wins. Expiry seeing no registered result
   chooses local immediately. For `now > D` choose local even if the timer
   has not run. Re-arm early wakes. Transport/input/response failure while
   pending chooses local immediately. Cancellation from supersession is
   discard only.
3. Close the decision exactly once before canceling losers. Do not await
   child teardown, task-group exit, restart or a retry. Publish cached
   local results immediately on fallback. If ranking is still underway,
   latch local irrevocably, publish as soon as it completes for the same
   token, and record the publication delay as a miss. No false no-hit.
   A slow render or task cannot extend ACP eligibility.
4. After every suspension check the relevant generation, full token,
   active revision and manual/search authority again before mutation and
   publication. Invalidate before canceling, including late timers and
   local ranks. At snapshot swap or manual choice record a clock barrier.
   Discard queued questions detected at or before that barrier. Never
   resolve a reused ID against another revision. Keep transient transcript
   data in memory only.

## Verification gates

Linux deterministic tests cover split and interleaved frames, wrong IDs,
stale turns, malformed output, exact prompt privacy with hostile fictional
sentinels, duplicate final ranges, intra-sentence pauses and genuine repeats.
Drive the decision reducer with synthetic instants before, at (both event
orders) and after D, delayed timers, failure, no-hit, manual override,
rapid replacement, stop and reused IDs. Test parser reload with ordinal
gaps, duplicates, blank lines, missing Q and partial errors.

**Mac preflight and acceptance are unchecked.** Record SHA, environment,
result or blocker and redacted evidence per item. Missing installed/login
access leaves real ACP verification pending. Mocks and packaging can proceed.
Apply the §5 budget and stop checks before the first model probe.

- [ ] Muse confirms P0-08 baseline and [P0-06 evidence](MAC-VERIFY-P006.md).
  Record M1 8 GB, macOS build, Zoom, Xcode/CLT, SDK and Swift versions.
  On macOS CI or Mac compile the capture, analyzer, inventory, SQLite and
  registration APIs, build and run app tests. Use fake child failures for
  exits, stuck cancellation, late updates, missing CLI and restart.
- [ ] On the user's Mac check the packaged app's clean permission flow,
  required Speech metadata, denial, revocation and retry. Verify Zoom-only
  test playback reaches system capture, no local speech input, no screen
  output, supported conversion, Japanese asset install/progress, offline
  recognition, segmentation and teardown across stop/start.
- [ ] Verify executable discovery from GUI launch, authorized login, CLI
  version, capabilities and actual handshake, model confirmation, chunk,
  terminal and cancellation shapes with fictional inputs. Inspect outbound
  fields and logs. Force offline, logged-out, quota, bad response and delays
  safely with doubles where needed. Verify immediate fallback and late discard.
- [ ] Follow [CONTRACTS §5](CONTRACTS.md) alongside Zoom with separate
  **200-attempt Mac cap**, including probes, agreed per-block quota rule,
  forecasts, counters and stop conditions. Both routes, 30/60/100 entries,
  pilots and first/steady cohorts. Keep the 30 s measurement watchdog
  separate from live behavior. Report startup, steady p50/p95/max, errors,
  over-deadline counts and fallback frequency.
- [ ] With a fictional representative file or private on-device trial,
  verify picker disclosure, diagnostics, failed replacement, persisted IDs
  and settings after relaunch. Check Zoom and Japanese IME focus, collisions,
  menu equivalents, dragging, B/C, readable candidates, transcript toggle,
  no-hit and offline search. Check about two-second glanceability.
- [ ] For held-out fictional variations record monotonic speech end,
  detected end, validated registration, decision, UI publication and first
  visible update separately. Report detection delay, detection-to-decision,
  timer/render jitter and speech-end-to-visible p50 ≤ 1 s, p95 ≤ 3 s targets,
  top-1 ≥ 90% and top-3 ≥ 98% targets and misses. Compare idle/stopped and
  active CPU, memory pressure, swap and Zoom usability. No real content,
  credentials or signing material in evidence.
