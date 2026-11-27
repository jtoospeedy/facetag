"""Tests for trace_report.py. Run: python3 -I -m unittest discover -s tools/latency"""

import io
import math
import os
import unittest
from contextlib import redirect_stdout

import trace_report as tr

FIXTURES = os.path.join(os.path.dirname(__file__), "fixtures")


def fixture(name: str) -> str:
    return os.path.join(FIXTURES, name)


class ParsingTests(unittest.TestCase):
    def test_refs_are_resolved_and_other_subsystems_and_open_intervals_skipped(self):
        intervals = tr.signpost_intervals(fixture("intervals.xml"))
        self.assertEqual([i.name for i in intervals], ["Detection", "DisplaySend", "Detection", "Detection", "DisplaySend"])
        self.assertEqual([i.duration_ms for i in intervals if i.name == "Detection"], [10.0, 20.0, 30.0])
        self.assertTrue(all(i.category == "Pipeline" for i in intervals))

    def test_log_messages_come_from_the_fmt_attribute_for_our_subsystem_only(self):
        messages = tr.log_messages(fixture("oslog.xml"))
        self.assertEqual(len(messages), 3)
        self.assertTrue(messages[0].startswith("FACETAG-STATS|frame=504x896"))


class StatisticsTests(unittest.TestCase):
    def test_nearest_rank_percentiles(self):
        self.assertEqual(tr.percentile([10, 20, 30], 50), 20)
        self.assertEqual(tr.percentile([10, 20, 30], 95), 30)
        self.assertEqual(tr.percentile(list(range(1, 101)), 95), 95)
        self.assertTrue(math.isnan(tr.percentile([], 50)))

    def test_stage_table(self):
        rows = {r.stage: r for r in tr.stage_table(tr.signpost_intervals(fixture("intervals.xml")))}
        self.assertEqual(rows["Detection"].n, 3)
        self.assertEqual(rows["Detection"].p50, 20)
        self.assertEqual(rows["DisplaySend"].maximum, 240)

    def test_send_windows(self):
        windows = tr.send_windows(tr.signpost_intervals(fixture("intervals.xml")))
        self.assertEqual(len(windows), 2)
        self.assertAlmostEqual(windows[0].sends_per_s, 0.1)
        self.assertAlmostEqual(windows[0].detections_per_s, 0.3)
        self.assertEqual(windows[1].send_p50, 240)


class StatsLineTests(unittest.TestCase):
    def test_parse_stats_line(self):
        stats = tr.parse_stats_line("x FACETAG-STATS|frame=504x896|in=10|felt.endToEndBox=150/380ms|sendError=a=b")
        self.assertEqual(stats["frame"], "504x896")
        self.assertEqual(stats["in"], "10")
        self.assertEqual(stats["felt.endToEndBox"], "150/380ms")
        self.assertEqual(tr.parse_stats_line("FACETAG-LIVE|overlay"), {})

    def test_summary_tracks_felt_latency_sizes_and_the_drop_check(self):
        summary = tr.summarize_stats(tr.log_messages(fixture("oslog.xml")))
        self.assertEqual(summary.lines, 2)
        self.assertEqual(summary.felt_box, [(150, 380), (120, 300)])
        self.assertEqual(summary.felt_label, [(140, 260)])
        self.assertEqual(summary.frame_sizes, ["504x896", "360x640"])
        self.assertEqual(summary.counters["in"], 130)
        self.assertEqual(summary.drop_check_failures, 0)

    def test_drop_check_flags_a_backlog(self):
        summary = tr.summarize_stats(["FACETAG-STATS|in=10|detected=2|dropped=1"])
        self.assertEqual(summary.drop_check_failures, 1)


class RenderTests(unittest.TestCase):
    def test_cli_renders_all_sections(self):
        out = io.StringIO()
        with redirect_stdout(out):
            code = tr.main(["--intervals", fixture("intervals.xml"), "--oslog", fixture("oslog.xml"), "--title", "Test"])
        report = out.getvalue()
        self.assertEqual(code, 0)
        self.assertIn("## Test", report)
        self.assertIn("| Pipeline | Detection | 3 | 20.0 | 30.0 | 30.0 |", report)
        self.assertIn("Display sends per 10 s window", report)
        self.assertIn("Felt box (frame → sent), rolling p50 120–150 ms, p95 300–380 ms", report)
        self.assertIn("Frame sizes seen: 504x896 → 360x640", report)
        self.assertIn("Frame-drop check (in − detected − dropped ∈ 0…2 on every line): OK", report)

    def test_no_stats_lines(self):
        report = tr.render(tr.signpost_intervals(fixture("intervals.xml")), [])
        self.assertIn("No FACETAG-STATS lines", report)


if __name__ == "__main__":
    unittest.main()
