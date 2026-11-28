import subprocess
import sys
from pathlib import Path

import pytest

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


def _app_file(root, name, text):
    f = root / "ios/Sources/App" / name
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(text)
    return f


@pytest.mark.parametrize("text,token", [
    ("options.isNetworkAccessAllowed = true\n", "isNetworkAccessAllowed"),
    ("options.isNetworkAccessAllowed = allow\n", "isNetworkAccessAllowed"),
    ("AsyncImage(url: u)\n", "AsyncImage"),
    ("import LinkPresentation\n", "import LinkPresentation"),
    ("let v = LPLinkView()\n", "LPLinkView"),
    ("let g = CLGeocoder()\n", "CLGeocoder"),
    ("import MapKit\n", "import MapKit"),
    ("import NetworkExtension\n", "import NetworkExtension"),
    ("let s = NetService(domain: d, type: t, name: n)\n", "NetService"),
    ("let fd = socket(AF_INET, SOCK_STREAM, 0)\n", "socket("),
    ("let m = NWPathMonitor()\n", "NWPathMonitor"),
    ("import SystemConfiguration\n", "import SystemConfiguration"),
    ('let u = URL(string: "https://example.com/a")\n', "http(s):// literal"),
    ('let u = "http://192.168.1.2/a"\n', "http(s):// literal"),
])
def test_flags_the_wider_networking_apis_outside_locallink(tmp_path, text, token):
    _app_file(tmp_path, "Library/Thing.swift", text)
    assert [x.token for x in find_violations(tmp_path)] == [token]


def test_switching_photos_downloads_off_is_the_one_allowed_assignment(tmp_path):
    _app_file(tmp_path, "Photos/Reader.swift", "options.isNetworkAccessAllowed = false\n")
    assert find_violations(tmp_path) == []


@pytest.mark.parametrize("text,token", [
    ("options.isNetworkAccessAllowed = true\n", "isNetworkAccessAllowed"),
    ("import CloudKit\n", "import CloudKit"),
    ("let g = CLGeocoder()\n", "CLGeocoder"),
])
def test_some_apis_are_forbidden_inside_locallink_too(tmp_path, text, token):
    _pinned_session(tmp_path, text)
    assert [x.token for x in find_violations(tmp_path)] == [token]


def test_url_literals_are_allowed_where_the_app_builds_its_own_urls_and_in_manifests_and_tests(tmp_path):
    for relative in (
        "Packages/GalleryCore/Sources/GalleryCore/LocalEndpoint.swift",
        "Packages/GalleryCore/Package.swift",
        "Packages/GalleryCore/Tests/GalleryCoreTests/LocalEndpointTests.swift",
    ):
        f = tmp_path / relative
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text('let u = "https://10.0.0.5:9/v1/status"\n')
    assert find_violations(tmp_path) == []


def test_url_literals_elsewhere_in_the_packages_are_flagged(tmp_path):
    f = tmp_path / "Packages/GalleryCore/Sources/GalleryCore/Other.swift"
    f.parent.mkdir(parents=True)
    f.write_text('let u = "https://example.com"\n')
    assert [x.token for x in find_violations(tmp_path)] == ["http(s):// literal"]


def test_a_folder_named_tests_among_the_app_sources_is_not_exempt(tmp_path):
    _app_file(tmp_path, "Tests/Thing.swift", 'let u = "https://example.com"\n')
    assert [x.token for x in find_violations(tmp_path)] == ["http(s):// literal"]


@pytest.mark.parametrize("name", ["Bridge.m", "Bridge.mm", "Bridge-Header.h", "net.c", "net.cpp", "net.hpp"])
@pytest.mark.parametrize("where", ["ios/Sources/App/Native", "ios", "Packages/GalleryCore/Sources/GalleryCore"])
def test_any_objective_c_c_or_cpp_source_fails(tmp_path, name, where):
    f = tmp_path / where / name
    f.parent.mkdir(parents=True)
    f.write_text("// anything\n")
    violations = find_violations(tmp_path)
    assert [(x.path.name, x.line) for x in violations] == [(name, 0)]
    assert "only Swift is scanned" in violations[0].token


def test_foreign_sources_in_swiftpm_build_folders_are_ignored(tmp_path):
    f = tmp_path / "Packages/GalleryStore/.build/checkouts/Dep/Sources/CDep/dep.c"
    f.parent.mkdir(parents=True)
    f.write_text("int x;\n")
    assert find_violations(tmp_path) == []


def test_a_build_folder_among_the_app_sources_is_still_scanned(tmp_path):
    _app_file(tmp_path, ".build/Hidden.swift", "let s = URLSession.shared\n")
    _app_file(tmp_path, "Feature/.build/Native.m", "// x\n")
    assert sorted(x.token for x in find_violations(tmp_path)) == [
        ".m source (only Swift is scanned)", "URLSession",
    ]


@pytest.mark.parametrize("text,token", [
    ("let c = NWConnection(host: h, port: p, using: .tcp)\n", "NWConnection"),
    ("let l = try NWListener(using: .tcp)\n", "NWListener"),
    ("let b = NWBrowser(for: d, using: p)\n", "NWBrowser"),
    ("let w = WKWebView()\n", "WKWebView"),
    ("import Network\n", "import Network"),
    ("import WebKit\n", "import WebKit"),
])
def test_raw_connections_and_web_views_belong_to_pinned_session_alone(tmp_path, text, token):
    _pinned_session(tmp_path)
    _link_file(tmp_path, "HelperClient.swift", text)
    assert [(x.path.name, x.token) for x in find_violations(tmp_path)] == [("HelperClient.swift", token)]


def test_pinned_session_itself_may_name_a_raw_connection(tmp_path):
    _pinned_session(tmp_path, "import Network\nlet c: NWConnection\n")
    assert find_violations(tmp_path) == []


def test_a_file_that_makes_an_avplayer_must_switch_airplay_off(tmp_path):
    _app_file(tmp_path, "Viewer/Player.swift", "// header\nlet player = AVPlayer()\n")
    v = find_violations(tmp_path)
    assert [(x.path.name, x.line, x.token) for x in v] == [
        ("Player.swift", 2, "AVPlayer without allowsExternalPlayback = false")
    ]


def test_avplayer_with_airplay_off_passes_and_a_commented_opt_out_does_not_count(tmp_path):
    _app_file(tmp_path, "Viewer/Player.swift", "let p = AVPlayer(url: u)\np.allowsExternalPlayback = false\n")
    assert find_violations(tmp_path) == []
    _app_file(tmp_path, "Viewer/Player.swift", "let p = AVPlayer(url: u)\n// p.allowsExternalPlayback = false\n")
    assert len(find_violations(tmp_path)) == 1


def test_avplayer_layers_and_items_are_not_players(tmp_path):
    _app_file(tmp_path, "Viewer/Layer.swift", "let l: AVPlayerLayer\nlet i = AVPlayerItem(asset: a)\n")
    assert find_violations(tmp_path) == []
