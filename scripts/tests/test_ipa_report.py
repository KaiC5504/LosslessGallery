from ipa import failures

LOG = "\n".join([
    "Checks\tChecks\t2026-11-28T11:28:01.1234567Z /Users/runner/work/LosslessGallery/LosslessGallery/"
    "Packages/GalleryCore/Tests/GalleryCoreTests/SSIMTests.swift:12: error: -[SSIMTests testFlat] : "
    "XCTAssertEqual failed",
    "Checks\tChecks\t2026-11-28T11:28:02.0000000Z error: failed checks: GalleryCore",
    "Signed build\tEvery compile error\t2026-11-28T11:30:00.0000000Z ios/Sources/App/A.swift:3:5: "
    "error: cannot find 'x' in scope",
    "Signed build\tEvery compile error\t2026-11-28T11:30:00.1000000Z ios/Sources/App/B.swift:9:1: "
    "error: missing return",
    "Signed build\tEvery compile error\t2026-11-28T11:30:00.2000000Z ios/Sources/App/A.swift:3:5: "
    "error: cannot find 'x' in scope",
    "Signed build\tCreate signing files\t2026-11-28T11:29:00.0000000Z \x1b[31mNo matching profile\x1b[0m",
])


def test_every_failed_step_reports_all_its_errors_once():
    found = {name: (errors, tail) for name, errors, tail in failures(LOG)}

    assert found["Checks / Checks"][0] == [
        "Packages/GalleryCore/Tests/GalleryCoreTests/SSIMTests.swift:12: error: -[SSIMTests testFlat] : "
        "XCTAssertEqual failed",
        "error: failed checks: GalleryCore",
    ]
    assert found["Signed build / Every compile error"][0] == [
        "ios/Sources/App/A.swift:3:5: error: cannot find 'x' in scope",
        "ios/Sources/App/B.swift:9:1: error: missing return",
    ]


def test_a_step_without_error_lines_keeps_its_tail():
    found = {name: (errors, tail) for name, errors, tail in failures(LOG)}

    assert found["Signed build / Create signing files"] == ([], ["No matching profile"])
