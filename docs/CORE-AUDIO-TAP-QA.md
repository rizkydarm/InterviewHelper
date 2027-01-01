# Core Audio tap migration QA

Baseline: local `main` and cached `origin/main` at `110f39e04381a7a0655ccfbc827675c992eddcb4`. Static audit on Linux. The app suite is configured to run on macOS 26 for PR builds and packaging. Native capture and permission behavior require verification on a Mac.

## Findings

| Area | Coverage on main | Migration gap |
| --- | --- | --- |
| Backend selection | `AppDelegate` constructs `SystemAudioService`, whose production initializer installs `LiveScreenCaptureBackend`. `SystemAudioTests` injects a mock backend. | Main has a single production capture backend. There is no tap adapter or selector to exercise, and the tests bypass production wiring. |
| Permission denial | Mock tests cover prompt acceptance, prompt rejection with zero capture starts, speech denial, and a delivered system-audio denial during capture. Live ScreenCaptureKit uses screen preflight and content discovery, with stream errors classified separately. | The prompt rejection test injects `.needsPrompt` and a false response. It leaves the explicit `.denied` precheck, actual OS prompts, and native tap error translation unverified. Revocation coverage accepts one or more mock stop calls. |
| Fallback | Tests cover tinyASR declining to start and falling back to an already-ready Apple STT provider, plus the case where Apple is unavailable. Both use the injected capture backend. | Capture fallback has no coverage or policy on main. Define eligible reasons and the expected behavior when both capture backends fail before locking in tests. |
| Teardown | Mock tests cover normal stop, consumer cancellation, stream end, provider and PCM errors, discontinuity, generation fencing, retry, and analyzer cancellation ownership. The live ScreenCaptureKit adapter stops the stream, removes audio output, closes the bridge and finishes events. | The mocks cannot establish native resource ownership, rollback after partial tap startup, cleanup on native stop failures, or the safety of callbacks racing with resource disposal. |

Baseline references: [production wiring](../InterviewHelperApp/Sources/InterviewHelperApp/AppDelegate.swift), [capture service](../InterviewHelperApp/Sources/InterviewHelperApp/Audio/SystemAudioService.swift), [stream error mapping](../InterviewHelperApp/Sources/InterviewHelperApp/Audio/AudioInputBridge.swift), [mock suite](../InterviewHelperApp/Tests/InterviewHelperAppTests/SystemAudioTests.swift), [macOS CI](../.github/workflows/macos.yml).

## Proposed automated cases

Exercise the production selector with recording backend factories. Exercise the tap adapter with an injected native API that records acquired handles, returns controlled failures, and can hold startup or callbacks at deterministic boundaries.

| Priority | Scenario | Assertions |
| --- | --- | --- |
| P0 | Production start with tap available. Repeat with tap unavailable under the supported compatibility policy. | Exactly the expected backend checks permission and starts once. The other backend makes zero permission and start calls. Repeat with each STT selection to verify capture selection is independent of transcription selection. |
| P0 | Tap precheck denied, first prompt rejected, or denial reported during native start. | Precheck denial skips the request. Prompt rejection makes one request. Assert terminal `.failed(.denied(.systemAudio))`, stream completion, and zero alternate backend calls under the proposed terminal-denial policy. Before native start, denial also prevents STT preparation. After partial startup, assert all acquired handles are released. |
| P0 | Tap fails with an explicitly eligible fallback reason and ScreenCaptureKit succeeds. Repeat with ScreenCaptureKit permission denied or startup failing. | Tap rollback finishes before alternate permission or startup work. Alternate backend is attempted once through its own permission flow. Success emits one listening state and forwards only alternate PCM. Double failure emits one terminal failure with recovery guidance appropriate to the final failure. |
| P0 | Fail each tap startup step in turn, including aggregate creation, callback registration, and device start. | Release only acquired resources, exactly once and in dependency order. On successful start, stop I/O before destroying its callback registration, then destroy the aggregate device before its tap. A fresh generation can start after rollback. |
| P0 | Race stop, consumer cancellation, revocation and a late callback. Also inject a cleanup error. | One teardown owns the native handles. Independent cleanup steps are attempted despite errors, callbacks and PCM delivery are fenced, and the event stream terminates once. Assert release for successful cleanup calls and verify the defined handling for a native resource whose release fails. |
| P1 | Stop or supersede a session while its permission request, startup, or fallback is suspended. Resume the old operation after the stop or newer start. | No stale fallback, listening or PCM delivery. Any session returned late is stopped exactly once, and stale cleanup cannot stop the current capture. |

## Packaged-app checks on macOS

- On a clean permission state, test tap denial, grant and recovery in System Settings. Verify the displayed guidance, the actual OS prompt, and whether recovery requires relaunch. Test revocation while running where the OS permits it, and otherwise verify the next start.
- Exercise the compatibility path on a supported Mac where tap selection is unavailable, if the migration supports one. Check its own permission prompt and confirm there is no second prompt following tap denial.
- Play a synthetic signal from another app while checking that microphone input and the app's own playback are excluded as required. Repeat start and stop, then verify native resources are released and capture resumes on a fresh start. Use synthetic material throughout.
