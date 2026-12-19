#!/usr/bin/env python3
"""Validate local CodeQL scans and gate new high-severity beta findings."""

import argparse
from collections import Counter
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import posixpath
import sys
from typing import Optional
from urllib.parse import unquote, urlsplit


LANGUAGES = {"swift": "swift/", "python": "py/", "actions": "actions/"}
LEVELS = {"none", "note", "warning", "error"}


class ReportError(ValueError):
    pass


@dataclass(frozen=True)
class Finding:
    rule_id: str
    path: str
    region: tuple
    fingerprint: Optional[str]
    level: str
    security_severity: float

    @property
    def key(self):
        location = ("fingerprint", self.fingerprint) if self.fingerprint else ("region", self.region)
        return (self.rule_id, self.path, location)

    @property
    def blocking(self):
        return self.level == "error" or self.security_severity >= 7


@dataclass
class Scan:
    findings: list
    versions: set
    enabled_rules: set


def as_object(value, context):
    if not isinstance(value, dict):
        raise ReportError(f"Expected an object for {context}.")
    return value


def as_array(value, context):
    if not isinstance(value, list):
        raise ReportError(f"Expected an array for {context}.")
    return value


def as_text(value, context):
    if not isinstance(value, str) or not value.strip():
        raise ReportError(f"Expected text for {context}.")
    return value


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ReportError(f"Duplicate JSON property: {key!r}.")
        result[key] = value
    return result


def reject_constant(value):
    raise ReportError(f"Invalid JSON constant: {value}.")


def check_invocations(run):
    # SARIF invocations are optional. The workflow also requires the CLI to exit successfully.
    for invocation in as_array(run.get("invocations", []), "invocations"):
        invocation = as_object(invocation, "invocation")
        if invocation.get("executionSuccessful") is not True or invocation.get("exitCode", 0) != 0:
            raise ReportError("CodeQL reported an unsuccessful invocation.")
        for field in ("toolExecutionNotifications", "toolConfigurationNotifications"):
            for notice in as_array(invocation.get(field, []), field):
                notice = as_object(notice, "diagnostic notification")
                if notice.get("level") in ("error", "fatal"):
                    raise ReportError("CodeQL reported an error diagnostic.")


def rule_table(tool):
    components = [as_object(tool.get("driver"), "tool driver")]
    components.extend(as_array(tool.get("extensions", []), "tool extensions"))
    rules = {}
    enabled = set()
    for component in components:
        component = as_object(component, "tool component")
        for rule in as_array(component.get("rules", []), "rules"):
            rule = as_object(rule, "rule")
            rule_id = as_text(rule.get("id"), "rule id")
            if rule_id in rules and rules[rule_id] != rule:
                raise ReportError(f"Conflicting metadata for rule {rule_id!r}.")
            rules[rule_id] = rule
            configuration = as_object(rule.get("defaultConfiguration", {}), "rule configuration")
            is_enabled = configuration.get("enabled", True)
            if type(is_enabled) is not bool:
                raise ReportError(f"Invalid enabled value for rule {rule_id!r}.")
            if is_enabled:
                enabled.add(rule_id)
    return rules, enabled


def check_rule_reference(run, result, rule_id):
    reference = as_object(result.get("rule", {}), "rule reference")
    if reference.get("id", rule_id) != rule_id:
        raise ReportError(f"Inconsistent reference for CodeQL rule {rule_id!r}.")
    raw_indices = (result.get("ruleIndex", -1), reference.get("index", -1))
    if any(type(value) is not int or value < -1 for value in raw_indices):
        raise ReportError(f"Invalid index for CodeQL rule {rule_id!r}.")
    indices = [value for value in raw_indices if value != -1]
    if not indices:
        return
    index = indices[0]
    if any(value != index for value in indices):
        raise ReportError(f"Invalid index for CodeQL rule {rule_id!r}.")

    tool = run["tool"]
    component_reference = as_object(reference.get("toolComponent", {}), "tool component reference")
    component = tool["driver"]
    if component_reference:
        extensions = tool.get("extensions", [])
        component_index = component_reference.get("index", -1)
        if type(component_index) is not int or not -1 <= component_index < len(extensions):
            raise ReportError("Invalid CodeQL tool component index.")
        fields = {field: component_reference[field] for field in ("name", "guid") if field in component_reference}
        if component_index >= 0:
            component = extensions[component_index]
        else:
            matches = [item for item in [component, *extensions] if all(item.get(field) == value for field, value in fields.items())]
            if len(matches) != 1:
                raise ReportError("Ambiguous CodeQL tool component reference.")
            component = matches[0]
        if any(component.get(field) != value for field, value in fields.items()):
            raise ReportError("Inconsistent CodeQL tool component reference.")
    rules = component.get("rules", [])
    if index >= len(rules) or rules[index].get("id") != rule_id:
        raise ReportError(f"Inconsistent index for CodeQL rule {rule_id!r}.")


def security_score(properties):
    if "security-severity" not in properties:
        return 0.0
    value = properties["security-severity"]
    if type(value) not in (str, int, float):
        raise ReportError("Invalid CodeQL security severity.")
    try:
        score = float(value)
    except (ValueError, OverflowError):
        raise ReportError("Invalid CodeQL security severity.") from None
    if not math.isfinite(score) or not 0 <= score <= 10:
        raise ReportError("Invalid CodeQL security severity.")
    return score


def file_path(uri):
    return unquote(urlsplit(uri).path) if uri.startswith("file://") else unquote(uri)


def primary_location(run, result):
    locations = as_array(result.get("locations"), "result locations")
    if not locations:
        raise ReportError("CodeQL result has no primary location.")
    physical = as_object(as_object(locations[0], "primary location").get("physicalLocation"), "physical location")
    artifact = as_object(physical.get("artifactLocation"), "artifact location")
    if "uri" not in artifact:
        artifacts = as_array(run.get("artifacts"), "artifacts")
        index = artifact.get("index")
        if type(index) is not int or not 0 <= index < len(artifacts):
            raise ReportError("Invalid primary artifact index.")
        artifact = as_object(as_object(artifacts[index], "artifact").get("location"), "artifact location")

    path = posixpath.normpath(file_path(as_text(artifact.get("uri"), "artifact URI")))
    base = artifact.get("uriBaseId", "%SRCROOT%")
    base = as_text(base, "artifact URI base ID")
    if path.startswith("/"):
        roots = as_object(run.get("originalUriBaseIds", {}), "URI base IDs")
        source_root = as_object(roots.get("%SRCROOT%", {}), "source root").get("uri")
        if isinstance(source_root, str) and source_root:
            root = posixpath.normpath(file_path(source_root)).rstrip("/") + "/"
            if path.startswith(root):
                path = path[len(root):]
                base = "%SRCROOT%"
    if base != "%SRCROOT%":
        path = f"{base}:{path}"
    region = as_object(physical.get("region", {}), "primary location region")
    coordinates = tuple(region.get(field) for field in ("startLine", "startColumn", "endLine", "endColumn"))
    if any(value is not None and (type(value) is not int or value < 1) for value in coordinates):
        raise ReportError("Invalid CodeQL source coordinates.")
    return path, coordinates


def parse_finding(run, result, rules):
    result = as_object(result, "result")
    rule_id = as_text(result.get("ruleId"), "result rule ID")
    if rule_id not in rules:
        raise ReportError(f"Missing metadata for CodeQL rule {rule_id!r}.")
    check_rule_reference(run, result, rule_id)
    rule = rules[rule_id]
    properties = as_object(rule.get("properties", {}), "rule properties")
    configuration = as_object(rule.get("defaultConfiguration", {}), "rule configuration")
    level = result.get("level", configuration.get("level", properties.get("problem.severity", "warning")))
    if level == "recommendation":
        level = "note"
    if not isinstance(level, str) or level not in LEVELS:
        raise ReportError(f"Invalid severity for CodeQL rule {rule_id!r}.")
    score = max(security_score(properties), security_score(as_object(result.get("properties", {}), "result properties")))
    path, region = primary_location(run, result)
    fingerprints = as_object(result.get("partialFingerprints", {}), "partial fingerprints")
    fingerprint = fingerprints.get("primaryLocationLineHash")
    if fingerprint is not None:
        fingerprint = as_text(fingerprint, "primary location fingerprint")
    elif region[0] is None:
        raise ReportError("CodeQL result has neither a fingerprint nor a source line.")
    # In-source SARIF suppressions are deliberately still counted.
    return Finding(rule_id, path, region, fingerprint, level, score)


def load_scan(file_path, language):
    try:
        report = json.loads(file_path.read_text(encoding="utf-8"), object_pairs_hook=unique_object,
                            parse_constant=reject_constant)
        report = as_object(report, "SARIF report")
        if report.get("version") != "2.1.0":
            raise ReportError("Expected SARIF version 2.1.0.")
        runs = as_array(report.get("runs"), "runs")
        if not runs:
            raise ReportError("SARIF report contains no analysis runs.")

        scan = Scan([], set(), set())
        for run in runs:
            run = as_object(run, "run")
            check_invocations(run)
            tool = as_object(run.get("tool"), "tool")
            driver = as_object(tool.get("driver"), "tool driver")
            if driver.get("name") not in ("CodeQL", "CodeQL command-line toolchain"):
                raise ReportError("Expected a CodeQL report.")
            scan.versions.add(as_text(driver.get("version", driver.get("semanticVersion")), "CodeQL version"))
            rules, enabled = rule_table(tool)
            if not any(rule_id.startswith(LANGUAGES[language]) for rule_id in enabled):
                raise ReportError(f"Missing enabled CodeQL {language} rules.")
            scan.enabled_rules.update(enabled)
            for result in as_array(run.get("results"), "results"):
                scan.findings.append(parse_finding(run, result, rules))
        return scan
    except (OSError, ValueError) as error:
        raise ReportError(f"{file_path}: {error}") from None


def compare_scans(candidate, baseline=None):
    if baseline is not None and (
        candidate.versions != baseline.versions or candidate.enabled_rules != baseline.enabled_rules
    ):
        raise ReportError("Candidate and baseline CodeQL versions or enabled rule sets differ.")
    previous = baseline.findings if baseline is not None else []
    new = Counter(finding.key for finding in candidate.findings) - Counter(finding.key for finding in previous)
    previous_blocking = Counter(finding.key for finding in previous if finding.blocking)
    blockers = []
    for finding in candidate.findings:
        if finding.blocking:
            if previous_blocking[finding.key] > 0:
                previous_blocking[finding.key] -= 1
            else:
                blockers.append(finding)
    return sum(new.values()), blockers


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--candidate-dir", required=True, type=Path, help="Directory with swift.sarif, python.sarif and actions.sarif.")
    parser.add_argument("--baseline-dir", type=Path, help="Directory with equivalent scans from pinned main.")
    args = parser.parse_args(argv)

    lines = ["CodeQL release gate", "", "| Language | Baseline findings | Candidate findings | New findings | New blocking findings |",
             "| --- | ---: | ---: | ---: | ---: |"]
    blocked = False
    try:
        if args.baseline_dir is not None and args.candidate_dir.resolve() == args.baseline_dir.resolve():
            raise ReportError("Candidate and baseline must be separate scan directories.")
        for language in LANGUAGES:
            filename = f"{language}.sarif"
            candidate = load_scan(args.candidate_dir / filename, language)
            baseline = load_scan(args.baseline_dir / filename, language) if args.baseline_dir is not None else None
            new, blockers = compare_scans(candidate, baseline)
            previous = len(baseline.findings) if baseline is not None else 0
            lines.append(f"| {language} | {previous} | {len(candidate.findings)} | {new} | {len(blockers)} |")
            for finding in blockers:
                print(f"Blocking {language} finding: {finding.rule_id!r} at {finding.path!r}:{finding.region[0]} "
                      f"(level {finding.level}, security severity {finding.security_severity:g}).")
            blocked = blocked or bool(blockers)
        lines.extend(["", "Release blocked by newly introduced CodeQL findings." if blocked else "CodeQL release gate passed."])
    except ReportError as error:
        print(f"CodeQL release gate could not verify the scans: {error}", file=sys.stderr)
        return 2

    print("\n".join(lines))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with Path(summary).open("a", encoding="utf-8") as file:
            file.write("\n".join(lines) + "\n")
    return 1 if blocked else 0


if __name__ == "__main__":
    raise SystemExit(main())
