# Latency report

The target is felt latency under 150 ms (owner spec). Every row says where its numbers came from:

- **hardware**: measured on the owner's iPhone.
- **hardware + glasses**: measured on the iPhone with the glasses connected.
- **not representative**: Simulator or Mac, recorded for reference only.
- **not measured**: needs hardware or code that is not ready yet.

Each stage is timed by `LatencyTracker` (OSSignposter intervals, subsystem `com.jordanlee.facetag`, category `Pipeline`). Percentiles are nearest-rank over a rolling window.

## Per stage

| Stage | p50 | p95 | n | Source | Conditions |
|---|---|---|---|---|---|
| Frame intake (glasses → phone) | — | — | — | not measured separately | The SDK gives no capture timestamp, so frames are timed from phone arrival; see Gate 3 below |
| Detection (Vision rectangles + landmarks + capture quality) | 5.42 ms | 7.91 ms | 35 | **hardware**: iPhone 17 Pro Max, iOS 26.6.2 | Gate 2 headless: 720×1280 BGRA fixture frames, one or more faces per frame, Debug build |
| Alignment (similarity warp to 112×112 + Laplacian) | 2.78 ms | 3.09 ms | 39 | **hardware**: same | Same run |
| Embedding (MobileFaceNet int8, Core ML `.all`) | 0.70 ms | 0.78 ms | 28 | **hardware**: same | Same run. Runs on the Neural Engine; the one-time model load is not counted |
| Matching (cosine, 2 people × 3–5 embeddings) | 0.00 ms | 0.34 ms | 28 | **hardware**: same | Same run |
| Display send (BLE) | see Gate 3 | | | hardware + glasses | See the Gate 3 table below |
| End to end, box (frame arrival → box on display) | see Gate 3 | | | hardware + glasses | See the Gate 3 table below |
| End to end, label (frame arrival → name on display) | see Gate 3 | | | hardware + glasses | See the Gate 3 table below |

Detect, align, embed and match together come to about **9 ms p50** on the phone, for each face. That leaves almost all of the 150 ms budget for frame transport and the display send, which Gate 3 measures.

A second device run the same evening gave 5.09/7.11 ms (detection), 2.72/3.00 ms (alignment), 0.66/0.84 ms (embedding) and 0.00/0.34 ms (matching).

## Gate 3: hardware, with glasses (Instruments signposts)

Source: **hardware + glasses**, on an iPhone 17 Pro Max (iOS 26.6.2) with Meta Ray-Ban Display, Debug build, free Personal Team. Captured with `xcrun xctrace record --template Logging --attach FaceTag`. Intervals come from os_signpost `com.jordanlee.facetag/Pipeline`. Felt latency comes from the in-app `Felt` tracker (frame arrival → display send completed), read back from the unified log.

| Stage | Part 2: iPhone camera (720×1280) p50 / p95 | Part 3: glasses camera, Bluetooth Classic (504×896 → 360×640) p50 / p95 |
|---|---|---|
| Detection | 18.0 / 22.3 ms (n=1048) | 11.8 / 20.7 ms (n=1047) |
| Alignment | 9.6 / 10.9 ms (n=288) | 9.2 / 10.4 ms (n=421) |
| Embedding | 2.3 / 3.9 ms (n=141) | 2.4 / 3.6 ms (n=15) |
| Matching | 0.01 / 0.02 ms | 0.01 / 0.02 ms |
| Pipeline box event (frame arrival → tracks emitted) | 18.2 / 22.5 ms | 11.9 / 20.9 ms |
| Display send, icon+label | about 55 / 64–91 ms (per 10 s window, up to 12 per second) | 66 / 239 ms (n=482, max 1328 ms) |
| Display send, bitmap | about 240 / 278 ms (about 3.6 per second) | — |
| **Felt, box (frame → sent)** | not captured (console lost) | **about 146–192 / 356–420 ms** |
| Felt, label (frame → sent) | not captured | about 135–190 / 190–267 ms |

**Against the 150 ms target:** the p50 is close, but p95 is about 2.5× over. The BLE display send and its queueing are the bottleneck. On-phone compute (detect + align + embed) is about 25 ms. These numbers don't include the time from BLE packet to photons in the lens, which can't be measured without a camera on the lens.

## For reference only (not representative)

| Stage | p50 | p95 | Source |
|---|---|---|---|
| Detection | 9.5 ms | 13.2 ms | Mac, "My Mac (Designed for iPad)" |
| Alignment | 6.5 ms | 8.2 ms | Mac |
| Embedding | 48.9 ms | 104.7 ms | iOS Simulator (CPU only) |

## Caveats
- The Gate 2 numbers come from still fixture frames run one after another in a Debug build, with small sample counts. They are not a live 15 fps stream under thermal load. Gate 3 re-measures in Instruments with the glasses connected.

## Harness (Gate 4)

`tools/latency/hw-run.sh` makes every hardware number above repeatable. It installs the Debug app, auto-starts a live session, records Instruments (Logging template), exports the trace, and prints this file's tables: per-stage n/p50/p95/max, display sends per 10 s window, felt latency and the frame-drop check. See `tools/latency/README.md`.

```sh
tools/latency/hw-run.sh --udid <iPhone UDID> --derived-data <DerivedData> --kind glassesCamera --seconds 90
```

### Send gating and pacing, simulated with recorded send times

Source: **simulated with recorded send times.** These are the 482 `DisplaySend` durations from the Gate 3 Part 3 trace (glasses camera over Bluetooth Classic), replayed in a discrete-event model of the renderer (`PacingSimulationTests`):
- one face at 13 Hz detection, with 2 px jitter;
- still, drift, glance and leave/return segments;
- re-matching every 500 ms, with the label text changing half the time;
- IMU re-renders up to 30 Hz;
- 90 s × 16 rotations of the send sequence, pooled.

| Policy | Sends/s | Felt box p50 / p95 | Felt label p50 / p95 | Marker error mean / p95 |
|---|---|---|---|---|
| Gate 3 (resend on 2 px, no pacing) | 8.0 | 98 / 299 ms | 170 / 533 ms | 8.9 / 43.3 px |
| **Gate 4 standard (8 px gating, pacing 0.5 × p50)** | **2.7** | **102 / 282 ms** | **109 / 350 ms** | 9.6 / 43.9 px |

The replay draws send times independently of the send rate, so it can't show pacing's intended effect: less contention with the Bluetooth Classic video on the shared radio. On hardware, compare the two with the Live screen's **Send pacing** control.
