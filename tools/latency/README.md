# Latency harness

`hw-run.sh` runs one measured live session on the iPhone and prints a Markdown latency report:

1. **Build** (optional, `--build`): `xcodebuild` builds the Debug app for the device.
2. **Install:** `devicectl device install app`.
3. **Launch** with `-FaceTagAutoStart <kind>`. This DEBUG-only launch argument starts a live session without anyone tapping.
4. **Record** Instruments for N seconds: `xctrace record --template Logging --attach FaceTag`.
5. **Export** the trace's `os-signpost-interval` and `os-log` tables.
6. **Report** with `trace_report.py`. It prints:
   - per-stage n / p50 / p95 / max (os_signpost intervals, subsystem `com.jordanlee.facetag`);
   - display sends in 10 s windows, next to detections per second;
   - felt latency (box and label) and the frame-drop counters, from the app's `FACETAG-STATS` lines in the unified log.

## Run it

Prerequisites:
- the phone is connected and unlocked, with Developer Mode on and the FaceTag profile trusted;
- the glasses are on and FaceTag is registered with Meta AI (for `glassesCamera`).

```sh
# 90 s with the glasses camera (the Personal-tier default), using an existing Debug build:
tools/latency/hw-run.sh --udid <iPhone UDID> \
  --derived-data <DerivedData> --kind glassesCamera --seconds 90

# Build first; iPhone camera instead of the glasses camera:
tools/latency/hw-run.sh --udid <UDID> --build --kind phoneCamera --seconds 60
```

**Options:**

| Option | Meaning |
|---|---|
| `--udid` | Device UDID, the form xcodebuild and xctrace use. Or set `FACETAG_UDID`. |
| `--device-id` | Only if `devicectl` rejects the UDID: the CoreDevice identifier from `xcrun devicectl list devices`. |
| `--kind` | `phoneCamera`, `glassesCamera` or `mockGlasses`. |
| `--seconds` | Recording length. |
| `--out` | Output folder. Defaults to `build/latency/<timestamp>/`, which is gitignored. It holds `run.trace`, `intervals.xml`, `oslog.xml` and `report.md`. |
| `--dry-run` | Prints every command without running anything. |

The app keeps running after the recording. Stop the live session in the app, or relaunch it.

**Don't commit traces or exports.** They can contain device and session details. The `.trace` files are gitignored.

## Reading the report

- **Felt latency** is frame arrival → the overlay send completed (the in-app `Felt` tracker).
  - It doesn't include the time from BLE to photons in the lens.
  - Its p50/p95 are rolling over the last 300 sends, read from the 2-second `FACETAG-STATS` lines.
- **Frame-drop check:** on every stats line, `in − detected − dropped` must be 0, 1 or 2. That's one frame waiting plus one being detected; anything more means a queue is building.
- **Send pacing A/B:** the Live screen's **Send pacing** control switches between Gate 4 (gating + pacing) and Gate 3 (off). Run once with each to compare. The report shows sends per second and the send p95 per 10-second window.

## The report tool alone

```sh
python3 -I tools/latency/trace_report.py --intervals intervals.xml --oslog oslog.xml
python3 -I -m unittest discover -s tools/latency     # its tests (standard library only)
```
