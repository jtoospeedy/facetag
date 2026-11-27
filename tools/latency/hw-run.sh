#!/usr/bin/env bash
# FaceTag hardware latency run: install, auto-start a live session, record Instruments,
# export, and print a Markdown latency report. See tools/latency/README.md.
#
#   tools/latency/hw-run.sh --udid <iPhone UDID> [--kind glassesCamera] [--seconds 90] [--build]
#
# Needs: a connected, unlocked iPhone with Developer Mode on and the FaceTag profile trusted;
# a DEBUG build (the -FaceTagAutoStart launch argument is DEBUG-only); glasses on and
# registered when --kind is glassesCamera.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

udid="${FACETAG_UDID:-}"
device_id="${FACETAG_DEVICE_ID:-}"
kind="glassesCamera"
seconds=90
build=0
dry_run=0
out=""
derived_data="${FACETAG_DERIVED_DATA:-$repo/build/DerivedData}"
bundle_id="com.jordanlee.facetag"
launch_settle=6

usage() {
  sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
  cat <<EOF
Options:
  --udid UDID         Device UDID (xcodebuild/xctrace form, e.g. 00008150-…). Or set FACETAG_UDID.
  --device-id ID      devicectl identifier, if it doesn't accept the UDID (the CoreDevice
                      UUID from "xcrun devicectl list devices"). Or set FACETAG_DEVICE_ID.
  --kind KIND         phoneCamera | glassesCamera | mockGlasses   (default: $kind)
  --seconds N         Recording length (default: $seconds)
  --build             Build the Debug app for the device first (xcodebuild, -allowProvisioningUpdates)
  --derived-data DIR  DerivedData for --build and for finding FaceTag.app (default: $derived_data)
  --out DIR           Where the trace, exports and report go (default: build/latency/<timestamp>)
  --dry-run           Print the commands without running them
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --udid) udid="$2"; shift 2 ;;
    --device-id) device_id="$2"; shift 2 ;;
    --kind) kind="$2"; shift 2 ;;
    --seconds) seconds="$2"; shift 2 ;;
    --build) build=1; shift ;;
    --derived-data) derived_data="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$kind" in phoneCamera|glassesCamera|mockGlasses) ;; *) echo "bad --kind: $kind" >&2; exit 2 ;; esac
[[ "$seconds" =~ ^[0-9]+$ ]] || { echo "bad --seconds: $seconds" >&2; exit 2; }
[[ -n "$udid" ]] || { echo "--udid (or FACETAG_UDID) is required" >&2; usage >&2; exit 2; }
device_id="${device_id:-$udid}"
out="${out:-$repo/build/latency/$(date +%Y%m%d-%H%M%S)}"
app="$derived_data/Build/Products/Debug-iphoneos/FaceTag.app"

run() {
  printf '+ %s\n' "$*" >&2
  if [[ $dry_run -eq 0 ]]; then "$@"; fi
}

# run_to FILE cmd…: like run, with stdout written to FILE.
run_to() {
  local file="$1"; shift
  printf '+ %s > %s\n' "$*" "$file" >&2
  if [[ $dry_run -eq 0 ]]; then "$@" > "$file"; fi
}

run mkdir -p "$out"

if [[ $build -eq 1 ]]; then
  run xcodebuild -project "$repo/FaceTag.xcodeproj" -scheme FaceTag -configuration Debug \
    -destination "id=$udid" -allowProvisioningUpdates -derivedDataPath "$derived_data" build
fi
[[ $dry_run -eq 1 || -d "$app" ]] || { echo "no app at $app (use --build or --derived-data)" >&2; exit 1; }

run xcrun devicectl device install app --device "$device_id" "$app"
run xcrun devicectl device process launch --device "$device_id" --terminate-existing "$bundle_id" -- -FaceTagAutoStart "$kind"
echo "Waiting ${launch_settle}s for the live session to start…" >&2
[[ $dry_run -eq 1 ]] || sleep "$launch_settle"

trace="$out/run.trace"
run xcrun xctrace record --template Logging --device "$udid" --attach FaceTag \
  --time-limit "${seconds}s" --output "$trace"

run_to "$out/intervals.xml" xcrun xctrace export --input "$trace" \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost-interval"]'
run_to "$out/oslog.xml" xcrun xctrace export --input "$trace" \
  --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-log"]'


report="$out/report.md"
if [[ $dry_run -eq 0 ]]; then
  python3 -I "$here/trace_report.py" --intervals "$out/intervals.xml" --oslog "$out/oslog.xml" \
    --title "FaceTag latency run: $kind, ${seconds}s, $(date '+%Y-%m-%d %H:%M')" | tee "$report"
  echo >&2
  echo "Trace, exports and report: $out" >&2
else
  printf '+ python3 -I %s --intervals %s --oslog %s > %s\n' "$here/trace_report.py" "$out/intervals.xml" "$out/oslog.xml" "$report" >&2
fi
