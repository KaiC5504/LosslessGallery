# Lossless Gallery: design

Date: 2026-11-28. Status: awaiting the owner's approval. Covers the foundation and Phase 1.

## Intent

The owner's iPhone 17 Pro Max is full. He does not use iCloud Photos and does not want cloud
storage. Lossless Gallery is an iOS app that becomes his photo and video gallery and stores each
item in much less space at the original resolution, with no visible quality loss in normal
viewing. It will be open source on GitHub, so other people must be able to build and use it.

Videos carry almost all the saving. Heavy AV1 encoding is done by a helper program on the
owner's own PC over the home network; the phone stays the only place the library lives and the
only judge of whether a conversion is good enough.

## Goals

- Shrink the library to roughly 1/3 to 1/2 of its size at the original resolution.
- Reference result: a 1080p30 video of about 68 MB/min comes out at 25–35% of its size.
- Scroll small thumbnails fast; open any item at full quality instantly.
- Never lose or damage an original (safety pipeline below).
- Code that open-source contributors can follow: small modules, plain files, few dependencies.

## Non-goals (for now)

- Photos conversion, duplicates, Live Photos: Phase 2.
- Face ID lock, export polish, App Store submission: Phase 3.
- AV1 encoding on the phone, and the lossless HEVC "cold vault": later research.
- Multi-device sync, sharing, any server.
- Campus or guest Wi-Fi that blocks device-to-device traffic (the owner uses a home router).

## Anti-goals

- Anything that reaches the internet: analytics, crash reporting, cloud, SDKs that phone home.
- Deleting an original on the PC's word, or before verification, or without the owner's
  confirmation.
- A vault that only the app can read.
- Downscaling, unless chosen for a specific item.
- GPL code inside the iOS app.

## Hard rules (as amended on 2026-11-28)

1. **No internet, ever.** The only network traffic is an encrypted link to the owner's own PC on
   the same local network, started by the owner. Cellular is blocked. (The original rule was
   "fully offline"; the owner relaxed it to allow Wi-Fi transfer to a PC, "as long as it's local
   and doesn't go through the internet".)
2. **Never lose or damage an original.** Deletion from Photos only after the converted version
   passes verification on the phone, and only with explicit confirmation.
3. **Keep the original resolution.**
4. **App Store compatible licensing** for everything inside the app: BSD, MIT, Apache. The PC
   helper calls the user's own ffmpeg install, which may be a GPL build; that is a separate
   program and never ships in the app.

## Approaches considered

| Approach | Trade-off | Outcome |
| --- | --- | --- |
| **Private vault** (the app is the gallery; originals leave Photos) | Any format allowed (AV1, JPEG XL); the app's container becomes the only copy | **Chosen** |
| Write compressed files back into Photos | Photos stays the gallery and the backup, far less to build; but Photos refuses AV1 (one user report, iPhone 17 Pro, iOS 26), so HEVC only and about 1/2 at best | Rejected: misses the size goal |
| AV1 encoded on the phone | Works with no PC; software only, estimated 10–15 fps and a hot phone | Deferred |
| **AV1 encoded on the PC** | Fast (measured below); needs a PC and a transfer | **Chosen** as the main path |
| Transfer over USB only | No network code in the app; needs a cable | Rejected by the owner: must work over Wi-Fi |
| **Transfer over local Wi-Fi, paired and encrypted** | Needs networking code and the iOS local-network prompt | **Chosen**; cable and manual copy still work through folders |

### Desk test that settled the encoder (2026-11-28)

Source: `1188_raw.MP4`, H.264 8-bit SDR, 1080×1920, 30 fps, 487 MB, 6:09 (a converted copy, not
the HEVC original). PC: i7-13650HX, RTX 4070 Laptop. VMAF on every second frame.

| Encoder | Size | Of source | VMAF mean / worst 1% | Time |
| --- | --- | --- | --- | --- |
| SVT-AV1 preset 6, CRF 26 | 158.5 MB | 33% | 97.2 / 94.8 | 201 s |
| SVT-AV1 preset 6, CRF 30 | 118.0 MB | 24% | 96.3 / 93.7 | 205 s |
| SVT-AV1 preset 6, CRF 34 | 84.0 MB | 17% | 95.0 / 92.4 | 206 s |
| NVENC AV1 (GPU), 2.45 Mbit/s | 125.4 MB | 26% | 96.0 / 93.7 | 46 s |

The owner played all of them on the phone (so the iPhone plays these AV1 files natively), saw a
small loss only in very fine detail, could not tell the files apart, and chose the GPU encoder
for its speed. Untested: HDR, and a true HEVC camera original.

## Decisions the owner made

- Private vault; the app replaces Photos for converted items.
- PC does AV1; GPU encoder preferred when the PC has one.
- Transfer over home Wi-Fi, local only; home router, so no hotspot fallback in Phase 1.
- Device builds are a signed IPA installed directly, not TestFlight.
- The PC helper must leave the laptop usable while it works.
- Dolby Vision metadata may be dropped for AV1 items; 10-bit HLG HDR is kept.
- The vault is excluded from iCloud and device backups; the backup is copying the vault folder.
- Public repo from day one, Apache-2.0, bundle id `com.kaichuan.losslessgallery`, iOS 26+.
- Edited items keep both the original and the edited version.
- In Phase 1 the grid shows all videos: converted ones from the vault and, read-only through
  PhotoKit, the ones still in Photos, each marked with where it lives. Conversions are started
  from this one grid. Still photos join in Phase 2.

## Calls made by the designer (the owner can overrule)

- **HEIC photos stay untouched by default** (Phase 2). Lossy JPEG XL saves little and can lose
  the HDR gain map and depth data.
- **Two meanings of "Exact"**: byte-exact (JPEG to JPEG XL, anything untouched) and pixel-exact
  (PNG). Exact video means untouched until the cold-vault research.
- **Special videos are stored untouched** until each kind is explicitly supported: Cinematic,
  spatial, slow-motion, ProRes, and anything the app does not recognise.
- **Default quality sits near the 33% result**, not the 25% one, because the owner did see
  fine-detail loss. The quality threshold is configurable.
- **Phone-side quality check in Phase 1 is sampled SSIM in pure Swift**, not VMAF. The helper
  reports VMAF; the phone treats that as advisory and runs its own check. This keeps C libraries
  out of the Phase 1 app.
- **GRDB (SQLite) over SwiftData**: explicit transactions for crash-safe job state. The database
  lives in its own Apple-only target, `GalleryStore`, tested in macOS CI; `GalleryCore` has no
  database dependency so it can be tested on Windows.
- **Transfers run with the app open.** iOS background uploads need a file on disk, and the
  phone is full, so the original is streamed to the PC while the app is open (resumable by
  byte offset if interrupted). Results download in seconds on Wi-Fi, so background download is
  not built in Phase 1.
- **AV1 only where the phone decodes it in hardware** (iPhone 15 Pro and later). On older
  phones the app offers the HEVC path only. No software AV1 decoder is bundled.
- **An item may have two renditions.** The sidecar always references an `original` rendition
  and, for items edited in Photos (including trimmed videos), an `edited` one. Each rendition
  is its own master file and goes through the safety pipeline separately; the viewer shows the
  edited one by default.
- **Items that would not shrink stay in Photos.** Special videos, failed conversions and
  anything left Untouched are not copied into the vault in Phase 1: it would save nothing and
  need double the space first.
- **Signing.** The owner's builds use his existing paid Apple Developer account, distribution
  certificate and registered iPhone, supplied to CI as secrets. Other people build with their
  own account (paid, or free seven-day signing from Xcode); the README says how.
- **Swift 5 language mode, XcodeGen, no committed `.xcodeproj`.**

## Architecture

### Parts

- **iOS app** (SwiftUI). Targets: the app; `GalleryCore`, a pure-Swift package with the vault
  layout, sidecar format, job state machine and hashing, unit-tested on Windows and in CI;
  `LocalLink`, the only module allowed to import networking.
- **PC helper** (`helper/`, Python CLI, Windows/macOS/Linux). Finds the user's ffmpeg, picks an
  encoder, encodes, scores with VMAF, serves the local link.
- **CI** (GitHub Actions, macOS runner, dispatched by hand): builds an ad hoc-signed IPA. The
  repo is public, so the IPA artifact is encrypted with a secret before upload. A check fails
  the build if networking APIs appear outside `LocalLink`.

### Vault

- Lives in the app's `Documents`, visible in the Files app, excluded from backups.
- One master file per item in a standard format (`.mp4`, later `.jxl`, or the untouched
  original) plus one JSON sidecar holding everything the database knows about it: original
  filename, capture date, location, camera metadata, favourite, media type, level, codec,
  original and new sizes, SHA-256 of the original, verification results.
- The SQLite database is an index that can be rebuilt from the sidecars. It is never the only
  record of anything.
- Thumbnails live in `Caches` and are rebuilt from masters on demand.
- A start-up integrity scan notices masters that were removed or changed through the Files app.

### Compression levels

Exact, Looks identical (default), Untouched, chosen per item. In Phase 1 videos use Looks
identical (AV1 via the PC, or HEVC on the phone) or Untouched.

### Video conversion paths

- **PC, AV1 (main path).** Encoder order: a GPU AV1 encoder if present (NVIDIA, Intel, AMD),
  otherwise SVT-AV1. Constant-quality mode, calibrated to a VMAF target. 10-bit output. Audio
  tracks copied unchanged. Timestamps, rotation, colour tags and metadata preserved.
- **Phone, HEVC (no PC needed).** The hardware encoder through AVFoundation/VideoToolbox. Faster
  than playback, keeps Dolby Vision, expected saving nearer 1/2.
- The helper defaults to background priority and a capped number of cores, with a setting to
  use the whole machine.

### Local link

- The phone is the client; the helper is the server. Nothing listens on the phone.
- **Pairing:** the helper shows a QR code with its address, certificate fingerprint and a
  one-time secret. The phone scans it once and stores the pinned fingerprint and a token.
- **Transport:** HTTPS with the pinned self-signed certificate; uploads and downloads are
  resumable.
- **Local-only by construction:** connect only to private-range IP literals, never hostnames;
  cellular and expensive interfaces disallowed. iOS has no "local network only" permission, so
  this is enforced in code and by the CI check, and is auditable because it sits in one module.
- **No Outbox copy over Wi-Fi.** The phone is full, so the original is streamed from Photos
  straight to the helper while its hash is computed, with the app in the foreground. Peak extra
  space is the converted file.
- **Folders for cable and manual use (after Phase 1):** `Outbox` and `Inbox` under `Documents`
  carry the same jobs by USB or a USB stick, through the same verification. Phase 1 builds the
  Wi-Fi path only.

### Safety pipeline (every item)

1. Read the original from Photos at full quality (all its resources).
2. SHA-256 the original; record it before anything else happens.
3. Convert on the PC or the phone.
4. Verify **on the phone**, whoever did the conversion:
   - the result decodes from first frame to last;
   - frame count, duration and timestamps match the original;
   - each audio track is byte-identical to the original's;
   - sampled-frame SSIM against the original is above the configured threshold;
   - the helper's VMAF report is recorded as advisory.
5. Write the master and sidecar; re-read and re-hash the master.
6. Only then offer deletion of the original, in batches, through the system confirmation.
7. Remind the owner to empty Recently Deleted, which is what actually frees the space.

A failure at any step keeps the original and records why.

### Jobs

Persistent queue in SQLite; every state change is one transaction. A job survives the app being
suspended or killed and a dropped connection (transfers resume by byte offset). On-phone HEVC
work pauses when the thermal state is serious, on low battery, or in Low Power Mode.

## Phase 1 scope, in build order

Each step ends with something the owner can test on the phone or the PC.

1. Empty app, IPA workflow, install from the PC. *Test: app opens; reinstalling keeps a file.*
2. `GalleryCore` (vault layout, sidecars, job states, hashing) and `GalleryStore` (database).
   *Test: `GalleryCore` tests pass on Windows; `GalleryStore` tests pass in macOS CI.*
3. Photos access and import with metadata, exercised through a debug "import untouched" action.
   *Test: 5 videos imported; hashes match; the files and sidecars are visible in Files.*
4. Grid of all videos (vault and Photos), thumbnails, video player. *Test: scroll, open items
   from both sources, clear the cache, thumbnails rebuild.*
5. Helper v0 on the PC alone: encoder choice, quality calibration, VMAF, low-priority default.
   *Test: the sample converts from the command line; the laptop stays usable.*
6. Local link: pairing, upload, download, resume. *Test: pair by QR; a video goes to the PC and
   an AV1 file comes back; turn Wi-Fi off mid-transfer and it resumes.*
7. Phone-side verification and thresholds. *Test: a good result passes; a deliberately bad one
   is rejected and the original is kept.*
8. HEVC conversion on the phone. *Test: the sample converts with no PC; Dolby Vision survives
   on an HDR clip.*
9. Resumable queue, heat and battery pauses. *Test: force-quit mid-job; it resumes.*
10. Compare view: swipe between original and converted before committing.
11. Delete-originals flow and the Recently Deleted reminder. *Test: on throwaway videos first.*
12. Storage dashboard: original size, current size, saved, waiting in Recently Deleted.
13. Acceptance: a true HEVC camera original, HDR if available, at three quality settings, with
    size, score, time and a by-eye check on the phone.

## Known risks and unverified points

- **HDR is untested.** The sample was SDR. GPU AV1 encoding of 10-bit HLG and its playback on
  the phone must be proven in step 5 or 13 with a real HDR original.
- **GPU versus CPU quality** was measured on one clip.
- **The app's container is the only copy.** Deleting the app deletes the library. Onboarding and
  settings must say so plainly. An ad hoc build expires with its profile (up to a year); data
  survives as long as a new build is installed over the old one with the same bundle id.
- **Photos refusing AV1** rests on one user report; "send back to Photos" may need an HEVC copy.
- **Installing an IPA from Windows over USB** is assumed to work with pymobiledevice3; step 1
  proves it.
- **iOS background transfers with a pinned self-signed certificate** are assumed to work; step 6
  proves it.
- **"Lossless" in the name** with a lossy default may draw an App Review objection. In-app
  labels must be exact about which level is lossy.
- **iPhone-recorded audio formats** beyond AAC (spatial audio tracks) must pass through
  untouched; unknown tracks make the item Untouched.

## Left to the builder

- The helper's HTTP routes, job ids, and Python packaging.
- Exact constant-quality values per encoder, found by calibration against the VMAF target.
- SSIM sampling pattern and the default threshold, tuned so the desk-test files pass and a
  clearly degraded encode fails.
- Database schema details and migration layout.
- UI layout of the grid, viewer, compare view and dashboard.
- How the IPA artifact is encrypted and fetched.

## Addendum, 2026-11-29: albums, PC backup, viewer, Recently Deleted

Requested by the owner while Phase 1 was being built, and approved the same day.

### Why

- Big videos sit in Photos albums; a flat grid makes them hard to find.
- Once an original is deleted, the vault copy is the only one. A copy of the original on the PC
  removes that worry.
- The app replaces Photos as the gallery, so watching a video must feel like Photos, or better.
- A gallery needs a way to remove unwanted videos without a single tap destroying the only copy.

### Approaches

- **Albums:** a filter menu on the grid, or an Albums view like Photos. Chosen: an Albums view,
  because the owner browses by album. Album names are copied into the sidecar, because Photos
  drops a video from its albums when the original is deleted.
- **PC backup:** a separate "back up" transfer, or keeping the copy the helper already receives
  for conversion. Chosen: keep the received copy; it costs no extra transfer. A standalone
  "back up without converting" job is left for later.
- **Viewer:** keep the system player, or a custom viewer. Chosen: custom, on `AVPlayerLayer`;
  paging between videos, the neighbour strip and the Photos layout need it.
- **Removing a video:** no delete, immediate delete, or a holding area. Chosen: Recently Deleted
  for 30 days (owner decision).

### Decisions

- **Albums.** The Library has "All" and "Albums". Albums lists the owner's Photos albums that
  contain videos. A converted video keeps appearing in its albums after its original is deleted.
  Every tile shows the file size, and the grid can sort "Largest first".
- **PC backup.** The owner names a folder when starting the helper; the helper remembers it.
  With a backup folder set, a conversion job first stores the uploaded original under
  `<folder>/<year>/<year-month>/<original name>` with a JSON note beside it (checksum, size,
  capture date, albums). The stored copy is re-hashed and must equal the checksum the phone
  computed from the original, otherwise the job fails before encoding. The helper refuses a job
  when the backup drive lacks room. The phone records the backup on the rendition and shows
  "Original backed up on <PC>". The backup is a safety net, not a licence: deleting an original
  still requires the phone's own verification and the owner's confirmation. The Delete screen
  warns, without blocking, when a selected video has no PC backup. The folder holds ordinary,
  unencrypted files. Restoring is a manual copy.
- **Viewer.** Tapping a tile opens a full-screen viewer with two states, switched by a tap.
  Playing: the video fills the screen on black, all controls hidden. Controls shown: the iOS 26
  Photos layout the owner supplied as a screenshot — round back button, date and time capsule
  and a "…" menu at the top; the video slightly inset with rounded corners; a glass capsule over
  its lower edge with play, a plain progress bar and mute; under it a strip of neighbouring
  videos with the current one larger; at the bottom, share on the left, a capsule with three
  buttons in the centre and trash on the right. Swipe sideways for the next or previous video,
  swipe down to close, pinch or double-tap to zoom, rotate for landscape, HDR shown as HDR.
  The centre capsule holds favourite (kept in the sidecar, converted videos only), info, and
  Convert (video still in Photos) or Compare (converted, original still present). The "…" menu
  holds speed (0.25x to 2x), loop, frame step and Picture in Picture; double-tap a side skips
  10 seconds; press and hold speeds up; long videos resume where they stopped; the next video is
  loaded ahead.
- **Share** uses the system share sheet on the vault file. The app itself makes no connection.
- **AirPlay is off** (`allowsExternalPlayback = false`): it is a local stream to a device that is
  not the paired PC, outside the hard rule as written.
- **Recently Deleted.** Trash is offered for converted videos only; a video that exists only in
  Photos is deleted in Photos. Trashing marks the item (`trashedAt`) and hides it everywhere;
  its files stay in place. If the original is still in Photos the confirmation says the original
  stays there. Recently Deleted lists trashed items with the day they will be removed, and
  offers Restore, Delete now and Empty. Items are removed for good 30 days after trashing, on
  the next launch. Permanent removal is the only code path that deletes a vault master that may
  be the only copy, and it runs only for a trashed item.

### Not in this round

Backup without converting, in-app restore from the PC, AirPlay, editing, photos.

## 2026-11-29: speed (PC tuning, then several videos in flight)

### Why

On the first device test a PC conversion felt slow, and the owner wants a batch to be as fast as
the hardware allows, with several videos moving at once. Measured on the owner's PC (RTX 4070
Laptop, 14 cores; helper defaults: background priority, half the cores) on two of the owner's
originals:

| Clip | Encode now | Encode with GPU decode, preset p5, one pass | Quality scoring | First attempt |
| --- | --- | --- | --- | --- |
| 589 MB, HEVC 1080p, 6 min 12 s | 47 s, 319 MB | 28 s, 321 MB, same score | 69 s | missed Balanced (worst-moments 93.3 < 94.5), re-encoded: 424 MB |
| 1.66 GB, H.264 1440p, 15 min 13 s | 186 s, 446 MB | 102 s, 452 MB, same score | 223 s | missed Balanced (mean 96.7 < 97), re-encoded: 600 MB |

The GPU is not the limit. Scoring takes longer than encoding and barely responds to more
threads or coarser sampling; a narrowly missed target doubles the PC time; and the phone and
the PC each handle one video from start to finish before touching the next. Phone-side stage
times (upload, download, check) have not been measured: the app records none.

### Goals, non-goals, anti-goals

- Goal: a batch moves at the pace of its slowest stage, not the sum of all stages; most videos
  are encoded once.
- Goal: the same quality targets, the same acceptance rule on the PC, the same check on the
  phone. Speed comes from doing the same work faster or at the same time.
- Non-goal: more than one GPU encode at a time; skipping the PC's scoring; changing the targets
  (the owner may revisit the worst-moments target later, with numbers from the faster search).
- Anti-goal: any path that weakens "never lose a copy" or crash recovery; a laptop that becomes
  unusable while converting (the default stays background priority within half the cores in
  total, `--full-speed` still lifts it).

### Approaches

1. Tune the PC helper only. Low risk, no app change, still one video at a time.
2. Several videos in flight on top of 1: stages of different videos overlap on the phone and on
   the PC. Larger: the phone's queue is rebuilt around stages.
3. Drop the PC's scoring and use a fixed quality setting. Fastest, but sizes stop adapting to
   the footage and a bad result is found only after the round trip.

Chosen by the owner: 1 first, then 2. 3 is rejected.

### Part 1: the helper

- **GPU decode and a lighter encoder setting** for `av1_nvenc`: decode on the GPU and convert
  to 10-bit there; preset p5, single pass, same rate control and quality numbers. If the GPU
  cannot decode a source, the helper falls back to today's CPU-decode command for that job. The
  calibration clips are re-run to confirm size and score are unchanged; if they are not, p7
  single pass is the fallback choice.
- **Parallel scoring.** The video is split into time windows that are scored at the same time
  and pooled into the same mean and worst-1% figures. The total thread budget is unchanged.
  Adopted only if pooled scores match a whole-file score within 0.1 on the test clips;
  otherwise scoring stays as it is.
- **A quick test before the full encode.** Short samples (evenly spaced, plus the windows where
  the source spends the most bits) are encoded at a few quality values and scored, to choose the
  quality value for the one full encode. The full result is still scored in full and accepted
  by today's rule; if it misses, today's step-down loop continues from there. The test may pick
  a value up to one step smaller-file than the preset's start when the samples clear the target
  with margin, never further. Adopted only if it predicts the full score on the test clips well
  enough to cut attempts; otherwise the loop keeps its fixed start and only its step is made
  proportional to the miss.
- **Stage times** (backup, each encode, each scoring pass, attempts) are added to the job
  status so the phone can show and log them.

### Part 2: several videos in flight

- **Helper.** Two jobs are worked on at once, under slots: one GPU encode at a time, one
  scoring pass at a time, one backup at a time. A job waiting for a slot reports `queued`. A
  CPU encoder counts as a scoring-slot user. Accepting a job reserves disk space for every job
  already accepted, on the work drive and the backup drive. Every existing ordering stays: the
  backup is verified and recorded before any encode, the encode reads the stored copy, nothing
  in the backup folder is deleted but the helper's own partial files. A helper restart still
  fails every unfinished job as `restarted`.
- **Phone, step 1.** The queue stops waiting inside one job while the PC works. Each round it
  does one step of one job, chosen in this order: check a downloaded result, download a ready
  result, upload the next video while fewer than three jobs are on the PC, then phone
  conversions. A scheduler in GalleryCore, a pure function of the stored job states, holds and
  caps, makes that choice. Activity shows live PC progress for every job on the PC. Per-stage
  times are recorded for each job and shown in Info.
- **Phone, step 2**, built only after step 1's stage times from the device show the phone is
  the slow side: a transfer lane and a media lane (check or phone conversion) run at the same
  time, each cancellable on its own, with a space ledger so a download waits when other
  in-flight results have reserved the room.
- **Limits.** At most three jobs on the PC; at most one downloaded result waiting besides the
  one being checked; one upload or download at a time; one check or phone conversion at a time.
  A "PC is full" answer while other jobs are on the PC means wait, not fail.
- **Kept invariants.** No new job states and nothing stored about lanes (an older build must
  still read the database); every step re-reads its job and changes it through the store; a
  job's staging folder and its copy on the PC are touched only after that job's own step has
  ended; the vault receives files only through check then commit, never two at once for one
  video; a stopped phone conversion always returns to the queue so the heat and battery gate
  applies again; cancel waits for the job's own step.
- **Protocol.** No change on the wire. The two sides ship independently: a new app with an old
  helper is a queue on the PC; an old app sends a new helper one job at a time.

### Settled after the builder's questions

- **Stage times on the phone** are kept outside the database, in a small JSON file in
  Application Support (the last 200 jobs), so no migration is needed. Each finished row in
  Activity shows them (sent, PC, brought back, checked). The helper's own times arrive in the
  job status as an optional `timings` object: `backup_s`, `probe_s` (numbers or null),
  `encode_s` and `score_s` (one number per attempt), all in seconds. The phone ignores a
  `timings` it cannot read.
- **Step 2 of the phone work is not part of this plan.** It gets its own plan if the owner's
  stage times from Activity show the phone waiting on its own transfers or checks while the PC
  sits idle. Step 1's scheduler therefore carries no lanes and no space ledger.
- **Attempts.** The quick test is not an attempt. Full encodes stay capped at three per job.
  The quick test is adopted if, on the validation clips, no clip needs more full encodes than
  with the fixed start and the total across clips drops by at least one.
- **Validation clips.** The owner's two measured originals are not reachable now (their folder
  is locked). The gates are run on this PC against other real videos found on it plus generated
  clips, and re-checked on the owner's footage when a new original lands in the backup folder.
- **A helper restart** keeps today's cost: each unfinished job is lost once and retried
  automatically once; after a second loss it fails and the owner retries it from Activity.

### Left to the builder

Window count and overlap for parallel scoring; sample count, length and quality values for the
quick test; the helper's slot mechanics; how Activity lays out several active rows; the exact
shape of the scheduler's inputs.

### Not in this round

More than one GPU encode at once, two checks at once, a GPU scoring filter, changing the quality
targets, a "Convert again" action, moving existing backups between folders.

## 2026-11-29: the PC's target decides the quality of a PC result

Decided by the owner after two videos the PC had brought to its VMAF target were turned down by
the phone's fixed SSIM thresholds. This amends "the helper's VMAF report is recorded as
advisory" in the safety pipeline:

- A PC result whose helper report says it met the preset's target is checked on the phone for
  damage only: SSIM mean at least 0.96 and worst sampled frame at least 0.93. Every other check
  (decode, frame count, frame times, audio, colour) is unchanged.
- A PC result that missed its target or was not scored, and every video converted on the phone,
  still has to reach the configured thresholds (0.984 and 0.975 by default).

The measurements are in `docs/ssim-calibration.md`.
