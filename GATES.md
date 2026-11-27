# Gate reports

Status of each milestone gate. **Verified** means it was run and observed in this environment. **UNVERIFIED** means it was not run, with the reason and what is missing.

## Gate 1 — Skeleton builds (2026-11-24)

| Check | Result | How it was checked |
|---|---|---|
| Project generation | Verified | `xcodegen generate` (XcodeGen 2.48.0) |
| Signed device build, Personal tier | Verified, 0 warnings | `xcodebuild -scheme FaceTag -destination 'generic/platform=iOS' -allowProvisioningUpdates build`. `codesign` shows team `5DJALF3W7A`; entitlements are only `keychain-access-groups` |
| Signed device build, Paid tier | UNVERIFIED: team `5DJALF3W7A` is a free Personal Team, which Xcode refuses for Hotspot Configuration and Access Wi-Fi Information. Needs an Apple Developer Program membership | Same command with `FACETAG_SIGNING_TIER = Paid` |
| Simulator build | Verified | `xcodebuild … -destination 'platform=iOS Simulator,id=…' build` |
| App launches | Verified on the iPhone 17 Pro Simulator (iOS 26.5): process running, no crash report, "Connect glasses" screen rendered | `simctl install` / `simctl launch` / `simctl io screenshot` |
| Modules compile | Verified: FaceTagCore, LatencyKit, FacePipelineKit, EnrollmentKit, DATIntegration, OverlayKit, FaceTag app | Covered by the builds above |
| Unit tests (6 targets) | Verified: **52/52 passed**, 0 failed, 0 skipped. FaceTagCoreTests 23, LatencyKitTests 10, FacePipelineKitTests 4, EnrollmentKitTests 5, DATIntegrationTests 7, OverlayKitTests 3 | `xcodebuild test -scheme FaceTag -destination 'platform=iOS Simulator,id=…'` on the iPhone 17 Pro Simulator, iOS 26.5 (counts from the xcresult bundle) |
| Install and launch on the iPhone | Verified 2026-11-24: Personal-tier signed build for iPhone 17 Pro Max (iOS 26.6.2) installed and launched; process running (pid 607). Needed one-time owner steps: iOS Developer Mode on, and trusting the Apple Development profile | `xcodebuild -destination 'id=<udid>' -allowProvisioningUpdates -allowProvisioningDeviceRegistration build`, `devicectl device install app`, `devicectl device process launch` |

### Implemented for real at Gate 1
- `FaceTagCore`: `FaceBox` (IoU, centre distance), `FaceEmbedding` (L2 normalization, cosine), `MatchResult` (label "Name 0.72" or "?"), `QualityGate`, the Phase 0 constants, `MonotonicTime`, `LatestValueSlot` (one pending value, newest wins, counts drops), `NotImplementedYet`.
- `LatencyKit`: `LatencyTracker` (an OSSignposter interval per stage, rolling p50/p95 over 300 samples) and `RollingPercentiles`. The SwiftUI HUD lives in the app.
- App shell: `Wearables.configure()`, the `metaWearablesAction` URL handler, registration and unregistration, and Live/Enroll/People/Calibrate/Debug screens.
- Signing tiers: `FACETAG_SIGNING_TIER` = `Personal` (default) or `Paid`.

### Stubs, by the gate that delivers them
Each stub carries a `// GATE-n` comment and throws `NotImplementedYet` or returns empty. None of them fakes success.
- **Gate 2:** `FacePipeline` headless path; `FaceDetector`, `FaceAligner`, `FaceEmbedder` (Core ML model) and `FaceMatcher`; `EnrollmentStore` Keychain CRUD; MockDeviceKit pairing and the replay harness.
- **Gate 3:** concurrent detect/embed queues, tracker integration and the embedding cache; `DATSessionManager` session/camera/display/motion; the DAT frame and motion sources; `DisplayRenderer` coalescing plus both strategies (bitmap, and icon + label with edge carets); IMU-compensated positioning. The new **`PhoneCameraFrameSource`** (owner's option 2) is also Gate 3.
- **Gate 4:** Face ID/passcode gate (`LAContext`) on delete and wipe.

### Decisions made this gate
See `DECISIONS.md`, rows dated 2026-11-24: module layout and naming, SDK URL and pin, analytics opt-out, calibration ownership via the `DisplayCoordinateMapping` protocol, tracker and IMU module placement, `LatestValueSlot`, the monotonic clock, the percentile method, uncalibrated display defaults, test hosting, MockDeviceKit linkage, the blur threshold starting value, the unregister control, no app icon, the Personal/Paid signing tiers, and the owner's option 2 + option 3 fallback.

### Environment note
The Mac's data volume reached 100% full during the first test run (281 MiB free). The run was stopped and redone. About 30 GiB is free now; Gate 2 adds a Python environment of 1–2 GB.

## Gate 2 — Pipeline headless (2026-11-25)

**Status: PASSED on the iPhone.** Detection, alignment, embedding and matching run end to end on replayed fixture frames of the two enrolled, consenting people (Jordan, Sam). Every held-out photo ranks the right person first, nobody is ever named as someone else, and at the owner's 0.6 threshold 5 of 6 held-out photos get a name; the sixth shows "?".

| Check | Result | How |
|---|---|---|
| Full suite on the iPhone 17 Pro Max (iOS 26.6.2) | Verified: **132/132 passed**, all 6 targets (FaceTagCore 23, LatencyKit 10, FacePipelineKit 69, EnrollmentKit 20, DATIntegration 7, OverlayKit 3), real-face suites included | `xcodebuild test -destination 'id=<udid>' -allowProvisioningUpdates` |
| Full suite on the iPhone 17 Pro Simulator (iOS 26.5) | Verified: passes; the 9 real-face tests are skipped with a reason (Vision landmarks are broken on the Simulator) | `xcodebuild test -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5'` |
| Signed `generic/platform=iOS` build (Personal tier) | Verified: succeeds, no compiler warnings; the app holds `MobileFaceNet.mlmodelc`, 0 JPEGs, no test bundles | `xcodebuild -destination 'generic/platform=iOS' -allowProvisioningUpdates build` |
| Detection on the 20 fixture photos | Verified (device and Mac): 20/20 found a face; 14/20 pass the recognition gate. The 6 rejections are genuine pose failures (yaw beyond 25°, or roll) | `RealFaceTests` |
| Model parity | Verified: Core ML int8 vs. the original ONNX, cosine ≥ 0.995 on 40 inputs | `tools/model-conversion/convert.py` |
| Identification (rank-1) | Verified: **6/6** held-out photos (Jordan 4, Sam 2) score highest against their own template | `Gate2PipelineTests` |
| Named at threshold 0.60, margin 0.08 | Verified: **5/6** named correctly, **1/6 "?"** (Jordan/IMG_5946, three people in frame, 0.542). **0 wrong names** | `Gate2PipelineTests` |
| Wrong names at any threshold 0.35–0.60 | Verified: 0. Highest cross-person score on a held-out photo: 0.204 | Sweep in `Gate2PipelineTests` |
| Pose-rejected subjects and bystander faces | Verified: 6 rejected subjects and 2 bystander faces, none named | `Gate2PipelineTests` |
| Keychain store on a real device | Verified: 20/20 EnrollmentKit tests on the iPhone (device-only, never synced, wipe-all leaves 0 items) | app-hosted `EnrollmentKitTests` |

**Threshold sweep, held-out photos (n = 6), margin 0.08:**

| Threshold | Named correctly | "?" | Wrong |
|---|---|---|---|
| 0.35–0.50 | 6 | 0 | 0 |
| 0.55 | 5 | 1 | 0 |
| **0.60 (configured)** | **5** | **1** | **0** |

Stage latency on the iPhone, headless, no glasses: see `LATENCY.md`.

### Open items carried forward
- **Enrollment gate:** the 0.5 capture-quality floor rejects most fixture close-ups (Jordan 2 of 5, Sam 1 of 3 pass). Revisit at Gate 4 on real enrollment frames.
- **Blur floor (75):** tuned on downscaled phone photos. Re-tune on real stream frames at Gate 3.
- **Frame orientation:** the `.up` assumption for stream frames needs checking at Gate 3.
- **Test-host teardown:** once, after a suite had passed, the test host aborted at exit with `libc++abi … mutex lock failed`. Not root-caused; probably a library's background thread during process teardown. Tests were unaffected. For qa-latency at Gate 3.
- **Simulator Vision bug:** real-face tests must run on a device or on "My Mac (Designed for iPad)".

### Decisions made this gate
See `DECISIONS.md`, rows dated 2026-11-24 (vision-pipeline and ml-matching) and 2026-11-25 (lead integration).

## Gate 3: Glasses integration (2026-11-25)

**Status: PASSED on hardware (owner-observed), with the latency target not met at p95.** On the owner's iPhone 17 Pro Max and Meta Ray-Ban Display, with the free Personal Team, a detection box (icon-and-label marker plus "?") tracked a real face on the in-lens display. It worked with the iPhone camera (Part 2) and with the **glasses camera over Bluetooth Classic** (Part 3), and the owner reported that everything worked. Per-stage p50/p95 came from Instruments (Logging template, os_signpost intervals); see `LATENCY.md`.

| Check | Result | How |
|---|---|---|
| Registration with Meta AI, session, Display, Motion on real glasses | Verified, owner-observed | Live screen; the session reached started and the display attached |
| Glasses camera stream on a **free** Personal Team | **Verified**: Bluetooth Classic link at 504×896, lowered by the SDK to 360×640 after about 90 s; no Wi-Fi prompt | `FACETAG_BT_CLASSIC=YES` build (now the default); `FACETAG-STATS` frame size in the unified log |
| Box tracks a real face in the lens (glasses camera) | **Verified, owner-observed** ("everything worked") | Part 3; detection about 13 per second; 482 display sends in 90 s |
| Box tracks a face in the lens (iPhone camera) | Verified, owner-observed | Part 2 |
| Overlay sitting exactly on the face as seen through the lens | **UNVERIFIED**: FOV calibration not run yet (uncalibrated aspect-fit mapping) | Gate 4 calibration routine |
| IMU compensation direction and magnitude | **UNVERIFIED**: active on the glasses camera with guessed axes and px/rad; not separately judged | Gate 4 calibration (gyro solver) |
| Instruments p50/p95 per stage | Verified for both runs | `xctrace record --template Logging --attach FaceTag`; signpost export |
| Frame-drop discipline on hardware | Verified: at most 1 pending frame; in = detected + dropped (e.g. 1317 = 1138 + 179) | `liveCounters()` in FACETAG-STATS |
| Overlay rebuilt when the SDK lowers resolution | Verified: 504×896 → 360×640 rebuilt the overlay (`imu=true`) | `FACETAG-LIVE|overlay` log line |
| Felt latency under 150 ms | **Not met at p95.** Box: p50 about 146–192 ms, p95 about 356–420 ms (glasses camera). The display send over BLE dominates (p50 66 ms, p95 239 ms, max 1.3 s) | In-app felt tracker (frame arrival → send completed), recovered from the unified log |
| Strategy comparison | Icon+label send about 55 ms p50 (up to 12 per second); bitmap about 240 ms p50 (about 3.6 per second). Icon+label stays the default | Part 2, time-bucketed signposts |
| Full suite, Simulator | 251/251 passed (9 real-face tests skipped, Simulator Vision bug) | `xcodebuild test` |

### Open items carried into Gate 4
- **Latency:**
  - BLE display sends drive p95 felt latency over 150 ms.
  - Options: send only when the marker moves by at least N display px, shrink the tree, adaptive send pacing, IMU-only shifts between sends.
- **Small faces:** at 360×640 only 15 of 473 detected faces reached embedding, because faces must be at least 48 px wide.
  - Recognition works up close, about 1 m.
  - Revisit the face-size gate, or request `.medium` again when bandwidth recovers.
- **Calibration:** run the 5-point display routine and the gyro-axis solver on the glasses (Gate 4).
- **Motion source:** its `measuredHz` diagnostic reads nonsense (about 193 to 38,018 Hz). Samples arrive in bursts, so the rate must come from device timestamps.
- **Enrollment:** being built now (owner request: Riley, from photos, with her consent step).
- Raw traces: `part2.trace` and `part3.trace` are in the job scratch folder and not committed.
