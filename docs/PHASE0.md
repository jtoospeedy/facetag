# Phase 0 — Answers and SDK findings

Agreed 2026-11-24, before any code. These are the owner's answers. Decisions made later go in `/DECISIONS.md`.

## SDK facts (DAT iOS 1.1.0, read from the repo and the public `.swiftinterface` files)

- The package lives at `https://github.com/meta/meta-wearables-dat-ios` (the old `facebook/` URL redirects). Pinned to **exactly 1.1.0**. It ships dynamic XCFrameworks: `MWDATCore`, `MWDATCamera`, `MWDATDisplay`, `MWDATMotion`, `MWDATInputs`, `MWDATSpeech`, `MWDATMockDevice`, `MWDATMockDeviceTestClient`.
- Requires Xcode 26.4+, Swift 6.3+ and iOS 17.2+.
- One `DeviceSession` can carry Camera, Display and Motion at the same time (the BirdSpotter sample does this).
- The camera stream is **portrait only**: `.high` 720×1280, `.medium` 504×896, `.low` 360×640, at 2/7/15/24/30 fps, codec `.raw` or `.hvc1`. It runs over Wi-Fi, which needs the Hotspot Configuration entitlement, `NSLocalNetworkUsageDescription` and `_bonjour._tcp`. The SDK may downgrade resolution and then fps (never below 15) when bandwidth is short.
- `VideoFrame` exposes only `sampleBuffer` (`CMSampleBuffer`) and `makeUIImage()`. There is no documented relation between frame time and the motion clock.
- **Display**: `display.send(FlexBox { … })` **replaces the whole screen** over BLE. There is no absolute positioning, no width/height and no rectangle or stroke primitive. Primitives: `FlexBox` (direction, spacing, alignment, padding/EdgeInsets, background `.none`/`.card`, flexGrow/Shrink, alignSelf, onTap), `Text` (heading/body/meta, primary/secondary), `Icon` (fixed `IconName` set, including `fourCornerFrame`, `caretLeft/Right/Up/Down`, `person`), `Button`, `ButtonGroup`, `Image(image: UIImage, sizePreset: .icon/.fill)`. Names collide with SwiftUI (`Text`, `Button`, `Image`), so keep display-DSL files free of `import SwiftUI`. Send latency and maximum send rate are undocumented.
- **Motion** is experimental (beta, available in dev/beta channels only). `session.addMotion(configuration: MotionConfiguration(samplingRate: .hz60))` returns a stopped capability, then `start()`. `MotionSample` carries `timestampNs` (glasses' monotonic clock) plus optional `accelerometer` (m/s²), `gyroscope` (rad/s), `magnetometer` (µT), `orientation` (quaternion in an **undocumented reference frame**) and `source` (`.glasses`/`.neuralBand`/`.unknown`). The sample stream buffers the newest 256 samples.
- No camera FOV, intrinsics or display geometry is exposed anywhere. Meta's published hardware specs (not the SDK) give the display as about 600×600 px, about 20° FOV, right eye only.
- Analytics and crash reporting are **on** by default. Set `MWDAT > Analytics > OptOut = YES` (required by the no-network rule).
- With Developer Mode, `MetaAppID` can be empty, `0` or an unexpanded `$(META_APP_ID)`, and attestation is skipped.
- MockDeviceKit can pair `.metaRayBanDisplay`, feed an HEVC video file or the phone's camera as the glasses camera, replay motion, preview display content on the phone (`createPreviewView()`) and simulate taps.
- Known issue: a single touchpad tap pauses an active stream, and a second tap resumes it.

## Owner's answers

| # | Topic | Answer |
|---|---|---|
| 1 | Glasses | Meta Ray-Ban Display, latest firmware and Meta AI app |
| 2 | Phone | iPhone 17 Pro Max, iOS 26. App minimum iOS 17.2 |
| 3 | Apple account | Paid, Team ID `5DJALF3W7A`, automatic signing, `-allowProvisioningUpdates` |
| 4 | Bundle ID | `com.jordanlee.facetag`, URL scheme `facetag` |
| 5 | Gate 3 | Live session: owner wears the glasses, Claude records over USB. Lens-dependent results are marked "user-observed" |
| 6 | Developer Mode | Already enabled in the Meta AI app and the toolkit is installed on the glasses. If Motion will not attach, IMU compensation is UNVERIFIED and the overlay falls back to tracker prediction only |
| 7 | Credentials | Placeholders in a gitignored `Config/Secrets.xcconfig`, swapped for real values when the owner supplies them |
| 8 | App slot | FaceTag replaces whatever DAT app is registered. README documents how to switch back |
| 9 | Glasses inputs | None. Phone UI only. README warns about the touchpad tap pausing the stream |
| 10 | Box rendering | Build both, behind `DisplayRenderer`: (A) phone-rendered bitmap sent via `Image(image:)`; (B) `fourCornerFrame` icon plus `Text`, positioned with padding. Measure at Gate 3 and keep the faster one that meets 150 ms |
| 11 | Off-display faces | Arrow (`caret*`) at the nearest display edge plus the name. At most 3 faces, largest first |
| 12 | Two-tier | Send boxes on detection, then resend with labels on match. At most one send in flight; newest state wins |
| 13 | Label text | **Name + confidence on the glasses** (e.g. "Maya 0.72"), "?" for unknown |
| 14 | IMU compensation | Integrate the gyroscope at 60 Hz between detections and convert to a pixel shift with calibrated px/rad constants. The axis mapping is found at calibration. Do not use the quaternion |
| 15 | Clock sync | Phone-arrival timestamps for frames and motion, plus a tunable offset measured at Gate 3 (head-shake correlation) |
| 16 | Calibration | (1) Automatic stream↔photo crop/scale via in-stream `capturePhoto` and Vision image registration; (2) 5-point crosshair routine fit to scale and offset constants in `FOVCalibration.swift`, with a runtime override in UserDefaults |
| 17 | Model | InsightFace MobileFaceNet `w600k_mbf` (buffalo_s), 512-d, int8 weights. Weights are non-commercial/research only (personal use) |
| 18 | Tooling | XcodeGen via brew; Python venv for conversion (torch, coremltools, onnx, onnx2torch). Commit the converted model, the script and a license note. Venv and raw weights are gitignored |
| 19 | Threshold | Cosine 0.6, plus a top-1 minus top-2 margin of at least 0.08, plus a debug-only slider and score chart |
| 20 | Template | Store all 3–5 L2-normalized embeddings per person. Match = max cosine across them |
| 21 | Quality gate | `VNDetectFaceCaptureQualityRequest` ≥0.5 to enroll and ≥0.3 to recognize; face width ≥96 px to enroll and ≥48 px to recognize (stream px); \|yaw\| ≤25°, \|roll\| ≤20°; Laplacian-variance blur check |
| 22 | Stream | 720×1280 at 15 fps, `.raw` |
| 23 | Tracker | IoU ≥0.3 to associate, drop after 500 ms unseen, at most 3 tracks. Re-embed when the box moves >15 px, quality improves, or 500 ms has passed |
| 24 | Enrollment camera | Glasses camera; friend about 1 m away; auto-capture 5 quality-gated frames |
| 25 | Consent | Friend reads the statement, types their name and taps "I consent". Record: name, timestamp, statement version + SHA-256, frame count. Deleting a person deletes their record; wipe-all deletes the log |
| 26 | Storage | Keychain, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, never synced. Face ID/passcode (LocalAuthentication) required for delete and wipe-all, not for recognition |
| 27 | Phone preview | Yes, with a toggle, held in memory only. Dimmed keep-alive mode hides the preview, shows black at minimum brightness and disables the idle timer |
| 28 | Test faces | Owner supplies about 10 photos or a 10 s video each of themselves and one consenting friend, in gitignored `Tests/Fixtures/Private/`. Test bundle only, never in the app |
| 29 | Tests | Swift Testing; iPhone 17 Pro Simulator, iOS 26.5. Before Gate 3, the phone camera stands in for the glasses camera via MockDeviceKit |
| 30 | Repo | git plus a **private GitHub remote** `meta-glasses-facetag`. Subagents work on branches in worktrees; the lead merges at each gate and pushes |
| 31 | .xcodeproj | Committed. `project.yml` is the source of truth |
| 32 | Swift | Swift 6 language mode, strict concurrency complete, no linter |
| 33 | Reports | `LATENCY.md` (p50/p95 per stage, each tagged hardware/simulator/estimated) and `GATES.md`. Raw `.trace` files are gitignored |

## Owner revisions after Phase 0

- **2026-11-24, answer 3 corrected:** team `5DJALF3W7A` is a free Personal Team (found at Gate 1: the signed build refused Hotspot/Wi-Fi Info). The owner chose **option 2**: a Personal-tier build, iPhone camera as the frame source, glasses for display + motion. **Option 3** is the fallback: the phone worn as the camera, labels as edge arrows/list. The $99 Apple Developer Program, which brings back the glasses camera, stays open before Gate 3.
