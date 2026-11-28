import subprocess
import sys
from pathlib import Path

from check_no_network import find_violations

_OPT_OUTS = (
    "c.allowsCellularAccess = false\n"
    "c.allowsExpensiveNetworkAccess = false\n"
    "c.allowsConstrainedNetworkAccess = false\n"
)


def _link_file(root, name, text):
    f = root / "ios/Sources/App/LocalLink" / name
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(text)
    return f


def _pinned_session(root, extra=""):
    return _link_file(root, "PinnedSession.swift", extra + _OPT_OUTS)


def test_flags_networking_outside_locallink(tmp_path):
    f = tmp_path / "ios/Sources/App/Library/Grid.swift"
    f.parent.mkdir(parents=True)
    f.write_text("let s = URLSession.shared\n")
    v = find_violations(tmp_path)
    assert [(x.path.name, x.line, x.token) for x in v] == [("Grid.swift", 1, "URLSession")]


def test_allows_networking_inside_locallink(tmp_path):
    _pinned_session(tmp_path, "let s = URLSession(configuration: URLSessionConfiguration.ephemeral)\n")
    _link_file(tmp_path, "HelperClient.swift", "var r = URLRequest(url: u)\nlet t: URLSessionTask\n")
    assert find_violations(tmp_path) == []


def test_flags_packages_too(tmp_path):
    f = tmp_path / "Packages/GalleryCore/Sources/GalleryCore/X.swift"
    f.parent.mkdir(parents=True)
    f.write_text("import Network\n")
    assert [x.token for x in find_violations(tmp_path)] == ["import Network"]


def test_flags_cellular_opt_in_inside_locallink(tmp_path):
    _pinned_session(tmp_path)
    _link_file(tmp_path, "HelperClient.swift", "c.allowsCellularAccess = true\n")
    assert [x.token for x in find_violations(tmp_path)] == ["allowsCellularAccess = true"]


def test_ignores_swiftpm_checkouts(tmp_path):
    f = tmp_path / "Packages/GalleryStore/.build/checkouts/Dep/Sources/Dep/Net.swift"
    f.parent.mkdir(parents=True)
    f.write_text("let s = URLSession.shared\n")
    assert find_violations(tmp_path) == []


def test_script_exits_nonzero_and_names_the_violation(tmp_path):
    f = tmp_path / "ios/Sources/App/Grid.swift"
    f.parent.mkdir(parents=True)
    f.write_text("// header\nlet w = WKWebView()\n")
    script = Path(__file__).resolve().parents[1] / "check_no_network.py"
    result = subprocess.run([sys.executable, str(script), str(tmp_path)],
                            capture_output=True, text=True)
    assert result.returncode == 1
    assert "ios/Sources/App/Grid.swift:2: WKWebView" in result.stdout


def test_flags_constrained_opt_in_inside_locallink(tmp_path):
    _pinned_session(tmp_path)
    _link_file(tmp_path, "HelperClient.swift", "c.allowsConstrainedNetworkAccess = true\n")
    assert [x.token for x in find_violations(tmp_path)] == ["allowsConstrainedNetworkAccess = true"]


def test_pinned_session_with_all_opt_outs_passes(tmp_path):
    _pinned_session(tmp_path, "let c = URLSessionConfiguration.ephemeral\n")
    assert find_violations(tmp_path) == []


def test_pinned_session_must_opt_out_of_every_costly_interface(tmp_path):
    f = _pinned_session(tmp_path)
    for missing in _OPT_OUTS.splitlines():
        f.write_text(_OPT_OUTS.replace(missing + "\n", ""))
        name = missing.split(".", 1)[1]
        assert [(x.path.name, x.line, x.token) for x in find_violations(tmp_path)] == [
            ("PinnedSession.swift", 0, f"missing {name}")
        ]


def test_opt_out_must_be_code_not_a_wider_name(tmp_path):
    _link_file(tmp_path, "PinnedSession.swift",
               _OPT_OUTS.replace("c.allowsCellularAccess = false", "c.allowsCellularAccess = falsehood"))
    assert [x.token for x in find_violations(tmp_path)] == ["missing allowsCellularAccess = false"]


def test_commented_out_opt_out_does_not_count(tmp_path):
    _link_file(tmp_path, "PinnedSession.swift",
               _OPT_OUTS.replace("c.allowsExpensiveNetworkAccess", "// c.allowsExpensiveNetworkAccess"))
    assert [x.token for x in find_violations(tmp_path)] == ["missing allowsExpensiveNetworkAccess = false"]


def test_locallink_without_pinned_session_fails(tmp_path):
    _link_file(tmp_path, "Other.swift", "let x = 1\n")
    assert [(x.path.name, x.line, x.token) for x in find_violations(tmp_path)] == [
        ("PinnedSession.swift", 0, "missing PinnedSession.swift")
    ]


def test_renamed_pinned_session_fails(tmp_path):
    f = _pinned_session(tmp_path, "let s = URLSession(configuration: c)\n")
    f.rename(f.with_name("Session.swift"))
    tokens = [x.token for x in find_violations(tmp_path)]
    assert "missing PinnedSession.swift" in tokens
    assert "URLSession(" in tokens


def test_no_locallink_code_needs_no_pinned_session(tmp_path):
    f = tmp_path / "ios/Sources/App/Library/Grid.swift"
    f.parent.mkdir(parents=True)
    f.write_text("let x = 1\n")
    assert find_violations(tmp_path) == []


def test_only_pinned_session_may_make_a_session(tmp_path):
    _pinned_session(tmp_path)
    makers = {
        "let s = URLSession(configuration: c)\n": "URLSession(",
        "let s = URLSession.init(configuration: c)\n": "URLSession.init",
        "let s = URLSession.shared\n": "URLSession.shared",
        "let s = URLSession . shared\n": "URLSession.shared",
        "let c = URLSessionConfiguration.default\n": "URLSessionConfiguration",
    }
    for text, token in makers.items():
        _link_file(tmp_path, "HelperClient.swift", text)
        assert [(x.path.name, x.line, x.token) for x in find_violations(tmp_path)] == [
            ("HelperClient.swift", 1, token)
        ], text


def test_session_makers_in_subfolders_of_locallink_are_flagged_too(tmp_path):
    _pinned_session(tmp_path)
    _link_file(tmp_path, "Extra/Second.swift", "let s = URLSession.shared\n")
    assert [x.token for x in find_violations(tmp_path)] == ["URLSession.shared"]
