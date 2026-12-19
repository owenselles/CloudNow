"""Validate TestFlight build numbers and decode user-entered testing notes."""

import re


BUILD_NUMBER_PATTERN = re.compile(r"[1-9][0-9]{0,3}(?:\.(?:0|[1-9][0-9]?)){0,2}")
BUILD_NUMBER_DESCRIPTION = "Use a positive integer or a dotted build number such as 12, 12.1, or 12.1.2."


def is_valid_build_number(value):
    return BUILD_NUMBER_PATTERN.fullmatch(value) is not None


def decode_what_to_test(value):
    """Interpret escaped newlines and backslashes while keeping other text intact."""
    value = value.replace("\r\n", "\n").replace("\r", "\n")
    return re.sub(r"\\([\\n])", lambda match: "\n" if match.group(1) == "n" else "\\", value)
