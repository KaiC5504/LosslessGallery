# Lossless Gallery Phase 1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An iPhone app that shows all the owner's videos, converts chosen ones to AV1 on a paired PC over home Wi-Fi (or to HEVC on the phone), verifies every result on the phone, stores it in a self-describing vault, and only then offers to delete the original from Photos.

**Architecture:** One repo, three deliverables. The iOS app (SwiftUI) sits on two local Swift packages: `GalleryCore` (pure Swift, every rule and format, tested on Windows) and `GalleryStore` (SQLite index and job queue, tested in macOS CI). `helper/` is a Python program that drives the user's ffmpeg and serves the paired HTTPS link. One hand-dispatched GitHub Actions workflow runs the checks and produces an encrypted ad hoc IPA.

**Tech Stack:** Swift 5 language mode, SwiftUI, iOS 26+, XcodeGen, GRDB.swift 7, PhotoKit, AVFoundation, VideoToolbox, VisionKit. Python 3.12+, aiohttp, cryptography, qrcode, pytest. ffmpeg 7+ with libsvtav1 and libvmaf. codemagic-cli-tools (signing), pymobiledevice3 (install).

**Spec:** `docs/superpowers/specs/2026-11-28-lossless-gallery-design.md`

## Global Constraints

- **No internet, ever.** Only files under `ios/Sources/App/LocalLink/` may reference networking APIs. Connections go to private-range IP literals only, never hostnames, with cellular, expensive and constrained interfaces disallowed.
- **Never delete an original** unless its converted version passed verification on the phone and the owner confirmed. The PC's word is never enough.
- **Original resolution is kept.** No scaling anywhere.
- **Licences in the app:** BSD, MIT, Apache only. The helper calls the user's own ffmpeg and bundles none.
- **Identity:** app `LosslessGallery`, display name `Lossless Gallery`, bundle id `com.kaichuan.losslessgallery`, repo `KaiC5504/LosslessGallery` (public), licence Apache-2.0, iOS deployment target `26.0`, iPhone only.
- **Project shape:** Swift 5 language mode, XcodeGen (`ios/project.yml`), no committed `.xcodeproj`, no project-level xcconfig.
- **Vault:** masters and sidecars under `Documents/Vault`, excluded from backup. The database is rebuildable from sidecars. Thumbnails under `Caches`. Staging under `Application Support/Staging`.
- **Stay in Photos:** special videos (slow-motion, Cinematic, spatial, ProRes, unknown codecs, more than one audio track, non-AAC audio), failed conversions and untouched items are never copied into the vault.
- **Helper manners:** background priority and half the logical cores by default; `--full-speed` lifts both.
- **Build loop:** there is no Mac. Device checks are IPAs built by `.github/workflows/ipa.yml`, which runs only when dispatched by `scripts/ipa.py`. It is the only workflow. The plain IPA is never uploaded; the artifact is encrypted. Check a run with one `gh run view`, never `gh run watch` or a polling loop.
- **Heavy local jobs** (encodes, VMAF) run at low priority on a subset of cores.
- **Comments:** explain why, not what; none where the code is clear.
- **Secrets:** never commit or print `CERT_KEY_B64`, the `.p8`, `IPA_PASSPHRASE` or pairing tokens.

Decisions this plan makes beyond the spec:

- Photos reads use `isNetworkAccessAllowed = false`. An original that is not on the device is reported, not downloaded.
- All transfers run with the app open, downloads included: a result downloads in seconds on Wi-Fi, so background transfer is not built.
- The `Outbox`/`Inbox` folder mode for cable and manual copies is not in this plan. The job protocol is file-in, file-out so it can be added later.
- A verified result is written to the vault at once. "Compare before committing" means before deleting the original: the compare view stays available until then.
- The signing environment in GitHub is named `signing`.

## Review Focus

1. **Original unreadable mid-read** (Photos returns an error, or the file is not on the device): the job fails with a clear reason, no partial file is left, the original is untouched. Test in Task 2 (`StagedWriteTests`), used by Task 3.
2. **Phone runs out of space** before a result is downloaded: the job fails with "not enough free space", nothing partial reaches the vault. Test in Task 7.
3. **Helper restarted or PC slept mid-job** (the helper answers 404 for a job the phone thinks is running): the phone re-uploads, at most twice, and never sticks. Tests in Tasks 6 and 9.
4. **The PC's address changed** (DHCP): the phone says the PC cannot be reached and offers re-pairing; queued jobs survive. Test in Task 6.
5. **Asset edited or deleted in Photos after verification:** it is not offered for deletion until re-verified. Test in Task 11.

---

## File structure

```
.github/workflows/ipa.yml            checks + encrypted ad hoc IPA, dispatch only
scripts/ipa.py                       build / status / install from the PC
scripts/ipa-requirements.txt         hash-pinned codemagic-cli-tools
scripts/check_no_network.py          fails if networking appears outside LocalLink
scripts/make_icon.py                 generates the 1024 px icon (no alpha)
Packages/GalleryCore/                pure Swift: formats, rules, state machines
Packages/GalleryStore/               GRDB index and job queue
ios/project.yml
ios/Sources/App/
  LosslessGalleryApp.swift, RootView.swift, AppEnvironment.swift
  Onboarding/  Photos/  Vault/  Library/  Viewer/
  LocalLink/   (the only networking code)
  Pairing/  Jobs/  Verify/  Convert/  Compare/  Delete/  Storage/  Settings/
helper/
  pyproject.toml
  src/lgallery_helper/  ffmpeg.py encode.py vmaf.py priority.py pairing.py jobs.py netcheck.py server.py cli.py
  tests/
docs/acceptance-phase1.md
```

The app's device tests use a **Developer** section in Settings, present in all Phase 1 builds.

---

## Milestone A: foundation

### Task 1: Repo, empty app, IPA pipeline

**Files:**
- Create: `.gitignore`, `LICENSE`, `README.md`, `CLAUDE.md`
- Create: `ios/project.yml`, `ios/Sources/App/LosslessGalleryApp.swift`, `ios/Sources/App/RootView.swift`, `ios/Sources/App/PrivacyInfo.xcprivacy`, `ios/Sources/App/Assets.xcassets/AppIcon.appiconset/{Contents.json,icon-1024.png}`
- Create: `scripts/make_icon.py`, `scripts/check_no_network.py`, `scripts/tests/test_check_no_network.py`, `scripts/ipa.py`, `scripts/ipa-requirements.txt`
- Create: `.github/workflows/ipa.yml`

**Interfaces:**
- Produces: `python scripts/ipa.py build [--create-signing] [--checks-only]`, `status <run-id>`, `install <run-id>`; `find_violations(root: Path) -> list[Violation]` with `Violation(path: Path, line: int, token: str)`.

Sources to copy from, in `C:\Users\KaiChuan\.claude\skills\ios-testflight\`: `templates/project.yml`, `templates/testflight.yml`, `templates/testflight-requirements.txt`, `scripts/testflight.py`, `templates/CLAUDE-section.md`.

- [ ] **Step 1: `git init` on `main`; write `.gitignore`** with `samples/`, `build/`, `*.xcodeproj/`, `ios/Generated/`, `.build/`, `.venv/`, `__pycache__/`, `*.ipa`, `*.ipa.enc`. Add the Apache-2.0 `LICENSE`.

- [ ] **Step 2: Write the failing lint test** `scripts/tests/test_check_no_network.py`:

```python
def test_flags_networking_outside_locallink(tmp_path):
    f = tmp_path / "ios/Sources/App/Library/Grid.swift"
    f.parent.mkdir(parents=True); f.write_text("let s = URLSession.shared\n")
    v = find_violations(tmp_path)
    assert [(x.path.name, x.line, x.token) for x in v] == [("Grid.swift", 1, "URLSession")]

def test_allows_networking_inside_locallink(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/PinnedSession.swift"
    f.parent.mkdir(parents=True); f.write_text("let s = URLSession.shared\n")
    assert find_violations(tmp_path) == []

def test_flags_packages_too(tmp_path):
    f = tmp_path / "Packages/GalleryCore/Sources/GalleryCore/X.swift"
    f.parent.mkdir(parents=True); f.write_text("import Network\n")
    assert [x.token for x in find_violations(tmp_path)] == ["import Network"]

def test_flags_cellular_opt_in_inside_locallink(tmp_path):
    f = tmp_path / "ios/Sources/App/LocalLink/PinnedSession.swift"
    f.parent.mkdir(parents=True); f.write_text("c.allowsCellularAccess = true\n")
    assert [x.token for x in find_violations(tmp_path)] == ["allowsCellularAccess = true"]
```

- [ ] **Step 3: Run it.** `uvx pytest scripts/tests -q` → FAIL, `find_violations` not defined.

- [ ] **Step 4: Implement `scripts/check_no_network.py`.** Scans `*.swift` under `ios/Sources` and `Packages`. Forbidden everywhere except `ios/Sources/App/LocalLink/`: `URLSession`, `URLRequest`, `NSURLConnection`, `import Network`, `NWConnection`, `NWListener`, `NWBrowser`, `CFNetwork`, `CFSocket`, `import WebKit`, `WKWebView`, `SFSafariViewController`, `MultipeerConnectivity`, `import CloudKit`, `NSUbiquitous`. Forbidden inside LocalLink too: `allowsCellularAccess = true`, `allowsExpensiveNetworkAccess = true`. As a script it prints each violation and exits 1 if any.

- [ ] **Step 5: Run it.** `uvx pytest scripts/tests -q` → 4 passed.

- [ ] **Step 6: Write `ios/project.yml`** from the template with `__APP__` = `LosslessGallery`, `__BUNDLE_ID__` = `com.kaichuan.losslessgallery`. Add to the Info.plist properties: `CFBundleDisplayName: Lossless Gallery`, `UIFileSharingEnabled: true`, `LSSupportsOpeningDocumentsInPlace: true`.

- [ ] **Step 7: Write the app shell.** `RootView` shows the name and `CFBundleVersion`. On launch the app creates `Documents/READ ME.txt` if missing, containing "This folder is your Lossless Gallery vault. Do not delete or rename files here." and a `Created:` line with the ISO-8601 time. `PrivacyInfo.xcprivacy` declares UserDefaults `CA92.1`, disk space `E174.1`, file timestamps `C617.1`, no tracking, no collected data. `scripts/make_icon.py` writes a 1024×1024 RGB PNG with Pillow.

- [ ] **Step 8: Write `.github/workflows/ipa.yml`** from `templates/testflight.yml` with these changes:
  - `name: IPA`; inputs `sha`, `create_signing`, `checks_only` (boolean, default false); `environment: signing`; `concurrency.group: ipa`.
  - Remove `ASC_APP_ID`, `BUILD_NUMBER_FLOOR`, "Pick the build number", "Upload to TestFlight" and the whole `processed` job.
  - After checkout add a **Checks** step: `python scripts/check_no_network.py`, then `swift test --package-path Packages/GalleryCore` and `swift test --package-path Packages/GalleryStore`, each only if the folder exists. Every later step carries `if: ${{ !inputs.checks_only }}`.
  - `fetch-signing-files` uses `--type IOS_APP_ADHOC`.
  - Build number: `BUILD_NUMBER=$(date -u +%y%m%d%H%M)`.
  - After "Build IPA": `openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -in "$IPA" -out "$RUNNER_TEMP/LosslessGallery.ipa.enc" -pass env:IPA_PASSPHRASE` (secret passed to this step only), then `actions/upload-artifact` (pinned SHA) with name `ipa-encrypted`, that one file, `retention-days: 7`.
  - Pin every action to the commit SHA of its current release.

- [ ] **Step 9: Write `scripts/ipa.py`** from `scripts/testflight.py`: `REPO = "KaiC5504/LosslessGallery"`, `WORKFLOW = "ipa.yml"`, `ENVIRONMENT = "signing"`, required secrets are the five signing names plus `IPA_PASSPHRASE`. Keep its checks (clean tree, HEAD equals `origin/main`, environment present). `install <run-id>`: `gh run download` into `build/ipa/`, decrypt with the passphrase from `LG_IPA_PASSPHRASE` or `%USERPROFILE%\.lossless-gallery\ipa-passphrase` (never echoed), run `uvx pymobiledevice3 apps install <ipa>`, then delete both files.

- [ ] **Step 10: Write `CLAUDE.md`** from `templates/CLAUDE-section.md`, rewritten for this loop: no Mac, no TestFlight, `ipa.py build → status → install`, Windows tests for `GalleryCore` and the helper, the no-internet rule, the comment style.

- [ ] **Step 11: Commit.** `git add -A && git commit -m "chore: app shell, IPA pipeline, no-network check"`

- [ ] **Step 12: OWNER.** Give these one at a time and verify each:
  1. Create the repo: `gh repo create KaiC5504/LosslessGallery --public --source . --push`.
  2. Environment and secrets: manual-steps §5 with the environment name `signing` (`set-secrets.ps1 ... -Environment signing`), plus a new secret `IPA_PASSPHRASE` (a long random string, also saved to the password manager and to `%USERPROFILE%\.lossless-gallery\ipa-passphrase`). Verify: `gh secret list --env signing -R KaiC5504/LosslessGallery` lists six names.
  3. Plug the iPhone into the PC and tap **Trust**. Verify: `uvx pymobiledevice3 usbmux list` shows the device.

- [ ] **Step 13: First build.** `python scripts/ipa.py build --create-signing`, then `status <id>` once it should be done (about 10 minutes), then `install <id>`.

- [ ] **Step 14: Device test.** The owner opens the app and sees the name and a build number. Files → On My iPhone → Lossless Gallery contains `READ ME.txt`. Build and install again: the `Created:` line is unchanged.

If the install over USB fails, stop and report: the fallback (an over-the-air install link) is a design change for the owner to approve.

---

### Task 2: GalleryCore and GalleryStore

**Files:**
- Create: `Packages/GalleryCore/Package.swift`, `Sources/GalleryCore/{Model,SidecarCodec,VaultLayout,SHA256Stream,StagedWrite,VaultScanner,Job}.swift`
- Test: `Packages/GalleryCore/Tests/GalleryCoreTests/{SidecarCodecTests,VaultLayoutTests,SHA256StreamTests,StagedWriteTests,VaultScannerTests,JobTransitionTests}.swift`
- Create: `Packages/GalleryStore/Package.swift`, `Sources/GalleryStore/GalleryDatabase.swift`
- Test: `Packages/GalleryStore/Tests/GalleryStoreTests/GalleryDatabaseTests.swift`
- Modify: `ios/project.yml` (add both packages as dependencies of the app target)

**Interfaces (produced, used by every later task):**

```swift
// Model.swift — all public, Codable, Equatable, Sendable
enum MediaKind: String { case video, photo }
enum CompressionLevel: String { case exact, looksIdentical, untouched }
enum RenditionRole: String { case original, edited }

struct Sidecar {
    static let currentSchema = 1
    var schemaVersion: Int
    var itemID: UUID
    var photosLocalIdentifier: String?
    var originalFilename: String
    var captureDate: Date?
    var latitude: Double?, longitude: Double?
    var cameraMake: String?, cameraModel: String?
    var isFavorite: Bool
    var mediaKind: MediaKind
    var renditions: [Rendition]
}
struct Rendition {
    var role: RenditionRole
    var masterFilename: String          // relative to the sidecar's folder
    var level: CompressionLevel
    var codec: String                   // "av1", "hevc", "h264"
    var originalSize: Int64, masterSize: Int64
    var originalSHA256: String, masterSHA256: String   // lowercase hex
    var pixelWidth: Int, pixelHeight: Int
    var durationSeconds: Double, frameCount: Int
    var originalDeletedAt: Date?
    var verification: VerificationRecord?
}
struct VerificationRecord {
    var verifiedAt: Date
    var decodedFrameCount: Int
    var frameCountMatches: Bool, timestampsMatch: Bool, audioIdentical: Bool
    var ssimMean: Double, ssimWorst: Double
    var ssimMeanThreshold: Double, ssimWorstThreshold: Double
    var helperVMAFMean: Double?, helperVMAFWorst1Percent: Double?
    var encoder: String                 // "av1_nvenc cq=30", "videotoolbox hevc x0.5"
    var passed: Bool
    var failureReason: String?
}

enum SidecarCodec {                     // pretty-printed, sorted keys, ISO-8601 dates
    static func encode(_ s: Sidecar) throws -> Data
    static func decode(_ d: Data) throws -> Sidecar      // throws .unsupportedSchema(Int) if newer
}

struct VaultLayout {
    let root: URL                                         // .../Documents/Vault
    func folder(for captureDate: Date?) -> URL            // root/2026/2026-06 in UTC, or root/undated
    func baseName(originalFilename: String, itemID: UUID) -> String
    func sidecarURL(for s: Sidecar) -> URL                // <folder>/<base>.json
    func masterURL(for s: Sidecar, role: RenditionRole, fileExtension: String) -> URL
}

struct SHA256Stream {
    init(); mutating func update(_ d: Data); func finalizeHex() -> String
    static func hashFile(at url: URL, chunkSize: Int = 1 << 20) throws -> String
}

enum StagedWrite {    // writes chunks to a file while hashing; deletes the file if the stream throws
    static func write(chunks: AsyncThrowingStream<Data, Error>, to url: URL) async throws -> (size: Int64, sha256: String)
}

struct ScannedSidecar { var relativePath: String; var sidecar: Sidecar }
struct VaultScanReport {
    var sidecars: [ScannedSidecar]
    var missingMasters: [String], sizeMismatches: [String]     // "<sidecar path>#<role>"
    var orphanFiles: [String], unreadableSidecars: [String]
}
enum VaultScanner { static func scan(layout: VaultLayout) throws -> VaultScanReport }

enum JobRoute: String { case pcAV1, phoneHEVC }
enum JobState: String { case queued, uploading, encodingOnPC, downloading, convertingOnPhone, verifying, committed, failed, cancelled }
enum JobEvent: Equatable { case start, uploadFinished, encodeFinished, downloadFinished, conversionFinished,
                           verificationPassed, verificationFailed(String), error(String), cancel, retry, interrupted }
struct Job: Identifiable {
    var id: UUID                        // also the helper's job id
    var photosLocalIdentifier: String
    var role: RenditionRole
    var route: JobRoute
    var preset: String                  // "balanced" | "smaller"
    var state: JobState
    var bytesDone: Int64, bytesTotal: Int64
    var originalSHA256: String?         // set as soon as the original has been read in full
    var attempts: Int
    var lastError: String?
    var createdAt: Date, updatedAt: Date
}
enum JobTransition {
    static func next(from: JobState, route: JobRoute, on: JobEvent) throws -> JobState   // throws JobTransitionError.illegal
}
```

```swift
// GalleryStore
struct ItemRecord { var sidecar: Sidecar; var sidecarRelativePath: String }
final class GalleryDatabase {
    init(url: URL) throws                       // WAL, runs migrations
    static func inMemory() throws -> GalleryDatabase
    func upsert(_ sidecar: Sidecar, sidecarRelativePath: String) throws
    func rebuildIndex(from scanned: [ScannedSidecar]) throws     // one transaction
    func items() throws -> [ItemRecord]                          // captureDate descending, nil last
    func item(photosLocalIdentifier: String) throws -> ItemRecord?
    func observeItems() -> AsyncStream<[ItemRecord]>
    func enqueue(_ job: Job) throws
    func jobs(in states: Set<JobState>? = nil) throws -> [Job]   // createdAt ascending
    func apply(_ event: JobEvent, toJob id: UUID) throws -> Job  // read, transition, write in one transaction
    func updateProgress(job id: UUID, bytesDone: Int64, bytesTotal: Int64) throws
    func setOriginalHash(job id: UUID, sha256: String) throws
    func recoverInterruptedJobs() throws -> [Job]                // applies .interrupted to every non-terminal job
}
```

Transition table (anything not listed throws):

| From | Event | To |
| --- | --- | --- |
| queued | start | uploading (pcAV1) / convertingOnPhone (phoneHEVC) |
| uploading | uploadFinished | encodingOnPC |
| encodingOnPC | encodeFinished | downloading |
| downloading | downloadFinished | verifying |
| convertingOnPhone | conversionFinished | verifying |
| verifying | verificationPassed | committed |
| verifying | verificationFailed | failed |
| any except committed, failed, cancelled | error | failed |
| any except committed, failed, cancelled | cancel | cancelled |
| failed, cancelled | retry | queued (attempts + 1) |
| convertingOnPhone | interrupted | queued |
| queued, uploading, encodingOnPC, downloading, verifying | interrupted | unchanged |

- [ ] **Step 1: Package manifests.** `GalleryCore`: tools 5.9, `platforms: [.iOS("26.0"), .macOS(.v14)]`, Swift 5 language mode, dependency `swift-crypto` only `.when(platforms: [.windows, .linux])`; `SHA256Stream` uses `#if canImport(CryptoKit)`. `GalleryStore`: depends on `GalleryCore` and `https://github.com/groue/GRDB.swift` from `7.0.0`; commit `Package.resolved`.

- [ ] **Step 2: Write the failing GalleryCore tests.** Assertions to pin:

```swift
// VaultLayoutTests
let id = UUID(uuidString: "3F2A9C1E-0000-4000-8000-000000000001")!
let date = ISO8601DateFormatter().date(from: "2026-06-27T12:26:44Z")!
XCTAssertEqual(layout.folder(for: date).path, root.appendingPathComponent("2026/2026-06").path)
XCTAssertEqual(layout.folder(for: nil).lastPathComponent, "undated")
XCTAssertEqual(layout.baseName(originalFilename: "IMG_1188.MOV", itemID: id), "IMG_1188-3f2a9c1e")
XCTAssertEqual(layout.baseName(originalFilename: "a/b:c?.mov", itemID: id), "a_b_c_-3f2a9c1e")
XCTAssertEqual(layout.masterURL(for: s, role: .original, fileExtension: "mp4").lastPathComponent, "IMG_1188-3f2a9c1e.mp4")
XCTAssertEqual(layout.masterURL(for: s, role: .edited, fileExtension: "mp4").lastPathComponent, "IMG_1188-3f2a9c1e.edited.mp4")
// baseName keeps [A-Za-z0-9 _.-], replaces the rest with "_", drops the extension, caps the stem at 60 characters

// SHA256StreamTests
XCTAssertEqual(hex(of: "abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
XCTAssertEqual(hex(of: ""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
// a 3 MB file hashed in 1 MB chunks equals the one-shot hash

// SidecarCodecTests: round-trip equality; schemaVersion 2 throws .unsupportedSchema(2)

// StagedWriteTests (Review Focus 1)
// a stream that yields two chunks then throws: the error is rethrown and the file does not exist afterwards
// a stream of "ab","c": size 3, sha256 == hash of "abc", file contents "abc"

// VaultScannerTests in a temp folder: one good item; one sidecar whose master is missing;
// one master with a different size; one stray file; one sidecar with invalid JSON
// → each lands in its own report list and nowhere else

// JobTransitionTests: every row of the table; three illegal pairs throw (committed+start, queued+uploadFinished, uploading+conversionFinished)
```

- [ ] **Step 3: Run.** `swift test --package-path Packages/GalleryCore` → FAIL to compile.

- [ ] **Step 4: Implement GalleryCore** to the interfaces above.

- [ ] **Step 5: Run.** `swift test --package-path Packages/GalleryCore` → all pass on Windows.

- [ ] **Step 6: Write GalleryStore and its tests.** Schema: `item(id TEXT PRIMARY KEY, photosLocalIdentifier TEXT, captureDate DATETIME, sidecarRelativePath TEXT NOT NULL, sidecarJSON BLOB NOT NULL)` with indexes on `photosLocalIdentifier` and `captureDate`; `job` with one column per `Job` field. Tests on `inMemory()`: `items()` order with a nil date last; `upsert` twice keeps one row; `rebuildIndex` replaces everything; `apply(.start)` persists the new state; an illegal event throws and leaves the row unchanged; `recoverInterruptedJobs` moves `convertingOnPhone` to `queued` and leaves `uploading` alone.

- [ ] **Step 7: Commit, push, run the checks in CI.** `python scripts/ipa.py build --checks-only`, then `status <id>` → the Checks step passes for both packages.

---

### Task 3: Onboarding, Photos access, import into the vault

**Files:**
- Create: `ios/Sources/App/AppEnvironment.swift`, `Onboarding/OnboardingView.swift`, `Photos/PhotoLibrary.swift`, `Photos/OriginalReader.swift`, `Photos/AssetMetadata.swift`, `Vault/VaultWriter.swift`, `Settings/SettingsView.swift`, `Settings/DeveloperView.swift`
- Create: `Packages/GalleryCore/Sources/GalleryCore/Convertibility.swift`
- Test: `Packages/GalleryCore/Tests/GalleryCoreTests/ConvertibilityTests.swift`
- Modify: `ios/project.yml` (add `NSPhotoLibraryUsageDescription`)

**Interfaces:**
- Consumes: `VaultLayout`, `StagedWrite`, `SidecarCodec`, `GalleryDatabase`.
- Produces:

```swift
// GalleryCore
struct TrackInventory { var videoCodecs: [String]; var audioCodecs: [String] }   // four-character codes
enum Convertibility: Equatable { case convertible; case special(String) }
enum ConvertibilityRule {
    static func evaluate(subtypes: Set<String>, tracks: TrackInventory) -> Convertibility
}

// App
final class AppEnvironment: ObservableObject {     // built once in LosslessGalleryApp
    let layout: VaultLayout; let database: GalleryDatabase; let photos: PhotoLibrary; let vault: VaultWriter
}
final class PhotoLibrary: ObservableObject {
    @Published private(set) var status: PHAuthorizationStatus
    @Published private(set) var videos: [PHAsset]                 // creationDate descending, kept current by a change observer
    func requestAccess() async
}
enum OriginalReader {
    static func resource(for asset: PHAsset, role: RenditionRole) -> PHAssetResource?   // .video / .fullSizeVideo
    static func chunks(of r: PHAssetResource, chunkSize: Int = 4 << 20) -> AsyncThrowingStream<Data, Error>
    static func inventory(of asset: PHAsset) async throws -> (subtypes: Set<String>, tracks: TrackInventory)
}
final class VaultWriter {
    func importUntouched(asset: PHAsset) async throws -> Sidecar
    func commit(stagedFile: URL, asset: PHAsset, role: RenditionRole, level: CompressionLevel, codec: String,
                originalSHA256: String, originalSize: Int64, verification: VerificationRecord) async throws -> Sidecar
    func remove(itemID: UUID) throws                                // deletes masters, sidecar and index row
}
```

Rules for `ConvertibilityRule` (first match wins, the string is shown to the owner): subtype `highFrameRate` → "slow-motion video"; `cinematic` → "Cinematic video"; `spatial` → "spatial video"; video track count ≠ 1 → "unusual video tracks"; video codec not in `hvc1`, `hev1`, `avc1` → "unsupported video format (<code>)"; more than one audio track → "more than one audio track"; an audio codec other than `mp4a` → "unsupported audio format (<code>)"; otherwise convertible. Zero audio tracks is convertible.

- [ ] **Step 1: Write `ConvertibilityTests`** with one case per rule plus: `hvc1` + one `mp4a` → convertible; `avc1` + no audio → convertible; `apch` → "unsupported video format (apch)"; `hvc1` + `mp4a` + `apac` → "more than one audio track".
- [ ] **Step 2: Run** → FAIL; **implement**; **run** → pass on Windows.
- [ ] **Step 3: Implement `OriginalReader.chunks`.** `PHAssetResourceManager.requestData` with `isNetworkAccessAllowed = false`; the data handler re-slices into `chunkSize` pieces and blocks on a semaphore until the consumer has taken each one, so a slow consumer never makes it buffer the file.
- [ ] **Step 4: Implement `VaultWriter`.** Stage under `Application Support/Staging/<uuid>` with `StagedWrite`, move into the vault, write the sidecar atomically, re-hash the moved master and compare, set `isExcludedFromBackup` on `Documents/Vault`, `database.upsert`. `commit` appends or replaces the rendition for its role when a sidecar for that asset already exists.
- [ ] **Step 5: Onboarding.** Shown once. Exact warning text: "Everything you convert lives only inside this app. Deleting the app deletes your library. There is no cloud backup." Then it asks for Photos access; anything short of full access shows "Lossless Gallery needs full access to show your videos and, when you confirm, remove converted originals." with a button to Settings. Usage string: "Lossless Gallery reads your videos to convert them and, only when you confirm, removes the originals."
- [ ] **Step 6: Developer screen.** "Import smallest video untouched", "Re-hash vault and compare", "Remove debug imports". The phone is full, so the import picks the smallest convertible video.
- [ ] **Step 7: Commit, build, install.**
- [ ] **Step 8: Device test.** Import: Files shows `Vault/<year>/<year-month>/<name>-<8 hex>.MOV` and its `.json`. Re-hash reports a match. Repeat in airplane mode. Remove debug imports: both files are gone.

---

### Task 4: Grid of all videos, thumbnails, player

**Files:**
- Create: `Packages/GalleryCore/Sources/GalleryCore/LibraryMerge.swift`; Test: `LibraryMergeTests.swift`
- Create: `ios/Sources/App/Library/{LibraryModel,LibraryGridView,ThumbnailProvider}.swift`, `Viewer/VideoPlayerView.swift`, `Viewer/ItemDetailView.swift`
- Modify: `RootView.swift` (tabs: Library, Activity, Storage, Settings)

**Interfaces:**

```swift
struct PhotoRef: Equatable { var localIdentifier: String; var captureDate: Date?; var durationSeconds: Double }
enum LibraryEntry: Equatable, Identifiable {
    case inPhotos(PhotoRef)
    case converted(Sidecar, originalStillInPhotos: Bool)
}
enum LibraryFilter { case all, inPhotos, converted }
enum LibraryMerge {
    static func merge(photos: [PhotoRef], vault: [Sidecar], filter: LibraryFilter) -> [LibraryEntry]
}
```

- [ ] **Step 1: Write `LibraryMergeTests`.** An asset with a matching `photosLocalIdentifier` appears once, as `.converted(_, originalStillInPhotos: true)`. A sidecar whose asset is gone is `.converted(_, false)`. Order is capture date descending, nil last, ties by id. `.inPhotos` filter hides converted entries; `.converted` hides the rest.
- [ ] **Step 2: Run** → FAIL; **implement**; **run** → pass.
- [ ] **Step 3: Build the grid.** Three columns, square cells with duration, a badge for "Converted" and for "Original still in Photos", filter chips All / In Photos / Converted. `LibraryModel` feeds `LibraryMerge` from `PhotoLibrary.videos` and `database.observeItems()`.
- [ ] **Step 4: Thumbnails.** Photos entries through `PHCachingImageManager`. Vault entries from `Caches/Thumbnails/<itemID>.jpg` (360 px short side, JPEG 0.8), generated with `AVAssetImageGenerator` when missing.
- [ ] **Step 5: Player.** `AVPlayerViewController`; a vault item plays its master file, a Photos item plays through `PHImageManager.requestPlayerItem`. The detail view lists filename, date, size, codec and, for converted items, the verification record.
- [ ] **Step 6: Developer screen:** add "Clear thumbnail cache".
- [ ] **Step 7: Commit, build, install.**
- [ ] **Step 8: Device test.** The grid shows every video, newest first, and scrolls smoothly. Items from both sources open and play. After "Clear thumbnail cache" the vault thumbnails come back.

---

## Milestone B: the PC does the encoding

### Task 5: Helper v0, encoding on the PC alone

**Files:**
- Create: `helper/pyproject.toml`, `helper/src/lgallery_helper/{__init__,ffmpeg,encode,vmaf,priority,cli}.py`, `helper/CALIBRATION.md`
- Test: `helper/tests/{test_command,test_priority,test_unsupported,test_encode_integration}.py`

**Interfaces (produced):**

```python
# ffmpeg.py
@dataclass
class MediaInfo:
    video_codec: str; width: int; height: int; pix_fmt: str; rotation: int
    color_primaries: str | None; color_trc: str | None; colorspace: str | None; color_range: str | None
    frame_count: int; duration: float; audio_codecs: list[str]
@dataclass
class Tools: ffmpeg: Path; ffprobe: Path
def find_tools() -> Tools                      # raises HelperError if ffmpeg/ffprobe are missing or lack libvmaf
def probe(path: Path) -> MediaInfo
def usable_av1_encoders(tools: Tools) -> list[str]
    # tries av1_nvenc, av1_qsv, av1_amf with a one-second test encode; libsvtav1 is always last

# encode.py
@dataclass
class Target: vmaf_mean: float; vmaf_p1: float
TARGETS = {"balanced": Target(vmaf_mean=97.0, vmaf_p1=94.5), "smaller": Target(vmaf_mean=96.0, vmaf_p1=93.5)}
START_QUALITY = {"libsvtav1": {"balanced": 26, "smaller": 30}, "av1_nvenc": {"balanced": 28, "smaller": 32}}
class UnsupportedInput(HelperError): ...
def build_command(tools, info: MediaInfo, src: Path, dst: Path, encoder: str, quality: int, threads: int) -> list[str]
def encode_to_target(src: Path, dst: Path, preset: str, encoder: str = "auto", full_speed: bool = False,
                     on_progress: Callable[[float], None] | None = None) -> EncodeReport
@dataclass
class EncodeReport:
    encoder: str; quality: int; attempts: int; met_target: bool
    size: int; frames: int; seconds: float; vmaf_mean: float; vmaf_p1: float

# vmaf.py
@dataclass
class VmafScore: mean: float; p1: float; frames: int     # p1 = the score the worst 1% of frames fall below
def score(tools, distorted: Path, reference: Path, threads: int, subsample: int = 5) -> VmafScore

# priority.py
def worker_threads(full_speed: bool) -> int        # cpu_count, or max(1, cpu_count // 2)
def background_popen_kwargs(full_speed: bool) -> dict
    # Windows: creationflags=IDLE_PRIORITY_CLASS; elsewhere: preexec_fn that calls os.nice(19); {} at full speed
```

`build_command` always includes: `-noautorotate`, `-i src`, `-map 0:v:0`, `-map 0:a?`, `-c:a copy`, `-g 300`, `-fps_mode passthrough`, `-map_metadata 0`, `-movflags +faststart`, the source's four colour tags when present, and 10-bit output (`yuv420p10le` for libsvtav1, `p010le` for hardware encoders). Quality flags: libsvtav1 `-preset 6 -crf Q -svtav1-params lp=<threads>`; av1_nvenc `-preset p7 -tune hq -rc vbr -cq Q -b:v 0 -multipass fullres`; av1_qsv and av1_amf use their constant-quality flag with the nvenc starting values, marked uncalibrated in `CALIBRATION.md`.

`encode_to_target`: raise `UnsupportedInput` when the video codec is not `hevc` or `h264`, there is more than one audio stream, or an audio stream is not `aac`. Otherwise encode at the start quality, score, and if either VMAF number misses the target lower the quality value by 3 and retry, three attempts at most. The last attempt is returned with `met_target` set truthfully.

- [ ] **Step 1: Write the unit tests.** `test_command`: each always-present flag is in the list; colour tags are copied only when the source has them; pix_fmt per encoder. `test_priority`: `worker_threads(False)` is half of a patched `os.cpu_count()` of 20 → 10, and of 1 → 1; on Windows `background_popen_kwargs(False)["creationflags"] == subprocess.IDLE_PRIORITY_CLASS`. `test_unsupported`: a clip with two audio streams raises `UnsupportedInput`.
- [ ] **Step 2: Write `test_encode_integration`** (marker `integration`, clips generated with lavfi `testsrc2` 1280×720 30 fps 3 s plus a sine AAC track, encoder forced to `libsvtav1`):
  - output codec is `av1`, pix_fmt 10-bit, frame count equals the source's;
  - the audio stream's packet MD5 (`ffmpeg -map 0:a -c copy -f md5 -`) equals the source's;
  - a source with rotation 90 keeps its stored width, height and rotation;
  - a variable-frame-rate source keeps every frame timestamp within 1 ms;
  - a source with no audio encodes and reports no audio.
- [ ] **Step 3: Run** `uv run --project helper pytest helper/tests -q` → FAIL; **implement**; **run** → all pass.
- [ ] **Step 4: CLI.** `lgallery-helper probe <file>` and `lgallery-helper encode <in> <out> [--preset balanced|smaller] [--encoder auto|<name>] [--full-speed]`, printing the `EncodeReport`.
- [ ] **Step 5: Calibrate the GPU start values.** On `samples/` source `1188_raw.MP4`, encode with av1_nvenc at cq 24, 28, 32, 36 and score each. Set `START_QUALITY["av1_nvenc"]["balanced"]` to the highest cq meeting 97.0 / 94.5 and `["smaller"]` to the highest meeting 96.0 / 93.5. Record the table in `helper/CALIBRATION.md`.
- [ ] **Step 6: PC test (owner).** `uv run --project helper lgallery-helper encode "C:\Users\KaiChuan\Downloads\localsend\1188_raw.MP4" out.mp4`. The report shows `av1_nvenc`, `met_target: True`. Task Manager shows ffmpeg at Low priority and the laptop stays usable.
- [ ] **Step 7: HDR check, when the owner supplies a true HEVC camera original.** `probe` shows `color_trc` `arib-std-b67`; after `encode` the output has the same four colour tags and 10-bit pixels, and it plays with HDR on the phone. If the file has an audio track the helper cannot copy, record that in the design doc's risks: it decides whether camera videos convert at all.
- [ ] **Step 8: Commit.**

---

### Task 6: Local link, pairing and transfer

**Files:**
- Create: `helper/src/lgallery_helper/{pairing,jobs,netcheck,server}.py`; modify `cli.py`
- Test: `helper/tests/{test_pairing,test_server,test_netcheck}.py`
- Create: `Packages/GalleryCore/Sources/GalleryCore/{LocalEndpoint,PairingPayload,HelperAPI}.swift`; Test: `LocalEndpointTests.swift`, `PairingPayloadTests.swift`
- Create: `ios/Sources/App/LocalLink/{PinnedSession,HelperClient}.swift`, `Pairing/{PairingStore,QRScannerView,PairingView}.swift`, `Jobs/PCTransfer.swift`
- Modify: `ios/project.yml` (`NSLocalNetworkUsageDescription`, `NSCameraUsageDescription`, `NSAppTransportSecurity: {NSAllowsLocalNetworking: true}`), `DeveloperView.swift`

**Protocol.** HTTPS on port `47815` by default, self-signed P-256 certificate created on first run. Every route except `/v1/pair` needs `Authorization: Bearer <token>`. A peer whose address is not private-range gets 403.

| Route | Body → Response |
| --- | --- |
| `POST /v1/pair` | `{"code","device_name"}` → `{"token","helper_name","helper_version"}`; a code works once, for 10 minutes |
| `GET /v1/status` | → `{"helper_version","encoders":[...],"busy":bool,"free_bytes":int}` |
| `POST /v1/jobs` | `{"job_id","filename","size","preset"}` → `{"received":int}`; repeating it returns the current offset |
| `PUT /v1/jobs/{id}/source?offset=N` | raw bytes → `{"received":int}`; 409 with the true offset if `N` is wrong |
| `POST /v1/jobs/{id}/source/complete` | `{"sha256"}` → 200 and the encode is queued; 409 if the hash differs |
| `GET /v1/jobs/{id}` | → `{"state","received","progress","result_size","result_sha256","encoder","quality","met_target","vmaf_mean","vmaf_p1","error"}` |
| `GET /v1/jobs/{id}/result` | the AV1 file; honours `Range` |
| `DELETE /v1/jobs/{id}` | removes the helper's copies |

Helper job states: `receiving`, `queued`, `encoding`, `scoring`, `done`, `failed`. An `UnsupportedInput` ends as `failed` with `error` starting `unsupported:`. Unknown ids answer 404. Work folders older than 7 days are purged at start-up. One encode runs at a time.

QR payload (JSON): `{"v":1,"host":"192.168.1.20","port":47815,"fp":"<64 hex SHA-256 of the certificate DER>","code":"<32 hex>","name":"<PC name>"}`.

**Interfaces (produced):**

```swift
// GalleryCore
struct LocalEndpoint: Codable, Equatable { let host: String; let port: UInt16; init?(host: String, port: UInt16) }
struct PairingPayload: Equatable { let endpoint: LocalEndpoint; let fingerprint: String; let code: String; let name: String
                                   init(json: Data) throws }
// Both decode with JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase.
struct HelperStatus: Codable, Equatable { var helperVersion: String; var encoders: [String]; var busy: Bool; var freeBytes: Int64 }
struct RemoteJobStatus: Codable, Equatable { var state: String; var received: Int64; var progress: Double
    var resultSize: Int64?; var resultSha256: String?; var encoder: String?; var quality: Int?
    var metTarget: Bool?; var vmafMean: Double?; var vmafP1: Double?; var error: String? }
enum UploadPlan { static func nextRange(received: Int64, total: Int64, chunkSize: Int64) -> Range<Int64>? }

// App
struct Pairing: Codable, Equatable { var name: String; var endpoint: LocalEndpoint; var fingerprint: String }
enum HelperError: Error { case unreachable, untrusted, unauthorized, unknownJob, conflict(received: Int64), server(String) }
final class HelperClient {
    init(pairing: Pairing, token: String)
    static func pair(_ payload: PairingPayload, deviceName: String) async throws -> (Pairing, token: String)
    func status() async throws -> HelperStatus
    func createJob(id: UUID, filename: String, size: Int64, preset: String) async throws -> Int64
    func upload(_ chunk: Data, jobID: UUID, offset: Int64) async throws -> Int64
    func completeUpload(jobID: UUID, sha256: String) async throws
    func jobStatus(_ id: UUID) async throws -> RemoteJobStatus
    func downloadResult(jobID: UUID, to url: URL, resumeFrom: Int64, progress: @escaping (Int64) -> Void) async throws
    func deleteJob(_ id: UUID) async throws
}
enum PCTransfer {   // no networking symbols here: it only calls HelperClient
    static func upload(asset: PHAsset, role: RenditionRole, job: Job, client: HelperClient,
                       progress: @escaping (Int64, Int64) -> Void) async throws -> (sha256: String, size: Int64)
}
```

`LocalEndpoint` accepts only IP literals in 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, fe80::/10 and fc00::/7.

`PinnedSession`: ephemeral configuration, `allowsCellularAccess = false`, `allowsExpensiveNetworkAccess = false`, `allowsConstrainedNetworkAccess = false`, `connectionProxyDictionary = [:]`, no cache or cookies. The delegate accepts a server only when the SHA-256 of its leaf certificate equals the pinned fingerprint; anything else is `.untrusted`. The token lives in the Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`); `PairingStore` keeps the rest in UserDefaults.

`PCTransfer.upload` reads the original once per attempt with `OriginalReader.chunks`, hashes every byte, skips the bytes the helper already holds, and sends the rest in 4 MB `PUT`s. A 409 moves the offset to the helper's value.

- [ ] **Step 1: GalleryCore tests.** `LocalEndpoint` accepts `192.168.1.20`, `10.0.0.5`, `172.16.0.1`, `169.254.10.1`, `fe80::1`, `fd12::1`; rejects `172.32.0.1`, `8.8.8.8`, `127.0.0.1`, `2001:4860::8888`, `example.com`, `pc.local`. `PairingPayload` decodes the sample above; rejects `v` 2, a 63-character `fp`, a public `host`. `UploadPlan.nextRange(received: 0, total: 10, chunkSize: 4)` is `0..<4`; `(8, 10, 4)` is `8..<10`; `(10, 10, 4)` is nil.
- [ ] **Step 2: Run** → FAIL; **implement**; **run** → pass on Windows.
- [ ] **Step 3: Helper tests** (`pytest-aiohttp`, encoder replaced by an injected fake that copies the source):
  - pair with a fresh code → token; the same code again → 403; an 11-minute-old code → 403;
  - no token → 401; wrong token → 401;
  - upload in three chunks; a wrong offset → 409 carrying the true `received`; `complete` with a wrong hash → 409;
  - the job reaches `done`; `GET result` with `Range: bytes=2-5` returns those four bytes and 206;
  - `DELETE` removes the work folder; a status request for it then → 404 (Review Focus 3);
  - a request whose peer address is `8.8.8.8` → 403;
  - `is_private_address` matches the Swift list above.
- [ ] **Step 4: Run** → FAIL; **implement** `pairing.py`, `jobs.py`, `netcheck.py`, `server.py`; **run** → pass.
- [ ] **Step 5: CLI.** `lgallery-helper serve [--port 47815] [--full-speed]` prints the address and, when no device is paired, a QR code in the terminal. `lgallery-helper pair` prints a fresh QR code. `lgallery-helper devices` lists and removes paired devices. Config lives in `%LOCALAPPDATA%\LosslessGallery\helper` (or the platform equivalent), work files in its `work` folder.
- [ ] **Step 6: Phone side.** `PinnedSession`, `HelperClient`, `PairingStore`, `QRScannerView` (VisionKit `DataScannerViewController`, QR only), `PairingView` in Settings ("Pair with PC", paired PC name, "Forget this PC"). Usage strings: local network "Lossless Gallery connects only to your own computer on this Wi-Fi network to convert videos."; camera "The camera is used to scan the pairing code shown by the PC helper."
- [ ] **Step 7: Error wording (Review Focus 4).** `.unreachable` shows "Can't reach <PC name>. Check that the helper is running on the same Wi-Fi, or scan its code again." `.untrusted` shows "This is not the PC you paired with. Scan its code again." Neither touches the job queue.
- [ ] **Step 8: Developer screen:** "Round-trip smallest video" runs create → upload → complete → poll every 5 s → download into Staging → play the result. It shows byte progress and the helper's report.
- [ ] **Step 9: Commit, build, install.** Run `python scripts/check_no_network.py` first: no violations.
- [ ] **Step 10: Device test (owner).** Start `lgallery-helper serve`; allow it on Private networks in the Windows Firewall prompt. Pair by QR. Run the round trip: the AV1 result plays. Run it again and switch Wi-Fi off mid-upload, then on: the upload continues from where it stopped. Stop the helper and try again: the "Can't reach" message appears.

---

## Milestone C: safe conversion end to end

### Task 7: Verification on the phone and commit to the vault

**Files:**
- Create: `Packages/GalleryCore/Sources/GalleryCore/{SSIM,Verification,SpaceCheck}.swift`; Test: `SSIMTests.swift`, `VerificationTests.swift`, `SpaceCheckTests.swift`
- Create: `Packages/GalleryCore/Sources/ssim-cal/main.swift` (executable target, PC-side calibration only), `docs/ssim-calibration.md`
- Create: `ios/Sources/App/Verify/{FramePairReader,AudioHasher,Verifier}.swift`
- Modify: `helper/src/lgallery_helper/encode.py` and `cli.py` (debug preset), `SettingsView.swift`, `DeveloperView.swift`

**Interfaces (produced):**

```swift
enum SSIM {   // mean over non-overlapping 8×8 luma windows; C1 = (0.01·max)², C2 = (0.03·max)²
    static func mean(reference: [UInt16], distorted: [UInt16], width: Int, height: Int, maxValue: Double = 1023) -> Double
}
struct VerificationPolicy: Codable, Equatable {
    var ssimMeanMin: Double = 0.983
    var ssimWorstMin: Double = 0.973
    var timestampToleranceSeconds: Double = 0.001
    var sampleEvery: Int = 15
}
struct VerificationMeasurements {
    var decodeCompleted: Bool
    var referenceFrameCount: Int, resultFrameCount: Int
    var maxTimestampDelta: Double
    var referenceAudioTracks: Int, resultAudioTracks: Int
    var audioHashesEqual: Bool
    var ssimSamples: [Double]
}
enum VerificationVerdict {
    static func evaluate(_ m: VerificationMeasurements, policy: VerificationPolicy) -> (passed: Bool, reason: String?)
}
enum SpaceCheck { static func canFit(resultBytes: Int64, freeBytes: Int64, reserve: Int64 = 200 << 20) -> Bool }

// App
final class Verifier {
    func verify(original: AVAsset, result: URL, helper: RemoteJobStatus?, encoder: String,
                policy: VerificationPolicy) async throws -> VerificationRecord
}
```

Where the defaults come from. ffmpeg's luma SSIM on every 15th frame of the desk-test sample (2026-11-28):

| File | Size | SSIM mean | SSIM worst |
| --- | --- | --- | --- |
| SVT-AV1 CRF 26 | 158.5 MB | 0.9908 | 0.9862 |
| SVT-AV1 CRF 30 | 118.0 MB | 0.9896 | 0.9850 |
| NVENC AV1 | 125.4 MB | 0.9899 | 0.9843 |
| SVT-AV1 CRF 34 | 84.0 MB | 0.9881 | 0.9828 |
| SVT-AV1 CRF 46 (poor) | 28.2 MB | 0.9773 | 0.9627 |
| SVT-AV1 CRF 58 (bad) | 10.5 MB | 0.9675 | 0.9458 |

Each default is the midpoint between the CRF 34 and CRF 46 rows, rounded to three places. This is one clip, and SSIM shifts with content (noisy footage scores lower at the same visual quality), so a false reject is possible. It is safe, because the original is kept, and the thresholds are adjustable.

Failure reasons, checked in this order: "did not decode to the end"; "frame count differs (A vs B)"; "timestamps differ by X ms"; "audio tracks differ"; "audio differs"; "quality below threshold (mean M < T)" then "(worst W < T)".

- [ ] **Step 1: Write the GalleryCore tests.**

```swift
// SSIMTests (16×16 buffers)
XCTAssertEqual(SSIM.mean(reference: flat(500), distorted: flat(500), width: 16, height: 16), 1.0, accuracy: 1e-9)
XCTAssertEqual(SSIM.mean(reference: flat(100), distorted: flat(900), width: 16, height: 16), 0.21961, accuracy: 1e-4)
// a gradient against itself is 1.0; against itself plus ±40 pseudo-random noise it is below 0.99 and above 0.2

// VerificationTests
// all good, no audio on either side → passed
// resultFrameCount 11060 vs 11067 → "frame count differs (11067 vs 11060)"
// maxTimestampDelta 0.004 → "timestamps differ by 4.0 ms"
// 1 audio track vs 0 → "audio tracks differ"; hashes unequal → "audio differs"
// samples mean below ssimMeanMin → "quality below threshold (mean …)"; one sample below ssimWorstMin → "(worst …)"
// decodeCompleted false wins over everything else

// SpaceCheckTests (Review Focus 2)
XCTAssertTrue(SpaceCheck.canFit(resultBytes: 100 << 20, freeBytes: 301 << 20))
XCTAssertFalse(SpaceCheck.canFit(resultBytes: 100 << 20, freeBytes: 299 << 20))
```

- [ ] **Step 2: Run** → FAIL; **implement**; **run** → pass on Windows.
- [ ] **Step 2b: Recalibrate with our own SSIM.** `ssim-cal <reference.raw> <distorted.raw> <width> <height>` reads two files of raw `gray10le` frames and prints the mean and the worst frame from `SSIM.mean`. Extract every 150th frame of the sample and of each of the six encodes with ffmpeg (`-vf "select='not(mod(n\,150))'" -pix_fmt gray10le -f rawvideo`, at low priority, into the scratch folder, deleted afterwards). Recompute both defaults with the midpoint rule from our numbers, update `VerificationPolicy`, and record the table in `docs/ssim-calibration.md`.
- [ ] **Step 3: `FramePairReader`.** Two `AVAssetReader`s in lockstep, both asked for `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange`. It counts frames on both sides, records the largest timestamp difference, and hands the luma planes (shifted down to 10 bits) of frame 0, every `sampleEvery`-th frame and the last frame to `SSIM.mean`. The original comes from `PHImageManager.requestAVAsset` with `version = .original` (or `.current` for the edited rendition) and `isNetworkAccessAllowed = false`.
- [ ] **Step 4: `AudioHasher`.** Reads each audio track's compressed samples (`outputSettings: nil`) and SHA-256s the bytes in order.
- [ ] **Step 5: `Verifier`** fills `VerificationMeasurements`, calls `VerificationVerdict`, returns the `VerificationRecord` with the helper's VMAF numbers copied in as advisory.
- [ ] **Step 6: Wire commit and failure.** Before downloading a result: `SpaceCheck.canFit` with `volumeAvailableCapacityForImportantUsage`, else fail with "Not enough free space: need <size>". Pass → `VaultWriter.commit(level: .looksIdentical, codec: "av1")`, then `deleteJob` on the helper. Fail → delete the staged file, `deleteJob`, keep the original, record the reason.
- [ ] **Step 7: Settings.** Two sliders for the thresholds and "Reset to defaults".
- [ ] **Step 8: A way to fail on purpose.** The helper accepts preset `debug-bad` only when started with `--allow-debug-presets`: libsvtav1 `-preset 10 -crf 58`, no retry loop. Developer screen: "Round-trip + verify" and "Round-trip + verify (bad quality)". Both show the measured `ssimMean` and `ssimWorst`.
- [ ] **Step 9: Commit, build, install.**
- [ ] **Step 10: Device test.** The normal round trip passes and the item appears in the grid as Converted with "Original still in Photos". The bad-quality round trip is rejected with "quality below threshold", nothing new is in the vault, and the original is still in Photos. Compare the app's `ssimMean` for the normal run with `ssim-cal` on the PC for the same pair: within 0.003.

---

### Task 8: HEVC conversion on the phone

**Files:**
- Create: `Packages/GalleryCore/Sources/GalleryCore/HEVCPlan.swift`; Test: `HEVCPlanTests.swift`
- Create: `ios/Sources/App/Convert/HEVCConverter.swift`
- Modify: `DeveloperView.swift`

**Interfaces (produced):**

```swift
enum HEVCPlan { static func targetBitrate(sourceBitsPerSecond: Double, fraction: Double) -> Int }   // floor 1_000_000
final class HEVCConverter {
    func convert(asset: AVAsset, to url: URL, bitrateFraction: Double = 0.5,
                 progress: @escaping (Double) -> Void) async throws -> (encoder: String, frames: Int)
    func cancel()
}
```

- [ ] **Step 1: Tests.** `targetBitrate(10_449_435, 0.5) == 5_224_717`; `targetBitrate(1_200_000, 0.5) == 1_000_000`. **Run** → FAIL; **implement**; **run** → pass.
- [ ] **Step 2: Implement `HEVCConverter`** with `AVAssetReader` → `AVAssetWriter` (`.mov`):
  - reader video output 10-bit biplanar when the source is 10-bit, otherwise 8-bit biplanar;
  - writer video: HEVC, the source's stored width and height, average bitrate from `HEVCPlan`, profile Main10 (10-bit) or Main, the source's colour properties, `kVTCompressionPropertyKey_HDRMetadataInsertionMode` automatic, `transform` = the source's `preferredTransform`;
  - audio: every track passed through untouched (`outputSettings: nil`, source format hint);
  - container metadata copied; sample timestamps passed through unchanged.
- [ ] **Step 3: Developer screen:** "Convert smallest video on this phone", then verify and commit with `codec: "hevc"` and encoder string `"videotoolbox hevc x0.5"`. The screen prints whether the original and the result carry Dolby Vision.
- [ ] **Step 4: Commit, build, install.**
- [ ] **Step 5: Device test.** With the helper stopped, the conversion finishes, passes verification and appears as Converted. On an HDR clip the result still reports Dolby Vision and looks HDR in the player.

---

### Task 9: The job queue

**Files:**
- Create: `Packages/GalleryCore/Sources/GalleryCore/ConversionGate.swift`; Test: `ConversionGateTests.swift`
- Create: `ios/Sources/App/Jobs/{JobRunner,ActivityView,ConvertSheet}.swift`
- Modify: `LibraryGridView.swift` (multi-select), `LosslessGalleryApp.swift`, `ios/project.yml` (`BGTaskSchedulerPermittedIdentifiers: [com.kaichuan.losslessgallery.batch.*]`, `UIBackgroundModes: [processing]`)

**Interfaces (produced):**

```swift
enum ThermalLevel: Int { case nominal, fair, serious, critical }
enum GateDecision: Equatable { case run; case pause(String) }
enum ConversionGate {
    static func phoneConversion(thermal: ThermalLevel, batteryLevel: Double, isCharging: Bool, lowPowerMode: Bool) -> GateDecision
}
enum LostJobPolicy { static func shouldRetry(attempts: Int) -> Bool }     // attempts < 2
actor JobRunner {
    func enqueue(assets: [PHAsset], route: JobRoute, preset: String) async throws   // skips special videos, reports them
    func resumeAll() async
    func cancel(_ id: UUID) async
    func retry(_ id: UUID) async
}
```

Rules:
- `ConversionGate`: thermal serious or critical → `.pause("Phone is too warm")`; Low Power Mode → `.pause("Low Power Mode is on")`; not charging and battery below 0.20 → `.pause("Battery below 20%")`; else `.run`.
- One job runs at a time, oldest first. An edited asset enqueues two jobs, `original` then `edited`.
- pcAV1 pipeline: `start` → upload → `uploadFinished` → poll every 5 s → `encodeFinished` → space check → download → `downloadFinished` → verify → commit or fail. A helper `failed` state with `unsupported:` fails the job with "left untouched: <reason>".
- A 404 from the helper for a job in `uploading`, `encodingOnPC` or `downloading` (Review Focus 3): `error("PC lost the job")`, then an automatic `retry` while `LostJobPolicy.shouldRetry(attempts:)`; after that it stays failed.
- The upload's hash is stored with `setOriginalHash` the moment the upload completes, so it survives a restart.
- phoneHEVC pipeline: wait while the gate says pause (re-check every 30 s and on thermal or power notifications), hash the original with `OriginalReader.chunks` and store it, convert, verify, commit.
- The PC route is offered only when `VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)` is true; otherwise the sheet says "This iPhone can't play AV1. Use HEVC on this phone."
- The default route is the PC when one is paired, and the default preset is `balanced`.
- On launch: `recoverInterruptedJobs()`, delete staged files that belong to no job, `resumeAll()`.
- While the runner is active in the foreground the idle timer is disabled.
- A batch runs inside a `BGContinuedProcessingTask` (identifier `com.kaichuan.losslessgallery.batch.<uuid>`, title "Converting videos"), with progress reported per job; its expiration handler pauses the runner and leaves jobs resumable. API reference: `https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados`. If submission fails the batch simply runs in the foreground.

- [ ] **Step 1: `ConversionGateTests`**, one per rule, plus charging at 5% → `.run`; `LostJobPolicy.shouldRetry(attempts: 0)` and `(1)` are true, `(2)` is false. **Run** → FAIL; **implement**; **run** → pass.
- [ ] **Step 2: `JobRunner`** to the rules above, using `PCTransfer`, `HelperClient`, `Verifier`, `HEVCConverter`, `VaultWriter`, `GalleryDatabase.apply`.
- [ ] **Step 3: UI.** Long-press in the grid enters selection; "Convert…" opens `ConvertSheet` (route: "On my PC (AV1)" when paired, "On this phone (HEVC)"; preset Balanced / Smaller; the list of skipped special videos with their reasons). `ActivityView` lists jobs with state, progress, error, Retry and Cancel.
- [ ] **Step 4: Commit, build, install.**
- [ ] **Step 5: Device test.** Queue three videos for the PC. Force-quit during an upload and reopen: it continues from the same byte count. Force-quit during the PC's encode and reopen: the result is fetched and verified. Restart the helper mid-encode: the job re-uploads once on its own. Queue a phone HEVC job and lock the phone: it either keeps going or pauses and finishes after unlock. A slow-motion video in the selection is listed as skipped.

---

### Task 10: Compare view

**Files:**
- Create: `ios/Sources/App/Compare/CompareView.swift`
- Modify: `Viewer/ItemDetailView.swift`

- [ ] **Step 1: Build it.** Two player layers stacked, the top one clipped by a vertical divider the owner drags. Labels "Original" and "Converted" with each file's size. Both players are started together with `setRate(_:time:atHostTime:)` and seek together with zero tolerance. Controls: play/pause, scrub, one frame back and forward, pinch to zoom up to 8× on both layers at once. Offered from the detail view only while the original is still in Photos.
- [ ] **Step 2: Commit, build, install.**
- [ ] **Step 3: Device test.** The divider reveals each side, zoom and scrubbing keep the two sides on the same frame, the sizes shown match the detail view.

---

### Task 11: Deleting originals

**Files:**
- Create: `Packages/GalleryCore/Sources/GalleryCore/DeletionEligibility.swift`; Test: `DeletionEligibilityTests.swift`
- Create: `ios/Sources/App/Delete/{DeleteOriginalsView,ReclaimReminderView}.swift`
- Modify: `Storage` tab entry point, `VaultWriter.swift` (`markOriginalDeleted(itemID:at:)`)

**Interfaces (produced):**

```swift
struct DeletionFacts {
    var assetExists: Bool
    var assetModifiedAt: Date?
    var assetHasEdit: Bool
    var masterExists: [RenditionRole: Bool]
    var masterHashMatches: [RenditionRole: Bool]
}
enum Eligibility: Equatable { case eligible; case blocked(String) }
enum DeletionEligibility { static func evaluate(_ s: Sidecar, facts: DeletionFacts) -> Eligibility }
```

Blocked reasons, first match wins: "original is no longer in Photos"; "edited version has not been converted" (asset has an edit, sidecar has no `edited` rendition); "not verified" (a rendition without a passed verification, unless its level is `untouched`); "changed in Photos since it was verified" (`assetModifiedAt` later than any rendition's `verifiedAt`); "converted file is missing"; "converted file is damaged" (hash mismatch); "already deleted".

- [ ] **Step 1: `DeletionEligibilityTests`**, one per reason and one eligible case; the "changed in Photos" case is Review Focus 5. **Run** → FAIL; **implement**; **run** → pass.
- [ ] **Step 2: `DeleteOriginalsView`.** Lists eligible items with thumbnail, original size → new size and a Compare button; blocked items sit in a collapsed section with their reason. "Delete N originals" re-hashes every selected master with a progress bar, re-evaluates eligibility, then calls `PHAssetChangeRequest.deleteAssets` for the survivors (the system asks the owner to confirm). On success: `markOriginalDeleted` in sidecar and index.
- [ ] **Step 3: `ReclaimReminderView`.** Exact text: "To actually free <size>, open Photos → Albums → Recently Deleted → Select → Delete All." Buttons "I emptied it" (clears the pending total) and "Remind me later". The pending total is kept in UserDefaults.
- [ ] **Step 4: Commit, build, install.**
- [ ] **Step 5: Device test, on throwaway clips only.** Record three short clips, convert them, delete their originals: the system dialog appears, the clips move to Recently Deleted in Photos, they still play in the app, and the reminder shows the right size. A failed or unconverted video never appears in the list. Edit one converted clip in Photos (trim it): it moves to the blocked section.

---

### Task 12: Storage dashboard, vault check, settings

**Files:**
- Create: `Packages/GalleryCore/Sources/GalleryCore/StorageSummary.swift`; Test: `StorageSummaryTests.swift`
- Create: `ios/Sources/App/Storage/StorageView.swift`
- Modify: `SettingsView.swift`, `LosslessGalleryApp.swift`

**Interfaces (produced):**

```swift
struct StorageSummary: Equatable {
    var convertedCount: Int
    var originalBytes: Int64, currentBytes: Int64, savedBytes: Int64
    var savedFraction: Double
    var pendingReclaimBytes: Int64
    static func compute(sidecars: [Sidecar], pendingReclaimBytes: Int64) -> StorageSummary
}
```

- [ ] **Step 1: Test.** Two sidecars with renditions 487_159_799 → 125_410_367 and 100 → 100 (untouched): `originalBytes == 487_159_899`, `currentBytes == 125_410_467`, `savedBytes == 361_749_432`, `savedFraction` ≈ 0.7426, `convertedCount == 2`. Empty input gives zeros and a fraction of 0. **Run** → FAIL; **implement**; **run** → pass.
- [ ] **Step 2: `StorageView`.** Original size, current size, saved (bytes and percent), "waiting in Recently Deleted", free space on the phone, vault size on disk, and the entry to Delete originals.
- [ ] **Step 3: Vault health.** On launch run `VaultScanner.scan`; any missing master, size mismatch or unreadable sidecar raises a banner on the Storage tab listing them. "Check vault" also re-hashes every master. "Rebuild index" calls `rebuildIndex(from:)`.
- [ ] **Step 4: Settings.** Default route and preset, verification thresholds, pairing, the onboarding warning repeated word for word, version and build, licence notices (GRDB, MIT).
- [ ] **Step 5: Commit, build, install.**
- [ ] **Step 6: Device test.** The dashboard's current size matches the Vault folder size in Files. Delete one master through Files and relaunch: the banner names it. "Rebuild index" after deleting the app's database (Developer: "Delete index") brings every item back.

---

### Task 13: Acceptance run and documentation

**Files:**
- Create: `docs/acceptance-phase1.md`
- Modify: `README.md`, `docs/superpowers/specs/2026-11-28-lossless-gallery-design.md` (risks section)

- [ ] **Step 1: Acceptance on a true camera original** (HEVC, HDR if the owner has one), supplied unconverted. Run it three ways: PC Balanced, PC Smaller, phone HEVC. Record for each: output size and percent of original, helper VMAF mean and worst 1%, phone SSIM mean and worst, encode time, verify time, HDR kept or not, and the owner's by-eye verdict in the compare view.
- [ ] **Step 2: README.** What the app is; the three risks in plain words (deleting the app deletes the library; a build stops opening when its profile expires and data survives a reinstall over it; there is no backup except copying the Vault folder); how to copy the vault off the phone; how to install and run the helper (`uv tool install ./helper`, ffmpeg with libsvtav1 and libvmaf); how others build the app with their own Apple account; licences.
- [ ] **Step 3: Update the design doc's "Known risks"** with what Phase 1 proved or disproved: HDR through the GPU encoder, the USB install, AV1 playback, spatial-audio tracks on camera originals.
- [ ] **Step 4: Commit.**
