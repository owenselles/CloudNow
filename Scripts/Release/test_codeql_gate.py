import io
import json
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from codeql_gate import LANGUAGES, ReportError, compare_scans, load_scan, main


def rule(rule_id="swift/example", *, level="warning", score=None):
    metadata = {"id": rule_id, "defaultConfiguration": {"level": level}, "properties": {}}
    if score is not None:
        metadata["properties"]["security-severity"] = score
    return metadata


def finding(rule_id="swift/example", *, path="CloudNow/App.swift", line=10, fingerprint="hash:1", level=None):
    result = {
        "ruleId": rule_id,
        "locations": [{"physicalLocation": {"artifactLocation": {"uri": path},
                                            "region": {"startLine": line, "startColumn": 2}}}],
    }
    if fingerprint is not None:
        result["partialFingerprints"] = {"primaryLocationLineHash": fingerprint}
    if level is not None:
        result["level"] = level
    return result


def run(rules, results, version="2.27.7"):
    return {
        "tool": {"driver": {"name": "CodeQL command-line toolchain", "version": version, "rules": rules}},
        "results": results,
    }


def report(*runs):
    return {"version": "2.1.0", "runs": list(runs)}


class CodeQLGateTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.candidate = self.directory / "candidate"
        self.baseline = self.directory / "baseline"
        self.candidate.mkdir()
        self.baseline.mkdir()

    def write(self, directory, document, language="swift"):
        path = directory / f"{language}.sarif"
        path.write_text(json.dumps(document), encoding="utf-8")
        return path

    def scan(self, directory, metadata, results, *, version="2.27.7"):
        return load_scan(self.write(directory, report(run(metadata, results, version))), "swift")

    def write_all(self, directory):
        for language, prefix in LANGUAGES.items():
            self.write(directory, report(run([rule(f"{prefix}example")], [])), language)

    def test_strict_gate_blocks_high_critical_and_error_findings(self):
        metadata = [rule("swift/low", score="3.9"), rule("swift/high", score="7.0"),
                    rule("swift/critical", score=9.8), rule("swift/error", level="error")]
        candidate = self.scan(self.candidate, metadata, [finding(item["id"]) for item in metadata])
        new, blockers = compare_scans(candidate)
        self.assertEqual(new, 4)
        self.assertEqual([item.rule_id for item in blockers], ["swift/high", "swift/critical", "swift/error"])

    def test_unchanged_high_fingerprint_survives_line_shift(self):
        metadata = [rule(score="8.5")]
        baseline = self.scan(self.baseline, metadata, [finding(line=5)])
        candidate = self.scan(self.candidate, metadata, [finding(line=40)])
        self.assertEqual(compare_scans(candidate, baseline), (0, []))

    def test_fingerprint_in_another_file_is_new(self):
        metadata = [rule(score="9.8")]
        baseline = self.scan(self.baseline, metadata, [finding(path="CloudNow/Main.swift")])
        candidate = self.scan(self.candidate, metadata, [finding(path="CloudNow/Fork.swift")])
        new, blockers = compare_scans(candidate, baseline)
        self.assertEqual(new, 1)
        self.assertEqual(len(blockers), 1)

    def test_duplicate_count_cannot_hide_new_blocking_result(self):
        metadata = [rule(score="7.5")]
        baseline = self.scan(self.baseline, metadata, [finding()])
        candidate = self.scan(self.candidate, metadata, [finding(), finding(), finding()])
        new, blockers = compare_scans(candidate, baseline)
        self.assertEqual(new, 2)
        self.assertEqual(len(blockers), 2)

    def test_finding_newly_meeting_blocking_threshold_is_rejected(self):
        metadata = [rule()]
        baseline = self.scan(self.baseline, metadata, [finding()])
        candidate = self.scan(self.candidate, metadata, [finding(level="error")])
        new, blockers = compare_scans(candidate, baseline)
        self.assertEqual(new, 0)
        self.assertEqual(len(blockers), 1)

    def test_rule_metadata_is_local_to_each_run_and_can_use_extensions(self):
        lower = run([rule(score="3.0")], [{**finding(), "ruleIndex": 0}])
        result = {**finding(), "ruleIndex": 0,
                  "rule": {"toolComponent": {"index": 0, "name": "codeql/swift-queries"}, "index": 0}}
        higher = run([], [result])
        higher["tool"]["extensions"] = [{"name": "codeql/swift-queries", "rules": [rule(score=7.1)]}]
        scan = load_scan(self.write(self.candidate, report(lower, higher)), "swift")
        self.assertEqual([item.security_severity for item in scan.findings], [3.0, 7.1])
        self.assertEqual(len(compare_scans(scan)[1]), 1)

    def test_default_problem_severity_and_result_override(self):
        metadata = rule()
        del metadata["defaultConfiguration"]
        metadata["properties"]["problem.severity"] = "error"
        candidate = self.scan(self.candidate, [metadata], [finding(), finding(level="note")])
        self.assertEqual([item.level for item in candidate.findings], ["error", "note"])
        self.assertEqual(len(compare_scans(candidate)[1]), 1)

    def test_fallback_location_and_uri_normalization(self):
        metadata = [rule(score="7.0")]
        before = run(metadata, [finding(path="file:///tmp/baseline/CloudNow/My%20App.swift", fingerprint=None)])
        before["originalUriBaseIds"] = {"%SRCROOT%": {"uri": "file:///tmp/baseline/"}}
        baseline = load_scan(self.write(self.baseline, report(before)), "swift")
        candidate = self.scan(self.candidate, metadata, [finding(path="CloudNow/My%20App.swift", fingerprint=None)])
        self.assertEqual(compare_scans(candidate, baseline), (0, []))
        candidate = self.scan(self.candidate, metadata, [finding(path="CloudNow/My%20App.swift", line=11, fingerprint=None)])
        self.assertEqual(len(compare_scans(candidate, baseline)[1]), 1)

    def test_suppressed_new_high_finding_still_blocks(self):
        result = finding()
        result["suppressions"] = [{"kind": "inSource"}]
        candidate = self.scan(self.candidate, [rule(score="7.2")], [result])
        self.assertEqual(len(compare_scans(candidate)[1]), 1)

    def test_missing_and_malformed_reports_fail(self):
        with self.assertRaises(ReportError):
            load_scan(self.candidate / "missing.sarif", "swift")
        for document in ({}, report(), report(run([rule()], None)), report(run([], [])),
                         report(run([rule("py/example")], []))):
            with self.subTest(document=document), self.assertRaises(ReportError):
                load_scan(self.write(self.candidate, document), "swift")
        path = self.candidate / "swift.sarif"
        path.write_text('{"version":"2.1.0","version":"2.1.0","runs":[]}', encoding="utf-8")
        with self.assertRaisesRegex(ReportError, "Duplicate JSON property"):
            load_scan(path, "swift")

    def test_failed_invocations_and_error_diagnostics_fail(self):
        for invocation in ({"executionSuccessful": False}, {"executionSuccessful": True, "exitCode": 1},
                           {"executionSuccessful": True, "toolExecutionNotifications": [{"level": "error"}]},
                           {"executionSuccessful": True, "toolConfigurationNotifications": [{"level": "error"}]}):
            with self.subTest(invocation=invocation), self.assertRaises(ReportError):
                document = run([rule()], [])
                document["invocations"] = [invocation]
                load_scan(self.write(self.candidate, report(document)), "swift")

    def test_incomparable_scans_fail(self):
        baseline = self.scan(self.baseline, [rule()], [])
        candidate = self.scan(self.candidate, [rule()], [], version="2.27.6")
        with self.assertRaisesRegex(ReportError, " versions or enabled rule sets differ"):
            compare_scans(candidate, baseline)
        candidate = self.scan(self.candidate, [rule("swift/other")], [])
        with self.assertRaises(ReportError):
            compare_scans(candidate, baseline)

    def test_report_requires_valid_severity_and_location_metadata(self):
        for score in ("invalid", "NaN", -1, 11):
            with self.subTest(score=score), self.assertRaises(ReportError):
                self.scan(self.candidate, [rule(score=score)], [finding()])
        with self.assertRaises(ReportError):
            self.scan(self.candidate, [rule()], [finding("swift/no-metadata")])
        malformed = finding(fingerprint=None)
        del malformed["locations"][0]["physicalLocation"]["region"]
        with self.assertRaises(ReportError):
            self.scan(self.candidate, [rule()], [malformed])

    def test_inconsistent_rule_index_cannot_hide_reported_rule_severity(self):
        metadata = [rule(score="7.0"), rule("swift/other")]
        with self.assertRaisesRegex(ReportError, "Inconsistent index"):
            self.scan(self.candidate, metadata, [{**finding("swift/other"), "ruleIndex": 0}])

    def test_cli_validates_all_three_reports_and_keeps_nonblocking_counts(self):
        self.write_all(self.candidate)
        self.write_all(self.baseline)
        self.write(self.candidate, report(run([rule(score="5.1")], [finding()])))
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr), patch.dict("os.environ", {"GITHUB_STEP_SUMMARY": ""}):
            self.assertEqual(main(["--candidate-dir", str(self.candidate), "--baseline-dir", str(self.baseline)]), 0)
        self.assertIn("| swift | 0 | 1 | 1 | 0 |", stdout.getvalue())
        self.assertIn("| actions | 0 | 0 | 0 | 0 |", stdout.getvalue())
        self.assertFalse(stderr.getvalue())

        (self.candidate / "python.sarif").unlink()
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(main(["--candidate-dir", str(self.candidate)]), 2)

    def test_cli_rejects_same_directory_and_reports_new_blockers(self):
        self.write_all(self.candidate)
        self.write(self.candidate, report(run([rule(level="error")], [finding()])))
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(main(["--candidate-dir", str(self.candidate), "--baseline-dir", str(self.candidate)]), 2)
        with redirect_stdout(io.StringIO()) as output, patch.dict("os.environ", {"GITHUB_STEP_SUMMARY": ""}):
            self.assertEqual(main(["--candidate-dir", str(self.candidate)]), 1)
        self.assertIn("Blocking swift finding", output.getvalue())


if __name__ == "__main__":
    unittest.main()
