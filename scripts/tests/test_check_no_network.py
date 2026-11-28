import subprocess
import sys
from pathlib import Path

from check_no_network import find_violations


def test_flags_networking_outside_locallink(tmp_path):
    f = tmp_path / "ios/Sources/App/Library/Grid.swift"
    f.parent.mkdir(parents=True)
    f.write_text("let s = URLSession.shared\n")
    v = find_violations(tmp_path)
    assert [(x.path.name, x.line, x.token) for x in v] == [("Grid.swift", 1, "URLSession")]


def test_allows_networking_inside_locallink(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/HelperClient.swift"
    f.parent.mkdir(parents=True)
    f.write_text("let s = URLSession.shared\n")
    assert find_violations(tmp_path) == []


def test_flags_packages_too(tmp_path):
    f = tmp_path / "Packages/GalleryCore/Sources/GalleryCore/X.swift"
    f.parent.mkdir(parents=True)
    f.write_text("import Network\n")
    assert [x.token for x in find_violations(tmp_path)] == ["import Network"]


def test_flags_cellular_opt_in_inside_locallink(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/HelperClient.swift"
    f.parent.mkdir(parents=True)
    f.write_text("c.allowsCellularAccess = true\n")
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
    f = tmp_path / "ios/Sources/App/LocalLink/HelperClient.swift"
    f.parent.mkdir(parents=True)
    f.write_text("c.allowsConstrainedNetworkAccess = true\n")
    assert [x.token for x in find_violations(tmp_path)] == ["allowsConstrainedNetworkAccess = true"]


_OPT_OUTS = (
    "c.allowsCellularAccess = false\n"
    "c.allowsExpensiveNetworkAccess = false\n"
    "c.allowsConstrainedNetworkAccess = false\n"
)


def test_pinned_session_with_all_opt_outs_passes(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/PinnedSession.swift"
    f.parent.mkdir(parents=True)
    f.write_text("let c = URLSessionConfiguration.ephemeral\n" + _OPT_OUTS)
    assert find_violations(tmp_path) == []


def test_pinned_session_must_opt_out_of_every_costly_interface(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/PinnedSession.swift"
    f.parent.mkdir(parents=True)
    for missing in _OPT_OUTS.splitlines():
        f.write_text(_OPT_OUTS.replace(missing + "\n", ""))
        name = missing.split(".", 1)[1]
        assert [(x.path.name, x.line, x.token) for x in find_violations(tmp_path)] == [
            ("PinnedSession.swift", 0, f"missing {name}")
        ]


def test_opt_out_must_be_code_not_a_wider_name(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/PinnedSession.swift"
    f.parent.mkdir(parents=True)
    f.write_text(_OPT_OUTS.replace("c.allowsCellularAccess = false", "c.allowsCellularAccess = falsehood"))
    assert [x.token for x in find_violations(tmp_path)] == ["missing allowsCellularAccess = false"]


def test_no_pinned_session_means_no_opt_out_check(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/Other.swift"
    f.parent.mkdir(parents=True)
    f.write_text("let x = 1\n")
    assert find_violations(tmp_path) == []


def test_commented_out_opt_out_does_not_count(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/PinnedSession.swift"
    f.parent.mkdir(parents=True)
    f.write_text(_OPT_OUTS.replace("c.allowsExpensiveNetworkAccess", "// c.allowsExpensiveNetworkAccess"))
    assert [x.token for x in find_violations(tmp_path)] == ["missing allowsExpensiveNetworkAccess = false"]
