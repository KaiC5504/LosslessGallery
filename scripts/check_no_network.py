#!/usr/bin/env python3
"""Fail if networking APIs appear in the Swift sources outside LocalLink.

    python scripts/check_no_network.py [REPO_ROOT]

The app must never reach the internet. LocalLink is the one place allowed to talk to the
paired PC; everything else, including the packages, is scanned for the APIs that could.
Comments are scanned too: stripping them would be one more way for real use to slip through.
"""

from __future__ import annotations

import re
import sys
from dataclasses import dataclass
from pathlib import Path

LOCAL_LINK = Path("ios/Sources/App/LocalLink")
SCAN_ROOTS = (Path("ios/Sources"), Path("Packages"))

_NAMES = (
    "URLSession", "URLRequest", "NSURLConnection", "NWConnection", "NWListener", "NWBrowser",
    "CFNetwork", "CFSocket", "WKWebView", "SFSafariViewController", "MultipeerConnectivity",
    "NSUbiquitous",
)
_MODULES = ("Network", "WebKit", "CloudKit")

# Substring matches on purpose: URLSessionConfiguration, NSUbiquitousKeyValueStore etc.
# are as forbidden as the bare names.
OUTSIDE_LOCAL_LINK = [(name, re.compile(re.escape(name))) for name in _NAMES]
OUTSIDE_LOCAL_LINK += [(f"import {m}", re.compile(rf"\bimport\s+{m}\b")) for m in _MODULES]

_INTERFACES = ("allowsCellularAccess", "allowsExpensiveNetworkAccess", "allowsConstrainedNetworkAccess")

# Opting in is forbidden even inside LocalLink: the link is for the home Wi-Fi only.
EVERYWHERE = [(f"{name} = true", re.compile(rf"\b{name}\s*=\s*true\b")) for name in _INTERFACES]

# The defaults allow all three, so the session has to say no to each of them, in code.
PINNED_SESSION = LOCAL_LINK / "PinnedSession.swift"
REQUIRED_IN_PINNED_SESSION = [(f"{name} = false", re.compile(rf"\b{name}\s*=\s*false\b")) for name in _INTERFACES]

# Only PinnedSession may make a session; one made anywhere else would skip its opt-outs and pin.
SESSION_MAKERS = [
    ("URLSession(", re.compile(r"\bURLSession\s*\(")),
    ("URLSession.init", re.compile(r"\bURLSession\s*\.\s*init\b")),
    ("URLSession.shared", re.compile(r"\bURLSession\s*\.\s*shared\b")),
    ("URLSessionConfiguration", re.compile(r"URLSessionConfiguration")),
]


@dataclass(frozen=True)
class Violation:
    path: Path
    line: int
    token: str


def _swift_files(root: Path):
    for scan_root in SCAN_ROOTS:
        base = root / scan_root
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*.swift")):
            # SwiftPM keeps dependency checkouts in .build; they are not our code.
            if ".build" not in path.relative_to(root).parts:
                yield path


def find_violations(root: Path) -> list[Violation]:
    link = root / LOCAL_LINK
    pinned = root / PINNED_SESSION
    found: list[Violation] = []
    for path in _swift_files(root):
        if path == pinned:
            rules = EVERYWHERE
        elif path.is_relative_to(link):
            rules = EVERYWHERE + SESSION_MAKERS
        else:
            rules = OUTSIDE_LOCAL_LINK + EVERYWHERE
        text = path.read_text(encoding="utf-8", errors="replace")
        for number, line in enumerate(text.splitlines(), start=1):
            found += [Violation(path, number, token) for token, pattern in rules
                      if pattern.search(line)]
    return found + _missing_opt_outs(root)


def _missing_opt_outs(root: Path) -> list[Violation]:
    path = root / PINNED_SESSION
    if not path.is_file():
        # Otherwise renaming or deleting the file would pass the check by leaving nothing to look at.
        link = root / LOCAL_LINK
        has_link_code = link.is_dir() and any(link.rglob("*.swift"))
        return [Violation(path, 0, f"missing {PINNED_SESSION.name}")] if has_link_code else []
    code = [line.split("//", 1)[0] for line in path.read_text(encoding="utf-8", errors="replace").splitlines()]
    return [Violation(path, 0, f"missing {token}") for token, pattern in REQUIRED_IN_PINNED_SESSION
            if not any(pattern.search(line) for line in code)]


def main() -> int:
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
    violations = find_violations(root)
    for v in violations:
        print(f"{v.path.relative_to(root).as_posix()}:{v.line}: {v.token}")
    if violations:
        print(f"{len(violations)} networking violation(s). Only {LOCAL_LINK.as_posix()}/ may "
              "use networking APIs, nothing may opt in to cellular, expensive or constrained networks, "
              f"and only {PINNED_SESSION.as_posix()} may make a URLSession, which must opt out of all three.")
        return 1
    print("No networking APIs outside LocalLink.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
