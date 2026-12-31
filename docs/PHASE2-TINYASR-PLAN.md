# Phase 2 — tinyASR for v0.2.0 pre-release

Add **tinyASR (Japanese, experimental)** as an explicit on-device transcription option on macOS 26 arm64. Apple SpeechAnalyzer and SpeechTranscriber remain the default, including for existing installations. Bundle the native runtime and provision tinyASR models on demand. Approve shipment on the M1 8 GB acceptance run with Zoom active.

## Audio and provider contract

Keep `InterviewAudioService.start(generation:)`, `stop(generation:)` and `AudioEvent` as the coordinator boundary. Extract Apple-specific permission, AssetInventory, analyzer format and results handling from `SystemAudioService` into the Apple adapter. Keep ScreenCaptureKit ownership, the bounded PCM bridge, generation checks, and question detection in the shared audio layer. Make the bridge output format configurable and preserve its timestamp, owned-buffer and activity invariants.

| Contract | Responsibility |
| --- | --- |
| `STTProvider` | Expose provider identity and async readiness for a requested locale. Prepare the selected local runtime and verified assets, identify the required PCM format, and create a fresh `STTSession`. Report permission, unsupported locale, missing or invalid assets, and initialization failures as distinct outcomes. Asset installation is a separate explicit action. |
| `STTSession` | Accept owned timestamped PCM in order through an async append operation. Expose one async throwing transcript stream. `finish()` drains pending audio and finals on orderly completion. `cancel()` discards pending work and frees resources after in-flight processing returns. Both are idempotent. |
| PCM and transcript values | PCM carries generation, sample format and frame count, stream-relative time and a monotonic time anchor. Transcript events carry generation, segment identity, a half-open audio range, text and partial/final status. A partial replaces its segment preview. A final is emitted once per segment. |

Use one capture source and one decoder per generation. Feed Apple its analyzer-selected format and tinyASR float mono at 16 kHz. Serialize tinyASR inference off the main actor and confine handles to that worker. Load the pinned Japanese model by .tzf path. Copy returned JSON into owned Swift storage before the next C call and validate the pinned schema. Map partial revisions and commits to transcript events and use upstream end-of-utterance signals for decoder segmentation. Preserve stream-relative ranges across decoder segments and gaps. Feed audio continuously so endpointing has its context. Measure whether pre-roll or final re-decode improves results before enabling either.

Keep the existing shared question detector as the only producer of `.questionEnd`. Use finalized text and the existing 500 ms signal-activity rule, with monotonic timing and range deduplication. Bound PCM and transcript queues, coalesce previews only, and turn data loss or overflow into a visible discontinuity. On shutdown, invalidate the generation before accepting new events, stop capture, cancel outstanding work and release decoder state. Final draining must finish within the old generation when explicitly requested, and must never authorize matching after Interview Mode ends.

## Native runtime and CI

- Pin the upstream tinyASR commit, matching C header and JSON contract, Rust toolchain, Cargo lockfile and compatible model revision. Confirm static-link dependencies, feature names and license notices against that exact revision before integration.
- On the existing macOS 26 CI jobs that build the app, build the pinned source in release mode with Cargo locked, feature `c-api` and target `aarch64-apple-darwin`. Set the macOS deployment target consistently with the app. Wrap `libtinyasr.a`, `tinyasr.h` and the Clang module map using `xcodebuild -create-xcframework` with a single macOS arm64 slice. Link it through a SwiftPM binary target in the macOS app package. Generate it before app tests and packaging.
- Cache dependencies and build outputs by upstream revision, lockfile, toolchain, target, feature set and SDK identity. Record cold and warm build times, and verify a cache miss builds the same pinned inputs. Check the slice, expected symbols and Swift import and link in CI. Package required notices for runtime, model and VAD and verify redistribution terms before tagging.
- Keep the static runtime inside the app executable. Verify the packaged arm64 app and its signature again after ZIP extraction. The current pre-release workflow uses ad-hoc signing. Exercise first launch on a clean Mac using the downloaded ZIP and document the actual Gatekeeper behavior in release notes. If the distribution gate requires notarization, use Developer ID signing, hardened runtime, notary submission and stapling with authorized credentials before shipping.

## Model installation and settings

Bundle a reviewed, versioned manifest in the app. Each entry records asset role, provider compatibility revision, upstream revision, locale, HTTPS URL, exact download bytes and SHA-256. Include the Japanese model pack and VAD asset, with expected output names, maximum extracted bytes and hashes of installed files. Treat manifest changes as release inputs.

On explicit **Download model**, check available disk space for staging and coexistence with the active version. Download to a unique staging directory under the app's Application Support root, within the container if sandboxed. Verify sizes and hashes before unpacking. Accept only expected files and reject unsafe paths, links and expansion beyond the manifest limits. Verify extracted bytes and loadability, then atomically publish the version under Application Support and update the active version pointer. Preserve the previous ready version on cancellation, corruption, disk exhaustion or load failure. Serialize installation, activation and removal. Defer changes affecting a model in use until its session ends. Recover abandoned staging on next launch and validate readiness before decoder creation.

Add a persisted transcription setting with **Apple** and **tinyASR (Japanese, experimental)**. Show download size, progress, offline readiness, actionable errors, retry and removal. Apply provider changes at the next session start. Check system audio permission for either provider and prompt for speech permission only for Apple when required. Show the active provider when a session uses a fallback.

## Fallback and privacy

- If tinyASR is unready or fails to initialize, use Apple for that start only if Japanese assets and permissions are already ready. Show the reason and keep the user's preference. Otherwise keep manual search available and offer setup or retry from Settings. An Apple failure gives actionable recovery and manual search while leaving the provider preference intact.
- A provider crash reported as an error, capture failure or discontinuity during a session ends that generation, clears preview and leaves manual search available immediately. Any retry starts a new generation, with an explicit Apple retry available for tinyASR failures. A system audio denial blocks both providers and leads to system permission recovery.
- Preserve the audio-only ScreenCaptureKit configuration. Audio and full transcripts stay in memory on the Mac and do not enter logs or telemetry. No microphone, screen frames, transcript history or remote STT. Asset downloads send only requests for public model assets. Only detected question text and the question and ID candidate list reach agy Helium Medium for note ID selection. Answers and full notes stay on the Mac. Keep local keyword fallback and the manual hotkey. The overlay displays only the user's pre-written notes.

## Work breakdown

| Work | Owner | Completion condition |
| --- | --- | --- |
| Provider contract, PCM ownership and FFI review | Astra | Approve generation, range, backpressure and teardown semantics before adapter work. Review the pinned ABI and packaging at integration. |
| Shared audio boundary, Apple adapter and tinyASR adapter | Neon | Preserve Apple behavior, then implement the arm64 runtime build, decoder worker and timestamped replay path. |
| Model manifest and installer, settings and status | Helium | Implement verified installation and settings against the agreed readiness contract. Add recovery copy and notices with the pinned asset inventory. |
| Integration sequence, verification and release handoff | Sol | Define fixture and baseline gates before replay, assemble evidence across branches, and hand the candidate to Muse for verification and merge approval. |

Sequence contract review first, then runtime and adapter work alongside the installer and settings. Integrate before starting the release acceptance run.

## Verification and release gates

1. **Contract and state.** Run existing portable tests on Linux and applicable app tests on macOS CI. Use fake providers for missing assets, startup failure, cancellation, stale callbacks, duplicate finals, overflow and finish/cancel races. Exercise download cancellation, wrong hash, malformed pack, insufficient disk, interrupted update, retry, removal and rollback.
2. **Native CI.** Pass a cold arm64 build, Swift link and adapter smoke test using the pinned Japanese pack. Verify the tag workflow creates the v0.2.0 pre-release artifact and that the extracted bundle has the expected architecture, deployment target and valid signature. Record CI and clean-Mac results separately.
3. **M1 8 GB with Zoom active.** Replay the same Japanese FLEURS subset and fictional mensetsu fixtures through Apple and tinyASR. Record live final CER with identical normalization, first-word retention, turn changes, 10–18 second clauses, question and note ID accuracy and duplicate events. Use the research spike targets for tinyASR: p95 end of speech to final ≤ 1.0 s, p95 to note via keyword ≤ 1.5 s, incremental peak footprint ≤ 500 MiB and mean active CPU ≤ 50% of one core. Record app size delta, download and installed sizes, peak temporary space and Zoom responsiveness. Sol records accuracy thresholds against the Apple baseline before the acceptance run. Any revised gate requires Muse approval before tagging.
4. **Offline and recovery.** After provisioning both providers, block egress and verify tinyASR loads and transcribes, local keyword and manual lookup work, and an unavailable agy transport yields the existing fallback. Exercise clean-install permissions, ready-Apple startup fallback, neither provider ready, stopping and restarting, and clean-Mac launch from the actual release artifact.
5. **Ship decision.** Muse reviews the evidence and diff. Hold the tinyASR pre-release candidate for unresolved ABI, quality, privacy or distribution failures.

## Risks

| Risk | Mitigation |
| --- | --- |
| Upstream ABI, JSON or model-format drift | Update the source, header, parser and assets as one reviewed unit. Gate with symbol and fixture smoke tests on arm64. |
| Slow or flaky macOS Rust builds | Pin inputs, use keyed caches and measure cold and warm paths. Keep a fresh build in release verification. |
| Ad-hoc signing and notarization | Validate the actual downloaded artifact under Gatekeeper. Plan Developer ID credentials and a separate signed/notarized workflow if notarization is required. |
| Japanese streaming quality or excess resource use | Compare against the Apple baseline on M1 with Zoom active and gate on measured correctness, latency and resource usage. |

Inputs: local STT alternatives research dated 2026-12-31, [requirements](REQUIREMENTS.md), [Phase 1 interfaces](PHASE1-INTERFACES.md), current Audio sources and macOS workflow.
