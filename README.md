# Lossless Gallery

Lossless Gallery is an iPhone app that keeps your videos in a private vault at their original
resolution, in much less space. You pick the videos to convert. The app checks each result on
the phone and only then offers to delete the original from Photos.

A video is converted in one of two places:

- On your own PC, to AV1, over your home Wi-Fi. A small Python program (the helper) does the
  work with an ffmpeg that you install yourself.
- On the iPhone, to HEVC. This needs no PC, and it saves less space.

The app never uses the internet. Its only network traffic goes to your own paired PC on the
same network (see [No internet](#no-internet)).

Status: work in progress. Phase 1 handles videos only; photos come later. Figures in this file
are goals unless a number names the clip it was measured on.

Requires an iPhone with iOS 26 or later. There is no iPad version.

## What it does

- Shows all your videos in one grid: the ones in the vault and the ones still in Photos, each
  marked with where it lives. Photos stays read-only.
- Shows your albums from Photos. A converted video stays in its albums after its original is
  deleted from Photos. Each tile shows the video's size, and the grid can be sorted largest
  first.
- Opens a video full screen, much like Photos: swipe between videos, swipe down to close, pinch
  or double-tap to zoom, turn the phone for landscape, and use Picture in Picture, playback
  speed, loop and frame step. A long video starts again where you left it.
- Converts the videos you choose through one queue. A job survives the app being closed and a
  dropped connection.
- Can keep a copy of each original on the PC that converts it (see
  [Keep the originals on the PC](#keep-the-originals-on-the-pc)). The app shows which videos
  have one and warns before you delete an original from Photos that has none.
- Checks every result on the phone before it counts. The video must play from the first frame
  to the last. Its frame count and timing must match the original. Its audio must be
  byte-for-byte the same. Sampled frames must score above a similarity threshold (SSIM). The
  helper's own quality score (VMAF) is recorded as advice only.
- Lets you swipe between the original and the converted video before you commit to it.
- Offers to delete originals from Photos only after a result has passed, in batches, through
  the iOS confirmation dialog. It then reminds you to empty Recently Deleted, because that is
  what frees the space.
- Has its own Recently Deleted. A video you delete in the app waits there for 30 days and can be
  restored. After that it is removed for good the next time the app opens. Removing it sooner,
  by hand, is always confirmed, and the confirmation says when the vault holds the only copy.
- Shows a storage screen: original size, current size, space saved, what is waiting in Photos'
  Recently Deleted, and what is in the app's own Recently Deleted.
- Leaves special videos alone. Cinematic, spatial, slow-motion, ProRes and anything the app
  does not recognise stay in Photos, untouched.

AV1 results are offered only on iPhones that play AV1 in hardware (iPhone 15 Pro and later).
Other iPhones get the HEVC route only.

## Read this first

These three things can cost you your videos. Read them before you delete anything from Photos.

1. **Deleting the app deletes your library.** The vault is stored inside the app. Delete the
   app and the vault goes with it. The vault is also kept out of iCloud and out of iPhone
   backups on purpose, so restoring a phone from a backup does not bring it back.
2. **A build stops opening when its signing profile expires.** An ad hoc build made with a paid
   Apple Developer account lasts up to a year. A build made with a free Apple ID lasts 7 days.
   Your data stays on the phone. Install a newer build over the old one, with the same bundle
   id and without deleting the app first, and the vault is still there. Copy the vault off the
   phone before you do this (see below).
3. **There is no backup except a copy of the Vault folder.** Nothing uploads your videos
   anywhere. If the phone is lost, broken or wiped, the converted videos are gone unless you
   copied the folder. The helper's backup folder on the PC (see
   [Keep the originals on the PC](#keep-the-originals-on-the-pc)) does not change this. It holds
   only the originals of videos that were converted on that PC while a backup folder was set.
   It does not hold videos converted on the iPhone, videos stored untouched, the converted
   files, or anything converted before the folder was set. It is not a backup of the app's
   library.

Two more things to know:

- Converted videos are not identical to the original, bit for bit. The default level, Looks
  identical, keeps the original resolution and aims for no visible difference, but it is a lossy
  conversion. The original stays in Photos until you confirm its deletion.
- Not yet proven: HDR. The helper encodes 10-bit and keeps the colour tags, but an HDR video
  has not yet been checked through the GPU encoder and played back on the phone. Dolby Vision
  data may be dropped in AV1 files. The helper's quality settings were tuned on one H.264 clip,
  and a true HEVC camera original has not been run through the whole pipeline.

## No internet

The app does not use the internet. It has no analytics, no crash reporting and no cloud
features.

The only network traffic is between the phone and the helper on your PC, on your own network:

- The phone connects to private addresses such as `192.168.1.20`, written as numbers, never
  to a name on the internet. `scripts/check_no_network.py` runs in CI and fails the build if a
  Swift file in the app or its packages names a networking API (`URLSession`, `URLRequest`,
  `Network`, `WebKit`, iCloud, link previews, map and geocoder lookups, `AsyncImage`, raw
  sockets and the like) or contains an `http://` or `https://` text anywhere outside
  `ios/Sources/App/LocalLink`, with two exceptions for the app's own private-address URLs and
  the package manifests. Inside `LocalLink`, only `PinnedSession.swift` may name a raw
  connection or a web view or make a `URLSession`, and it must turn off cellular, expensive and
  constrained networks. Nothing may turn on those three, or allow Photos to download an original.
  Any Objective-C, C or C++ source under `ios/` or `Packages/` fails the check too, because
  only Swift is scanned. A file that creates an `AVPlayer` must also turn off AirPlay for it.
  This is a text search, so it catches a mistake or a casual shortcut, not a determined
  attempt.
- The helper listens only on the private addresses of your PC. It refuses to start on any other
  address, and it refuses requests from devices that are not on a private network.
- The link uses HTTPS with a certificate the helper makes for itself. When you pair, the phone
  stores that certificate's fingerprint, and from then on it talks only to a helper that
  presents the same certificate.
- A phone must be paired before the helper answers it. Pairing uses a QR code with a one-time
  code that works once and expires after 10 minutes.

Guest Wi-Fi and campus networks that block device-to-device traffic will not work.

## Set up the PC helper

You need a PC on the same Wi-Fi as the iPhone: Windows, macOS or Linux.

1. Install [uv](https://docs.astral.sh/uv/). It also fetches the Python version the helper
   needs (3.12 or later).
2. Install ffmpeg yourself, version 6.1 or later. The helper needs `ffmpeg` and `ffprobe` on
   your `PATH`, and the ffmpeg must have been built with libvmaf and with an AV1 encoder:
   `libsvtav1` (software), or one of `av1_nvenc` (NVIDIA), `av1_qsv` (Intel) and `av1_amf` (AMD).
   On Windows, use the "full" build from gyan.dev. To check any build, run
   `ffmpeg -hide_banner -filters` and look for `libvmaf`, then
   `ffmpeg -hide_banner -encoders` and look for your AV1 encoder. With an older ffmpeg, which
   cannot keep each frame's exact time, `serve` lists no AV1 encoders when it starts.
   `lgallery-helper encode` and every job then stop with "Your ffmpeg is too old: the helper
   needs ffmpeg 6.1 or later".
3. Get this repository and install the helper from its root folder:

   ```
   git clone https://github.com/KaiC5504/LosslessGallery.git
   cd LosslessGallery
   uv tool install ./helper
   ```

   If the shell then says `lgallery-helper` is not found, run `uv tool update-shell` and open
   a new terminal.
4. Optional: try it on a video before you involve the phone.

   ```
   lgallery-helper encode input.mp4 output.mp4 --preset balanced
   ```

   It prints a JSON report with the encoder used, the quality value, the size, the VMAF score,
   and how long the quick test and each encode and quality check took. It never overwrites the
   original.
5. Start the helper:

   ```
   lgallery-helper serve
   ```

   It prints the addresses it listens on (port 47815 by default), the AV1 encoders it found, and
   its work folder. Leave it running. On a Windows PC the firewall may ask for permission the
   first time; allow it on private networks only.

### Pair the iPhone

1. With the helper running and no phone paired yet, it shows a QR code. To get a new one
   (the code works once and lasts 10 minutes), run `lgallery-helper pair` in another terminal.
2. On the iPhone, open Lossless Gallery, go to Settings, choose Pair with PC and scan the code.

If the PC's address changes, for example after a router restart, the phone says it cannot reach
the PC. Give the PC a fixed address with a DHCP reservation in your router so this does not
happen. To recover, in the app tap Settings, then Forget this PC, and pair again with a new
code.

To see the paired phones, run `lgallery-helper devices`. To forget one, run
`lgallery-helper devices --remove ID` with the id that command prints. That phone's token stops
working.

### What the helper does to a video

- It converts only HEVC and H.264 videos that have no audio or a single AAC track. It refuses
  anything else with a message, and the original stays where it is.
- It encodes to 10-bit AV1 in an MP4 file at the same resolution, copies the audio untouched,
  and keeps rotation and colour tags. The file also keeps the metadata the camera wrote into
  it, including Apple's QuickTime keys for location, make and model, and creation date. It
  copies the first video track and the audio only: any other track, such as timed metadata or
  cover art, is not carried over. The capture date, albums and original file name that the app
  needs are not read from the file; the app keeps them in its own record of the video, next to
  the vault copy.
- For each job it first backs up the original (when a backup folder is set). For a video longer
  than two minutes it then runs a quick test: it encodes eight 3-second samples, spread over
  the video and taken where it is busiest, at three quality numbers, scores them, and starts the
  full encode at the highest number whose samples clear the target with some margin. The quick
  test is not an attempt and nothing from it is kept.
- On an NVIDIA GPU the full encode decodes the original on the GPU as well. If that fails for a
  video, the same attempt is run again with the original decoded on the CPU.
- It checks that the result has the same number of frames as the original, then scores the whole
  file with VMAF, frame against frame. If the score misses the preset's target, it lowers the
  quality number and tries again: by 3 for a narrow miss, by up to 6 for a large one, up to 3
  full encodes in all.
- The job status the phone reads says how long each stage took: the backup, the quick test,
  and each encode and each quality check.
- It deletes the received original from its work folder as soon as the converted file exists.
  The converted file stays in the work folder until the phone has fetched it and tells the
  helper to delete the job. With a backup folder set, the original is kept there instead (see
  below).

| Preset | VMAF mean at least | VMAF worst 1% at least |
| --- | --- | --- |
| `balanced` (default) | 97.0 | 94.5 |
| `smaller` | 96.0 | 93.5 |

VMAF is a score from 0 to 100 that estimates how close a result looks to the original. On the
one H.264 clip used for calibration (487 MB, 1080p), the NVIDIA encoder gave about 41% of the
original size at `balanced` and about 30% at `smaller`. Other footage will differ; the numbers
are in [`helper/CALIBRATION.md`](helper/CALIBRATION.md).

By default the helper runs at the lowest priority on half the cores of the PC, so the PC stays
usable. Add `--full-speed` to `serve` or `encode` to use every core at normal priority.

The helper listens on every private address of the PC, which can include a VPN or a virtual
adapter such as WSL, Hyper-V or Docker, and the QR code may then name an address the phone
cannot reach. If pairing or a later connection fails for that reason, start the helper with
`--bind ADDRESS` for the Wi-Fi address of the PC, and `--host ADDRESS` to put that address in
the QR code.

Other options of `serve`: `--work-dir` (where videos are received and converted), `--port`,
`--host` (the PC's address to put in the QR code), `--bind` (listen on this address only),
`--encoder` (force one of `libsvtav1`, `av1_nvenc`, `av1_qsv`, `av1_amf`), `--config-dir`, and
`--backup-dir` and `--no-backup` (see [Keep the originals on the PC](#keep-the-originals-on-the-pc)).
The certificate, the paired devices and the default work folder live in the config folder:
`%LOCALAPPDATA%\LosslessGallery\helper` on Windows,
`~/Library/Application Support/LosslessGallery/helper` on macOS, and
`~/.config/lossless-gallery/helper` on Linux. `lgallery-helper probe FILE` prints what ffprobe
finds in a video.

### Keep the originals on the PC

The helper can keep a copy of every video the phone sends it for conversion. Choose a folder
once, ideally on a separate drive:

```
lgallery-helper serve --backup-dir PATH
```

The folder is created if it does not exist. It is saved in `config.json` in the config folder,
and later starts of `serve` use it without the option. `lgallery-helper serve --no-backup`
stops keeping copies and leaves the folder and everything in it as it is. The two options cannot be used together. The backup
folder must not be the work folder, inside it, or around it. If a saved folder is missing when
the helper starts, for example because its drive is not connected, `serve` stops with a
message instead of starting without it.

With a folder set:

- Each video is stored as `PATH/<year>/<year-month>/<file name>`, by capture date in the PC's
  time zone, or under `PATH/undated` when it has none. For an edited video the phone sends the
  original and the edited version, and both are kept.
- Beside each one is a `.json` note with its SHA-256 checksum, size, original file name,
  capture date, albums, the time it was stored and the helper version.
- The copy is checked against the checksum of what the phone sent before anything is encoded.
  If it cannot be stored (the drive is full or missing, or the copy does not match), the job
  fails and nothing is converted. When the backup drive has less free space than the video plus
  1 GiB, the helper refuses the job at the start.
- A file with the same name and the same contents is reused. One with the same name and other
  contents is stored under a new name with part of the job id added.
- Apart from its own unfinished temporary files, the helper never deletes or changes anything
  in the folder, including when the phone deletes a job.
- The app records the backup only when the PC's checksum equals the phone's own. A video's Info
  then says "Original backed up on" and the PC's name, and the Delete originals screen warns
  when a selected video has no backup.

Two commands look at the folder:

- `lgallery-helper backup show` prints the folder and its free space, or says that none is set.
- `lgallery-helper backup verify` reads every stored video again and compares it with the
  checksum in its note. It lists each file that has changed, each note whose video is
  missing, each video with no note, each note it cannot read and each folder it could not open,
  and exits with status 1 if there are any. A folder with nothing to check is not reported as
  intact: it says so and also exits with status 1. It changes nothing.

Both take `--config-dir` like the other commands.

Use one helper for each backup folder. Two helpers writing to the same folder at once can
collide on file names, and neither knows about the other's free-space check.

## Copy the vault off the phone

Do this regularly, and before you install a new build over an old one.

The vault is the `Vault` folder inside the app's storage. The app turns on file sharing, so it
shows up in two places.

On the phone, in the Files app:

1. Open Files, then Browse, then On My iPhone, then Lossless Gallery.
2. Touch and hold the `Vault` folder and choose Copy.
3. Open a USB drive or a network folder in Files and paste it there.

From a computer over a cable, with the iPhone trusted:

1. On a Mac, open Finder, select the iPhone, and open its Files tab. On Windows, open the Apple
   Devices app and its File Sharing section.
2. Choose Lossless Gallery and drag the `Vault` folder out.

The folder holds one video and one `.json` file per item, in folders by capture date such as
`2026/2026-06`, and in `undated` when there is no date. The `.json` file records the original
file name, capture date, sizes and SHA-256 checksums. The videos are ordinary MP4 files; AV1
ones need a player that supports AV1, such as VLC. The app's database is only an index that can
be rebuilt from these files.

## Build the app yourself

The app is signed with an Apple account, so you build it with your own. Change the bundle id
first, because the one in the repository is registered to the project owner's account: in
`ios/project.yml`, set `bundleIdPrefix` and `PRODUCT_BUNDLE_IDENTIFIER` to something you own.
The id is also written out in two places that must match your new one, or conversions stop
carrying on behind the lock screen: the `BGTaskSchedulerPermittedIdentifiers` entry in
`ios/project.yml`, and `batchPrefix` in `ios/Sources/App/Jobs/JobRunner.swift`. A few log and
keychain names in the sources start with the same id; they are only labels.

### With a Mac and Xcode (free Apple ID or paid account)

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
2. In `ios/project.yml`, under `settings: base:`, add `DEVELOPMENT_TEAM: YOUR_TEAM_ID`.
3. Generate and open the project:

   ```
   cd ios
   xcodegen generate
   open LosslessGallery.xcodeproj
   ```

   There is no committed `.xcodeproj`; `ios/project.yml` is the source.
4. Plug in the iPhone, trust the computer, and turn on Developer Mode in Settings, Privacy &
   Security. Choose the phone as the run destination and press Run.
5. With a free Apple ID, trust your developer certificate on the phone the first time, under
   Settings, General, VPN & Device Management.

A free Apple ID build stops opening after 7 days. Run it from Xcode again, with the same bundle
id, to install over it. Copy the vault first.

### Without a Mac, through GitHub Actions

This is how the project owner builds. It needs a paid Apple Developer Program account, your
iPhone registered as a device in the developer portal (the ad hoc profile lists only registered
devices), an App Store Connect API key, and a fork of this repository. The workflow in
`.github/workflows/ipa.yml` builds on a macOS runner and uploads the IPA encrypted, because a
public repository's artifacts are public.

1. Fork the repository, and change the bundle id as described above. Also set `REPO` in
   `scripts/ipa.py` to your fork and `BUNDLE_ID` in `.github/workflows/ipa.yml`.
2. In the fork's settings, create an environment named `signing`, limit it to the `main` branch,
   and add these secrets to it:
   - `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_KEY_IDENTIFIER` and
     `APP_STORE_CONNECT_PRIVATE_KEY`: from your App Store Connect API key.
   - `CERT_KEY_B64`: the base64 text of a PEM private key you generate. The first build with
     `--create-signing` makes the certificate for it.
   - `SIGNING_NAME`: the legal name in your certificate. As a secret, it stays masked in the
     public log.
   - `IPA_PASSPHRASE`: a long random string you make up. It encrypts the IPA; keep a copy in the
     `LG_IPA_PASSPHRASE` environment variable or in `~/.lossless-gallery/ipa-passphrase` on your PC.
3. Commit and push to `main`. The script builds the head of `origin/main` and refuses to run
   with uncommitted changes, or if the `signing` environment is not locked to `main`.
4. Start a build. The first time, add `--create-signing`:

   ```
   python scripts/ipa.py build --create-signing
   ```

5. A build takes about 10 minutes. Look at it once with `python scripts/ipa.py status RUN_ID`.
   Do not poll; repeated checks can get your account rate-limited.
6. Plug in the iPhone, trust the computer, and install it:

   ```
   python scripts/ipa.py install RUN_ID
   ```

   This needs the GitHub CLI (`gh`, signed in), uv, and OpenSSL (Git for Windows includes
   one). On Windows the phone must also be visible to Apple's USB driver, which comes with the
   Apple Devices app or iTunes. The script downloads the IPA, decrypts it, installs it with
   `pymobiledevice3` (a pinned version, started without the passphrase in its environment), and
   deletes the files again.

`python scripts/ipa.py build --checks-only` runs the checks without signing anything.

## Contributing

The app target cannot be compiled on Windows, so the CI build is the compile check. These run
anywhere:

```
swift test --package-path Packages/GalleryCore
uv run --project helper pytest helper/tests -q
uvx pytest scripts/tests -q
python scripts/check_no_network.py
```

`GalleryStore`, the database package, is tested in CI only. The design is in
[`docs/superpowers/specs/`](docs/superpowers/specs/) and the build plan in
[`docs/superpowers/plans/`](docs/superpowers/plans/). Pure Swift logic belongs in
`Packages/GalleryCore` so it can be tested on Windows.

## Licences

Lossless Gallery is licensed under [Apache-2.0](LICENSE).

- The iPhone app contains only code under permissive licences: Apache-2.0, MIT or BSD. The
  one third-party library in it is GRDB.swift (MIT), for the database. The rest is Apple's own
  frameworks. `swift-crypto` (Apache-2.0) is used only to run the tests on Windows and Linux;
  the iPhone build uses Apple's CryptoKit. No GPL code goes into the app.
- The helper depends on aiohttp (Apache-2.0 and MIT), cryptography (Apache-2.0 or
  BSD-3-Clause) and qrcode (BSD). These run on your PC and are not part of the app.
- ffmpeg is not included and is never downloaded for you. You install your own, and the
  helper starts it as a separate program and talks to it only through its command line.
  Depending on how your copy was built, ffmpeg may be under the GPL; that licence applies to
  your copy of ffmpeg and not to this project.
- Build tools such as XcodeGen, the Codemagic CLI tools and `pymobiledevice3` run on a
  developer's machine or in CI. None of them ships in the app.
