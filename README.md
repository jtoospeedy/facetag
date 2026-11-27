# FaceTag

A personal iOS app for **Meta Ray-Ban Display** glasses. Friends who have agreed to it (fewer than 10) enroll once. After that, when the wearer looks at them, their name and a match score appear next to their face on the in-lens display.

- Personal use only. Never distributed. Runs in Meta's Developer Mode.
- All ML runs on the phone. The only network traffic is the glasses link from Meta's Wearables Device Access Toolkit (DAT). Meta analytics are turned off (`MWDAT > Analytics > OptOut = YES`).
- Camera frames are never saved. Only names, face embeddings (numeric templates) and consent records are stored, in the Keychain on this device.

Gate status is in `GATES.md`, maintained by the lead. Choices made during the build are in `DECISIONS.md`, and the owner's Phase 0 answers are in `docs/PHASE0.md`.

## Prerequisites

| What | Version |
|---|---|
| Xcode | 26.4 or newer (built with 26.5) |
| XcodeGen | 2.48+ (`brew install xcodegen`). Only needed to regenerate the project |
| iPhone | iOS 17.2+ (tested target: iPhone 17 Pro Max, iOS 26) |
| Apple Developer account | Team `5DJALF3W7A`. A free Personal Team builds and installs everything except the glasses camera stream. The stream needs a **paid** Apple Developer Program team (see *Signing tiers*) |
| Glasses | Meta Ray-Ban Display, latest firmware |
| Meta AI app | Latest, with Developer Mode on (see below) |

## Repository layout

```
project.yml              XcodeGen spec (source of truth for the Xcode project)
FaceTag.xcodeproj        Generated from project.yml and committed
Config/                  Base.xcconfig + Secrets.example.xcconfig
App/FaceTag/             SwiftUI app: composition root, screens, latency HUD, Info.plist, entitlements
Sources/
  FaceTagCore/           Shared value types and protocols (FrameSource, MotionSource, OverlayRenderer, …). No MWDAT
  LatencyKit/            LatencyTracker: OSSignposter intervals + rolling p50/p95
  FacePipelineKit/       FacePipeline: detection → alignment → embedding → match (Vision + Core ML)
  EnrollmentKit/         EnrollmentStore: Keychain storage, consent records, wipe
  DATIntegration/        DATSessionManager (glasses session, camera, motion, display) + FOVCalibration
  OverlayKit/            DisplayRenderer: draws faces on the in-lens display
Tests/<Module>Tests/     Swift Testing suites, one per module
```

The module boundaries are compile-time boundaries, because each module is its own framework. Only `DATIntegration` and `OverlayKit` import the Meta SDK, so the camera source and the display renderer can be swapped out through the `FaceTagCore` protocols.

## Setup

### 0. Face model (not included)

The embedding model isn't in this repo. FaceTag uses InsightFace's MobileFaceNet (`w600k_mbf`), and InsightFace licenses its pretrained models for non-commercial research use only, so it isn't redistributed here. Generate it locally with `tools/model-conversion`: its README shows how to download InsightFace's official `buffalo_s.zip`, and `convert.py` checks the SHA-256 and writes `Sources/FacePipelineKit/Model/MobileFaceNet.mlpackage`.

### 1. Meta credentials (optional with Developer Mode)

```sh
cp Config/Secrets.example.xcconfig Config/Secrets.xcconfig   # gitignored
```

Leave `META_APP_ID = 0` to stay in Developer Mode, where the SDK skips attestation. To use real values, copy **MetaAppID** and **ClientToken** from wearables.developer.meta.com → your project → **Configuration**.

### 2. Signing tiers (Personal vs. Paid)

The glasses camera stream runs over Wi-Fi, and that needs the **Hotspot Configuration** and **Access Wi-Fi Information** entitlements. **Free Personal Teams cannot sign either of them.** Xcode stops with *"Personal development teams … do not support the Hotspot and Access Wi-Fi Information capabilities."*

`FACETAG_SIGNING_TIER` picks the entitlements file:

| Tier | File | What works |
|---|---|---|
| `Personal` (default) | `App/FaceTag/FaceTag-Personal.entitlements` | Builds and installs with a free team. Registration, the glasses display and motion all use Bluetooth LE. The glasses camera streams over **Bluetooth Classic** (`FACETAG_BT_CLASSIC = YES`, the default; about 504×896); the Wi-Fi camera link isn't available. Free-team installs expire after **7 days** (reinstall from Xcode), and a free team can have at most 3 sideloaded apps at once. |
| `Paid` | `App/FaceTag/FaceTag-Paid.entitlements` | Everything, including the Wi-Fi camera stream. |

To switch to Paid, once your team is in the Apple Developer Program, add `FACETAG_SIGNING_TIER = Paid` to `Config/Secrets.xcconfig`. No code changes are needed.

### 3. Regenerate the project (only after editing project.yml)

```sh
xcodegen generate
```

### 4. Build

```sh
# Device build (the deliverable command)
xcodebuild -scheme FaceTag -destination 'generic/platform=iOS' -allowProvisioningUpdates build

# Simulator build + all tests
xcodebuild test -scheme FaceTag -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5'
```

### Real-face tests (private fixtures)

Several tests use private photos of the enrolled people. Put them in `Tests/Fixtures/Private/<Name>/*.jpeg`, with about 10 per person, for at least two people. The folder is gitignored and is copied into the `FacePipelineKitTests` bundle only, never into the app. Without it, those tests are skipped.

**Run these tests on the iPhone or on "My Mac (Designed for iPad)", not the Simulator.** On the iOS 26.5 Simulator, Vision's landmark detector returns wrong points, so the Simulator skips these suites and logs the reason.

```sh
# On the iPhone (unlocked, connected)
xcodebuild test -scheme FaceTag -destination 'id=<iPhone UDID>' -allowProvisioningUpdates
```

On-device test runs install the test bundle, which includes the photos, inside the app on the phone. Afterwards, reinstall the plain app build to remove them:

```sh
xcrun devicectl device uninstall app --device <device-id> com.jordanlee.facetag
xcrun devicectl device install app --device <device-id> <DerivedData>/Build/Products/Debug-iphoneos/FaceTag.app
```

To install on the phone (connected over USB, or paired over Wi-Fi):

```sh
xcodebuild -scheme FaceTag -destination 'platform=iOS,name=<your iPhone>' -allowProvisioningUpdates build
xcrun devicectl device install app --device <device-id> <DerivedData>/Build/Products/Debug-iphoneos/FaceTag.app
```

### Latency runs (hardware)

`tools/latency/hw-run.sh` installs the Debug app on the connected iPhone and starts a live session hands-free (`-FaceTagAutoStart`). It records Instruments, then prints per-stage p50/p95, display sends per 10-second window, felt latency and the frame-drop check. See `tools/latency/README.md`.

```sh
tools/latency/hw-run.sh --udid <iPhone UDID> --build --kind glassesCamera --seconds 90
```

## Developer Mode setup (Meta AI app)

1. **Put the glasses on.** Meta requires this before the next steps.
2. In the Meta AI app, open **Settings → App Info** and tap the **App version** number **5 times**.
3. Turn on **Developer Mode** and tap **Enable** to confirm.
4. Tap the button that appears to **install the toolkit on the glasses** (Display needs it). Keep the Meta AI app open for 5–10 seconds while it installs. iOS may ask to join a Wi-Fi network; allow it.
5. Open FaceTag and tap **Register with Meta AI**. Meta AI opens, asks you to approve, then returns to FaceTag. FaceTag then shows up under **Meta AI → App connections → Developer mode apps**.

## Using FaceTag

### Enrollment flow

Use the **Enroll** tab. **Consent always comes first.** No capture or photo import starts until the person being enrolled has done the consent step themselves.

1. **Consent.** Hand the phone to the person. They read the consent statement (versioned; its SHA-256 is stored), type **their own name**, and tap **I consent**. Before that tap, you may fill in a shorter **name on the glasses** (e.g. first name); it defaults to the typed name and is locked after consent.
2. **Face templates**, from one of:
   - **Capture live.** Needs a running live session (Live tab → Start). FaceTag takes 5 frames that pass the enrollment quality gate (capture quality ≥ 0.5, face ≥ 96 px, |yaw| ≤ 25°, |roll| ≤ 20°, sharp), at least 300 ms apart, from whatever the live source is (glasses camera on the Bluetooth Classic build, or the iPhone camera). The person looks at the camera from about 1 m and holds still. It stops after 30 s with whatever it has.
   - **Choose photos** (photo library) or **Import photos from Files** (e.g. AirDropped). Pick 3–9 clear photos of just this person, facing the camera. For each photo, FaceTag finds the face on the whole photo, rejects it if it has no face or a second face of similar size, then crops a close-up (face about 35% of the frame width, like standing about 1 m away) from the full-resolution photo. The close-up must pass the **photo-import gate**: capture quality ≥ 0.3, face ≥ 96 px, |yaw| ≤ 25°, |roll| ≤ 20°, sharpness ≥ the blur floor. Each photo is listed as usable or not usable, with the reason.
3. **Review and save.** At least 3 usable captures are needed; if more pass, the best 5 by capture quality are kept. If the captures look like someone already enrolled (mean best score ≥ 0.6), FaceTag asks whether to add them to that person or cancel.
4. **Saved.** The live session recognises the person immediately; no restart is needed.

**Photos and frames are processed in memory only.** They are never written to disk and are dropped as soon as their embedding is computed. Only the 3–5 embeddings and the consent record are stored.

**Example: enrolling Riley from her photos.**
1. AirDrop her photos to the iPhone (save them to Photos or Files), or pick them from Photos if they're already there.
2. FaceTag → **Enroll**. Give Riley the phone. She reads the statement, types her name, and taps **I consent**.
3. Tap **Choose 3–9 photos** (or **Import photos from Files**) and select her photos.
4. Check the list (turned or tilted shots are rejected), then tap **Save Riley**.
5. **People** now lists her. Start (or keep running) the live session; when the glasses see her, the label reads "Riley 0.xx", or "?" if the score is under the threshold.

### FOV calibration procedure

The **Calibrate** tab maps the glasses camera onto the in-lens display, so the marker sits on the face you see. The pieces are:

- **UI:** `App/FaceTag/Views/CalibrateView.swift`.
- **State machine:** `CalibrationFlow` in `Sources/DATIntegration/FOVCalibrationFlow.swift`.
- **Side effects:** `App/FaceTag/CalibrationSession.swift`.

Every value is a named field of `FOVCalibration`. The constants in `FOVCalibration.swift` are the fallback (**Uncalibrated**: the whole camera view squeezed into the display). A measured runtime override is saved by `FOVCalibrationStore` in UserDefaults. It holds geometry only, plus when and how well each step was measured (`CalibrationMeasurements`). **No frames, photos or faces are ever stored.** **Reset to uncalibrated** deletes the override. A saved step applies to the running overlay at once, with no restart.

**Before you start:**
- Start the Live tab with **Glasses camera** and wear the glasses.
- With the iPhone camera, the tab explains why there's nothing to calibrate and disables every step. The phone isn't head-mounted, so there's no fixed camera-to-display geometry.
- You need one person's face (or a photo of a face on a screen or paper) about 1–2 m away. Keep everyone else out of view.
- Do the steps in order **A → B → C**. C needs B: px/rad is measured in display pixels.

**A · Camera crop (stream ↔ photo).** This measures how much of the full photo's field of view the stream shows. The stream is horizontally cropped.

1. Look at a detailed, well-lit, still scene, like a bookshelf, not a blank wall.
2. Hold still for about 2 s and tap **Measure camera crop**.
3. FaceTag grabs the current frame, takes one in-stream photo (`Stream.capturePhoto`), and registers the two with Vision (`VNHomographicImageRegistrationRequest`). The result is `streamToPhoto`.
4. The tab shows **Width shown** and **Height shown**: the fraction of the photo the stream covers. Expect width under 100% and height about 100%.
5. A failure ("homography has rotation/perspective…" or "scale…") means the scene moved or had too little detail. Retry on a busier scene.

**B · Display mapping (5 points).** This measures `streamToDisplay`.

1. Tap **Start 5-point routine**. The live overlay pauses and the glasses show a **crosshair**. It's placed with exactly the live marker's layout code, so any offset in how the glasses lay out icons is absorbed.
2. For each point (centre, then top-left, top-right, bottom-left, bottom-right; display px (300,300), (130,130), (470,130), (130,470), (470,470)):
   1. Turn your **head**, not your eyes, until the crosshair sits on the **centre of the face**.
   2. Hold still and tap **Capture point N**.
   3. FaceTag averages the detected face centre over 0.5 s. It needs at least 4 single-face detections that stay within 2.5% of the frame width (about 13 px at 504 wide).
   4. If two faces are in view, the face is lost, or you moved, the point is rejected with the reason. Just capture again.
3. After the fifth point FaceTag fits `display = stream × scale + offset` by least squares, with a uniform scale unless per-axis scales cut the error by more than 30%. It shows the **RMS error** and **worst point**, with each point's error next to it.
4. **Pass:** RMS ≤ 15 display px and worst point ≤ 30 px. The marker is about 48 px, so that keeps it on the face. If it fails, tap **Redo** on the point with the largest error and capture it again.
5. **Save display mapping** stores it and resumes the overlay; **Cancel** resumes it without saving.

**C · Head motion (gyro axes, px/rad, clock offset).**

1. Keep the one face in view and tap **Record head motion**.
2. For about 6 s, slowly turn your head **left ↔ right** a couple of times, then **up ↕ down** a couple of times.
3. FaceTag pairs the integrated gyro rotation over each 0.2 s window with how far the face moved on the display (`GyroAxisSolver`). From that it gets which gyro axis and sign drive each display axis, and the **display px per radian**.
4. It also finds the **motion clock offset** by correlating the gyro rate with the face's on-display velocity over ±300 ms (`MotionClockOffsetSolver`), then re-fits with that offset.
5. **Pass:** both R² ≥ 0.8; the solver rejects anything less. If the clock correlation is too weak, the offset is kept and shown as "not measurable".
6. A rejection like "not enough head motion", or "only N single-face detections", means move a little more, or keep the face in view.
7. **Save head-motion calibration** to apply it. With a good calibration, turning your head right moves the marker left, staying on the face between detections.

**When to recalibrate:**
- After switching the camera link (Bluetooth Classic ↔ Wi-Fi/Paid), because the crop can differ.
- If the glasses sit differently on your face.
- If markers drift off faces.

Changes in frame size alone don't need recalibrating. Mappings are stored with the stream size they were measured at (`referenceStreamSize`) and rescaled to the delivered size, for example when the SDK lowers 504×896 to 360×640 mid-session. A resolution change during step B rescales the points already captured.

**In the log:** each step writes `FACETAG-CALIB|…` lines to the console and the unified log (`com.jordanlee.facetag`, category `Live`), so they also show up in an Instruments Logging trace. The lines are:
- `crop|saved|hCoverage=…`
- `display|captured|index=…|stream=…|jitter=…`
- `display|fit|rms=…|max=…|acceptable=yes`
- `motion|fit|hAxis=…|hSign=…|pxPerRad=…|r2=…|offsetMs=…|corr=…`
- `…|saved`

### Data storage and wipe

Each person is one Keychain item (service `com.jordanlee.facetag.enrollment`), `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, never synced to iCloud and never migrated to another device. It holds their name, 3–5 L2-normalized 512-d embeddings and their consent record: typed name, time, statement version and SHA-256, and how many captures were kept. **No photo or camera frame is ever stored.**

The **People** tab lists everyone with their template count, enrollment date and consent record.
- **Delete one person:** swipe left on them → **Delete**. Face ID (or the passcode) is required. Their templates and consent record are removed.
- **Wipe all:** tap **Wipe all** → confirm. Face ID or the passcode is required. Every person, every template and the whole consent log are deleted.

Both take effect in a running live session immediately. Recognition itself never asks for Face ID.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Registration finishes but the glasses never connect, or the stream stays in "waiting for device" | Developer Mode is off. **It switches itself off after glasses firmware updates.** Re-enable it (steps above) and reinstall the toolkit on the glasses. |
| Another DAT app stopped working after FaceTag registered (or the reverse) | **Developer Mode allows only one third-party app to be registered at a time.** Registering FaceTag replaces whichever app was registered. To switch back: in FaceTag, use **Debug → Unregister from Meta AI**, or remove it under Meta AI → App connections → Developer mode apps. Then register the other app from inside that app. Reverse the steps to come back. |
| The camera stream suddenly freezes | **A single tap on the glasses touchpad pauses the stream** (a known SDK issue). Tap again to resume. FaceTag has no touchpad controls, so avoid touching it. |
| The stream dies when you switch apps or lock the phone | **Keep FaceTag in the foreground.** Backgrounding kills the stream. Instead of locking the phone, tap **Live → Dim screen (keep alive)**. That blacks out the screen at minimum brightness, keeps the phone awake and pauses the phone preview. A faint line shows the stream fps and faces in view. Tap or swipe to wake. Leaving the app restores the brightness. |
| Registration fails immediately | The Meta AI app needs internet access to register. FaceTag itself never uses the network. |
| `StreamError.deviceNotConnected` | **Personal tier:** expected. The glasses camera streams only over Wi-Fi, which needs entitlements a free team can't sign, so FaceTag uses the iPhone camera (frame source *iPhone camera*). **Paid tier:** Local Network permission was denied, or the phone did not join the glasses' Wi-Fi. Allow both in iOS Settings → FaceTag. |
| Glasses camera on a free (Personal) team: **Bluetooth Classic mode** | **Verified 2026-11-25 on the owner's Ray-Ban Display, and now the Personal-tier default** (`FACETAG_BT_CLASSIC = YES` in `Config/Base.xcconfig`). The glasses camera streamed at 504×896, lowered by the SDK to 360×640 mid-session, with no Wi-Fi prompt. Public reports agree (DAT GitHub discussions #284 and #297, issue #376). The Info.plist keys decide which link the SDK uses, so a build declares exactly one set. Set `FACETAG_BT_CLASSIC = NO` (in `Config/Secrets.xcconfig` or on the `xcodebuild` command line) to use the iPhone camera instead. On the Personal tier this **adds** `external-accessory` to `UIBackgroundModes` and `UISupportedExternalAccessoryProtocols = [com.meta.ar.wearable]`, and **removes** `NSLocalNetworkUsageDescription` and `NSBonjourServices`; there are no Wi-Fi entitlements on Personal. The default frame source becomes *Glasses camera*. FaceTag asks for `.medium` (504×896) at 15 fps on this link, because `.high` is reported to fall back to about that within 15–25 s. Expect a lower resolution and a variable frame rate; the phone stays on your home Wi-Fi. **If it fails** you'll see about 30 s in `waitingForDevice`, then `StreamError.deviceNotConnected`. Check the SDK log at `MetaWearablesDAT/Logs/MetaWearablesDAT.log` in the app container (Xcode → Devices and Simulators → FaceTag → Download Container). The App Store would ask for an MFi PPID for these keys, which doesn't matter for a never-distributed app. With `NO`, the plist is the Wi-Fi set and the Personal tier uses the iPhone camera. |
| Glasses display shows nothing | In Debug, tap **Send test card**. If it doesn't appear, check the Display status: *failed* usually means the toolkit on the glasses needs installing or updating (Meta AI → Developer Mode → install), and FaceTag opens the update screen automatically when the SDK asks for it. |
| Motion status *unavailable* | Motion is experimental. If it won't attach under Developer Mode, the overlay still works and moves only on tracker prediction between detections. |
| The device build fails on provisioning | Sign in to Xcode → Settings → Accounts with the team `5DJALF3W7A` account. If the error names Hotspot or Access Wi-Fi Information, the team is a free Personal Team, so keep `FACETAG_SIGNING_TIER = Personal` (see *Signing tiers*). |
| The app stops launching after a week | Free Personal Team provisioning profiles expire after 7 days. Rebuild and reinstall from Xcode. |
