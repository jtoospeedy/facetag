#!/usr/bin/env python3
"""FaceTag latency report from an Instruments trace export.

Reads the two tables `hw-run.sh` exports from an `xctrace record --template Logging`
trace and prints a Markdown report:

* per-stage n / p50 / p95 / max, from os_signpost intervals (subsystem com.jordanlee.facetag)
* display sends in 10 s windows (sends per second, p50, p95), next to detections per second
* felt latency (box, label) and the frame-drop counters, from the app's FACETAG-STATS
  unified-log lines

Standard library only. Run with `python3 -I`.

    python3 -I tools/latency/trace_report.py --intervals intervals.xml --oslog oslog.xml
"""

from __future__ import annotations

import argparse
import math
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field

SUBSYSTEM = "com.jordanlee.facetag"


# --- xctrace table parsing -------------------------------------------------------------

def read_table(path: str) -> list[dict[str, ET.Element]]:
    """Rows of an `xctrace export --xpath …/table[@schema=…]` file, as {mnemonic: element}.

    xctrace writes each distinct value once with an `id` and refers back to it with `ref`;
    references are resolved here. Columns are matched by the schema's mnemonics, not by
    position.
    """
    root = ET.parse(path).getroot()
    by_id: dict[str, ET.Element] = {}
    rows: list[dict[str, ET.Element]] = []
    for node in root.iter("node"):
        schema = node.find("schema")
        if schema is None:
            continue
        names = [col.findtext("mnemonic") or "" for col in schema.findall("col")]
        for row in node.iter("row"):
            for element in row.iter():
                if element.get("id") is not None:
                    by_id[element.get("id")] = element
            values: dict[str, ET.Element] = {}
            for name, cell in zip(names, list(row)):
                ref = cell.get("ref")
                values[name] = by_id.get(ref, cell) if ref is not None else cell
            rows.append(values)
    return rows


def text(element: ET.Element | None) -> str:
    if element is None:
        return ""
    return (element.text or "").strip()


@dataclass
class Interval:
    start_ns: int
    duration_ms: float
    name: str
    category: str


def signpost_intervals(path: str, subsystem: str = SUBSYSTEM) -> list[Interval]:
    out: list[Interval] = []
    for row in read_table(path):
        if text(row.get("subsystem")) != subsystem:
            continue
        duration = text(row.get("duration"))
        start = text(row.get("start"))
        if not duration or not start:
            continue   # an interval still open when recording stopped
        out.append(Interval(int(start), int(duration) / 1e6, text(row.get("name")), text(row.get("category"))))
    out.sort(key=lambda i: i.start_ns)
    return out


def log_messages(path: str, subsystem: str = SUBSYSTEM) -> list[str]:
    messages: list[str] = []
    for row in read_table(path):
        if text(row.get("subsystem")) != subsystem:
            continue
        message = row.get("message")
        if message is not None:
            messages.append(message.get("fmt") or text(message))
    return messages


# --- statistics ------------------------------------------------------------------------

def percentile(values: list[float], p: float) -> float:
    """Nearest-rank percentile (the same method as LatencyKit)."""
    if not values:
        return math.nan
    ordered = sorted(values)
    rank = max(1, math.ceil(p / 100 * len(ordered)))
    return ordered[rank - 1]


@dataclass
class StageRow:
    category: str
    stage: str
    n: int
    p50: float
    p95: float
    maximum: float


def stage_table(intervals: list[Interval]) -> list[StageRow]:
    groups: dict[tuple[str, str], list[float]] = {}
    for interval in intervals:
        groups.setdefault((interval.category, interval.name), []).append(interval.duration_ms)
    return [StageRow(cat, name, len(v), percentile(v, 50), percentile(v, 95), max(v))
            for (cat, name), v in sorted(groups.items())]


@dataclass
class Window:
    start_s: float
    sends_per_s: float
    send_p50: float
    send_p95: float
    detections_per_s: float


def send_windows(intervals: list[Interval], width_s: float = 10.0) -> list[Window]:
    sends = [i for i in intervals if i.name == "DisplaySend"]
    detections = [i for i in intervals if i.name == "Detection"]
    if not sends and not detections:
        return []
    t0 = min(i.start_ns for i in sends + detections)
    t_end = max(i.start_ns for i in sends + detections)
    out: list[Window] = []
    start = t0
    while start <= t_end:
        end = start + int(width_s * 1e9)
        in_window = [i.duration_ms for i in sends if start <= i.start_ns < end]
        dets = [i for i in detections if start <= i.start_ns < end]
        out.append(Window((start - t0) / 1e9, len(in_window) / width_s, percentile(in_window, 50),
                          percentile(in_window, 95), len(dets) / width_s))
        start = end
    return out


# --- FACETAG-STATS lines ----------------------------------------------------------------

STATS_PREFIX = "FACETAG-STATS|"
PAIR = re.compile(r"^(?P<key>[A-Za-z.]+)=(?P<value>.*)$")
P50_P95 = re.compile(r"^(?P<p50>[\d.]+)/(?P<p95>[\d.]+)ms$")


def parse_stats_line(line: str) -> dict[str, str]:
    """`FACETAG-STATS|frame=504x896|in=158|…` → {"frame": "504x896", "in": "158", …}."""
    index = line.find(STATS_PREFIX)
    if index < 0:
        return {}
    pairs: dict[str, str] = {}
    for part in line[index + len(STATS_PREFIX):].split("|"):
        match = PAIR.match(part.strip())
        if match:
            pairs[match.group("key")] = match.group("value")
    return pairs


@dataclass
class StatsSummary:
    lines: int = 0
    last: dict[str, str] = field(default_factory=dict)
    felt_box: list[tuple[float, float]] = field(default_factory=list)     # rolling (p50, p95) per line
    felt_label: list[tuple[float, float]] = field(default_factory=list)
    frame_sizes: list[str] = field(default_factory=list)
    drop_check_failures: int = 0

    @property
    def counters(self) -> dict[str, int]:
        keys = ("in", "dropped", "detected", "faces", "embedded", "cacheHits", "sends", "sendFail", "coalesced")
        return {k: int(self.last[k]) for k in keys if k in self.last and self.last[k].isdigit()}


def summarize_stats(messages: list[str]) -> StatsSummary:
    summary = StatsSummary()
    for message in messages:
        stats = parse_stats_line(message)
        if not stats:
            continue
        summary.lines += 1
        summary.last = stats
        for key, target in (("felt.endToEndBox", summary.felt_box), ("felt.endToEndLabel", summary.felt_label)):
            match = P50_P95.match(stats.get(key, ""))
            if match:
                target.append((float(match.group("p50")), float(match.group("p95"))))
        size = stats.get("frame")
        if size and (not summary.frame_sizes or summary.frame_sizes[-1] != size):
            summary.frame_sizes.append(size)
        # Frame-drop discipline: everything in is detected, dropped, or one of at most two
        # in transit (one waiting + one being detected).
        try:
            backlog = int(stats["in"]) - int(stats["detected"]) - int(stats["dropped"])
            if backlog < 0 or backlog > 2:
                summary.drop_check_failures += 1
        except (KeyError, ValueError):
            pass
    return summary


# --- report ----------------------------------------------------------------------------

def fmt(value: float) -> str:
    return "—" if math.isnan(value) else f"{value:.1f}"


def render(intervals: list[Interval], messages: list[str], title: str = "FaceTag latency run") -> str:
    lines = [f"## {title}", ""]
    lines += ["### Per stage (os_signpost)", "", "| Category | Stage | n | p50 ms | p95 ms | max ms |", "|---|---|---|---|---|---|"]
    for row in stage_table(intervals):
        lines.append(f"| {row.category} | {row.stage} | {row.n} | {fmt(row.p50)} | {fmt(row.p95)} | {fmt(row.maximum)} |")
    windows = send_windows(intervals)
    if windows:
        lines += ["", "### Display sends per 10 s window", "",
                  "| Window | Sends/s | Send p50 ms | Send p95 ms | Detections/s |", "|---|---|---|---|---|"]
        for w in windows:
            lines.append(f"| {w.start_s:.0f}–{w.start_s + 10:.0f} s | {w.sends_per_s:.1f} | {fmt(w.send_p50)} | "
                         f"{fmt(w.send_p95)} | {w.detections_per_s:.1f} |")
    summary = summarize_stats(messages)
    lines += ["", "### Felt latency and counters (FACETAG-STATS)", ""]
    if summary.lines == 0:
        lines.append("No FACETAG-STATS lines in the log (was a live session running?).")
    else:
        if summary.felt_box:
            p50s = [p for p, _ in summary.felt_box]
            p95s = [p for _, p in summary.felt_box]
            lines.append(f"- Felt box (frame → sent), rolling p50 {min(p50s):.0f}–{max(p50s):.0f} ms, "
                         f"p95 {min(p95s):.0f}–{max(p95s):.0f} ms; last {summary.felt_box[-1][0]:.0f}/{summary.felt_box[-1][1]:.0f} ms")
        if summary.felt_label:
            last = summary.felt_label[-1]
            lines.append(f"- Felt label, last rolling p50/p95 {last[0]:.0f}/{last[1]:.0f} ms")
        if summary.frame_sizes:
            lines.append(f"- Frame sizes seen: {' → '.join(summary.frame_sizes)}")
        counters = summary.counters
        if counters:
            lines.append("- Last counters: " + ", ".join(f"{k}={v}" for k, v in counters.items()))
        if {"in", "detected", "dropped"} <= counters.keys():
            ok = summary.drop_check_failures == 0
            lines.append(f"- Frame-drop check (in − detected − dropped ∈ 0…2 on every line): "
                         f"{'OK' if ok else f'FAILED on {summary.drop_check_failures} lines'}")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--intervals", required=True, help="xctrace export of the os-signpost-interval table")
    parser.add_argument("--oslog", help="xctrace export of the os-log table")
    parser.add_argument("--title", default="FaceTag latency run")
    args = parser.parse_args(argv)
    intervals = signpost_intervals(args.intervals)
    messages = log_messages(args.oslog) if args.oslog else []
    sys.stdout.write(render(intervals, messages, args.title))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
