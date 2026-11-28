#!/usr/bin/env python3
"""Fail if networking APIs appear in the app's sources outside LocalLink.

    python scripts/check_no_network.py [REPO_ROOT]

The app must never reach the internet. LocalLink is the one place allowed to talk to the
paired PC; everything else, including the packages, is scanned for the APIs that could.
Inside LocalLink only PinnedSession.swift may name raw connections or web views or make a
URLSession. The scan reads Swift only, so any Objective-C, C or C++ source under ios/ or
Packages/ is refused outright.
Comments are scanned too: stripping them would be one more way for real use to slip through.
"""

from __future__ import annotations

import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path

LOCAL_LINK = Path("ios/Sources/App/LocalLink")
SCAN_ROOTS = (Path("ios/Sources"), Path("Packages"))
FOREIGN_ROOTS = (Path("ios"), Path("Packages"))
FOREIGN_SUFFIXES = {".m", ".mm", ".h", ".c", ".cc", ".cpp", ".cxx", ".hh", ".hpp"}


# Substring matches on purpose: URLSessionConfiguration, NSUbiquitousKeyValueStore etc.
# are as forbidden as the bare names.
def _names(*names: str):
    return [(name, re.compile(re.escape(name))) for name in names]


def _imports(*modules: str):
    return [(f"import {m}", re.compile(rf"\bimport\s+{m}\b")) for m in modules]


# LocalLink may use these (HelperClient builds requests); nothing else may.
SESSION_TYPES = _names("URLSession", "URLRequest")

# Raw connections and web views: only PinnedSession.swift may name them.
RAW_CONNECTIONS = (
    _names("NSURLConnection", "NWConnection", "NWListener", "NWBrowser", "CFNetwork", "CFSocket",
           "WKWebView", "SFSafariViewController")
    + _imports("Network", "WebKit")
)

_INTERFACES = ("allowsCellularAccess", "allowsExpensiveNetworkAccess", "allowsConstrainedNetworkAccess")

# Forbidden in every file, LocalLink included: nothing the app does needs them, and several
# reach the internet on their own (iCloud, link previews, map and geocoder lookups, async images).
EVERYWHERE = (
    # Opting in is forbidden even inside LocalLink: the link is for the home Wi-Fi only.
    [(f"{name} = true", re.compile(rf"\b{name}\s*=\s*true\b")) for name in _INTERFACES]
    # Anything but a literal false could let Photos fetch an original from iCloud.
    + [("isNetworkAccessAllowed", re.compile(r"\bisNetworkAccessAllowed\s*=\s*(?!false\b)\S"))]
    + _names("NSUbiquitous", "MultipeerConnectivity", "AsyncImage", "LPLinkView", "LPMetadataProvider",
             "CLGeocoder", "MKLocalSearch", "MKDirections", "NetService", "NWPathMonitor",
             "CFStreamCreatePair", "getStreamsToHost", "getaddrinfo", "gethostbyname")
    + [("socket(", re.compile(r"\bsocket\s*\("))]
    + _imports("CloudKit", "LinkPresentation", "MapKit", "NetworkExtension", "SystemConfiguration",
               "SafariServices")
)

# The only http(s):// text outside LocalLink is the package manifests (dependency URLs), the
# tests, and the one place that builds the app's own URLs from a private address.
URL_LITERAL = [("http(s):// literal", re.compile(r"https?://"))]
URL_LITERAL_EXEMPT = (Path("Packages/GalleryCore/Sources/GalleryCore/LocalEndpoint.swift"),)

OUTSIDE_LOCAL_LINK = SESSION_TYPES + RAW_CONNECTIONS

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

# A new AVPlayer streams to AirPlay receivers by default. Whether every instance is covered
# cannot be seen from text, so this only asks that a file making one also switches it off.
PLAYER_MAKER = re.compile(r"\bAVPlayer\s*\(")
PLAYER_OPT_OUT = re.compile(r"\ballowsExternalPlayback\s*=\s*false\b")
PLAYER_TOKEN = "AVPlayer without allowsExternalPlayback = false"


@dataclass(frozen=True)
class Violation:
    path: Path
    line: int
    token: str


def _in_swiftpm_build(relative: Path) -> bool:
    # Only SwiftPM's own Packages/<name>/.build is a dependency checkout; a folder that merely
    # happens to be called .build among the app's sources is still the app's code.
    parts = relative.parts
    return len(parts) > 2 and parts[0] == "Packages" and parts[2] == ".build"


def _files(root: Path, roots: tuple[Path, ...], suffixes: set[str]):
    for scan_root in roots:
        base = root / scan_root
        for current, folders, names in os.walk(base):
            here = Path(current)
            folders[:] = sorted(f for f in folders if not _in_swiftpm_build((here / f).relative_to(root)))
            for name in sorted(names):
                if Path(name).suffix.lower() in suffixes:
                    yield here / name


def _swift_files(root: Path):
    yield from _files(root, SCAN_ROOTS, {".swift"})


def _foreign_sources(root: Path) -> list[Violation]:
    found = []
    return [
        Violation(path, 0, f"{path.suffix.lower()} source (only Swift is scanned)")
        for path in _files(root, FOREIGN_ROOTS, FOREIGN_SUFFIXES)
    ]


def _is_package_test(relative: Path) -> bool:
    return relative.parts[0] == "Packages" and "Tests" in relative.parts


def _wants_url_literal_rule(root: Path, path: Path) -> bool:
    relative = path.relative_to(root)
    return not (path.name == "Package.swift" or _is_package_test(relative) or relative in URL_LITERAL_EXEMPT)


def find_violations(root: Path) -> list[Violation]:
    link = root / LOCAL_LINK
    pinned = root / PINNED_SESSION
    found: list[Violation] = []
    for path in _swift_files(root):
        if path == pinned:
            rules = EVERYWHERE
        elif path.is_relative_to(link):
            rules = EVERYWHERE + RAW_CONNECTIONS + SESSION_MAKERS
        else:
            rules = OUTSIDE_LOCAL_LINK + EVERYWHERE
            if _wants_url_literal_rule(root, path):
                rules = rules + URL_LITERAL
        text = path.read_text(encoding="utf-8", errors="replace")
        for number, line in enumerate(text.splitlines(), start=1):
            found += [Violation(path, number, token) for token, pattern in rules
                      if pattern.search(line)]
        found += _unguarded_players(root, path, text)
    return found + _foreign_sources(root) + _missing_opt_outs(root)


def _unguarded_players(root: Path, path: Path, text: str) -> list[Violation]:
    if _is_package_test(path.relative_to(root)):
        return []
    code = [line.split("//", 1)[0] for line in text.splitlines()]
    makers = [number for number, line in enumerate(code, start=1) if PLAYER_MAKER.search(line)]
    if not makers or any(PLAYER_OPT_OUT.search(line) for line in code):
        return []
    return [Violation(path, makers[0], PLAYER_TOKEN)]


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
              "use networking APIs, nothing may opt in to cellular, expensive or constrained networks "
              "or to downloading originals, only "
              f"{PINNED_SESSION.as_posix()} may make a URLSession (it must opt out of all three) or name "
              "a raw connection or web view, and no Objective-C, C or C++ source may be added.")
        return 1
    print("No networking APIs outside LocalLink.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
