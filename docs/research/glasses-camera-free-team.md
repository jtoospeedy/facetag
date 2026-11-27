# Getting the glasses camera on a free Apple Personal Team

Research done 2026-11-25 for this question: how can FaceTag get the Ray-Ban Display **camera stream** without using the iPhone camera, and without paying for the Apple Developer Program?

**Short answer:** use DAT's **Bluetooth Classic** camera link. It needs two Info.plist entries and no entitlement, so a free Personal Team can sign it. Others report it working on Ray-Ban Display with a free team. **Verified on our hardware 2026-11-25** (Gate 3): the glasses camera streamed over Bluetooth Classic with the free team at 504×896, later lowered by the SDK to 360×640, and the in-lens overlay tracked a real face. `FACETAG_BT_CLASSIC = YES` is now the Personal-tier default.

The trade-off: Bluetooth Classic is lower quality than Wi-Fi. Reports give about **504×896** at a variable frame rate, against a steady 720×1280 over Wi-Fi. In return, the phone stays on its normal Wi-Fi network.

## Options, ranked

| # | Option | Glasses camera? | Cost | Effort | Confidence |
|---|---|---|---|---|---|
| 1 | **Bluetooth Classic link**: add `external-accessory` to `UIBackgroundModes` and `UISupportedExternalAccessoryProtocols = [com.meta.ar.wearable]`, and remove the Wi-Fi keys | Yes, live, about 504×896 | $0 | Plist change (`FACETAG_BT_CLASSIC`) | High (others' reports; unverified here) |
| 2 | Paid Apple Developer Program plus the Wi-Fi link | Yes, 720p | $99/yr | Low (`FACETAG_SIGNING_TIER = Paid`) | High |
| 3 | Join an organization's paid team that you genuinely belong to (employer, or a school with a fee waiver) | Yes, Wi-Fi | $0 to you | Medium | Medium |
| 4 | Cheap Android phone as the glasses companion, relaying to iOS | Yes | Phone hardware only | High (new Kotlin app plus a relay) | Medium |
| 5 | Record on the glasses and import via the Meta AI app | Recorded clips only, not live | $0 | Low | High |
| — | Not viable | — | — | — | — |

The non-viable options:
- **Joining the glasses' Wi-Fi by hand:** the SDK joins the network itself, with per-session credentials.
- **Wi-Fi Aware:** not supported in DAT 1.0.x for third-party apps, and it needs an Apple entitlement.
- **AltStore / SideStore:** same free provisioning, so same limits.
- **Apple fee waiver:** organizations only, not individuals.
- **iOS Developer University Program:** discontinued in May 2024.
- **Meta Web Apps:** no camera access.

## Evidence

**Meta's documentation:**
- The SDK's `AGENTS.md` describes "the optional Bluetooth Classic path", enabled by `external-accessory` and `com.meta.ar.wearable`. Its App Review / MFi PPID warning only matters for App Store distribution, which FaceTag never does.
- The v1.1 streaming guide says resolution and frame rate are "constrained by the Bluetooth Classic connection".

**GitHub reports** (public, not verified by us):
- [Discussion #284](https://github.com/meta/meta-wearables-dat-ios/discussions/284): a developer reports camera streaming "works on a **free personal team** without the Hotspot / Wi-Fi-info entitlements", verified on Ray-Ban Display, DAT 0.9.0, iOS 26.6. A responder who appears to be Meta staff says the same; the affiliation isn't shown on GitHub.
- [Issue #376](https://github.com/meta/meta-wearables-dat-ios/issues/376) (Ray-Ban Display, DAT 1.0.1): the declared Info.plist keys decide which link the SDK uses for the camera, so declare one set at a time. A 10-minute Bluetooth Classic stream with 0 errors is reported.
- [Discussion #297](https://github.com/meta/meta-wearables-dat-ios/discussions/297): with both key sets present, Bluetooth Classic won.
- Issues [#363](https://github.com/meta/meta-wearables-dat-ios/issues/363) and [#381](https://github.com/meta/meta-wearables-dat-ios/issues/381) cover photos and Display video playback during a Bluetooth Classic stream.

**Apple:**
- [Capabilities table](https://developer.apple.com/support/app-capabilities/): Hotspot Configuration and Access Wi-Fi Information are paid-membership only.
- [Fee waiver](https://developer.apple.com/support/membership-fee-waiver/): for organizations, not individuals.
- [University Program notice](https://developer.apple.com/support/university/): discontinued.

## The experiment (Gate 3 hardware session)

1. Build with `FACETAG_BT_CLASSIC = YES` (Personal tier). That build adds `external-accessory` and `com.meta.ar.wearable` and leaves out `NSLocalNetworkUsageDescription` and `NSBonjourServices`.
2. Check the built app with `plutil -p FaceTag.app/Info.plist` and `codesign -d --entitlements :- FaceTag.app`.
3. Power-cycle the glasses. Confirm they're connected in iOS Settings → Bluetooth, and that Meta AI Developer Mode is on.
4. Start the session, then the camera at `.medium`, 15 fps, `.raw`.
5. **Success:** no "Join Wi-Fi Network" prompt, the stream reaches `.streaming` within seconds, and frames are about 504×896.
6. **Failure:** about 30 s in `waitingForDevice`, then `deviceNotConnected`. Check `MetaWearablesDAT/Logs/MetaWearablesDAT.log` in the app container for "link unavailable", "falling back" or "must contain".

## Terms

Bluetooth Classic is a documented SDK path, so using it isn't circumvention. Avoid undocumented SDK settings. Meta's Developer Terms restrict reverse engineering of the SDK. The research for this note inspected the SDK's linked frameworks and symbol and string tables, and did one small disassembly. Its conclusions rest on the public documentation and reports above, and no further binary analysis is planned. Free provisioning profiles expire every 7 days, so reinstall weekly.
