# Lossless Gallery

An iPhone app (SwiftUI) that keeps every video in a private, self-describing vault and
converts chosen ones on a paired PC over home Wi-Fi. A Python helper (`helper/`) runs on the
PC. Design: `docs/superpowers/specs/`, plan: `docs/superpowers/plans/`.

Identity: app `LosslessGallery`, scheme `LosslessGallery`, display name `Lossless Gallery`,
bundle id `com.kaichuan.losslessgallery`. Repo `KaiC5504/LosslessGallery` (public), Apache-2.0.
iOS 26+, iPhone only, Swift 5 language mode.

## Building and shipping

Developed on Windows. There is no Mac and no TestFlight: the app target cannot be compiled
here, so the compile check is the CI build. `.github/workflows/ipa.yml` is the only workflow.
It runs only when `scripts/ipa.py` dispatches it, runs the checks and, beside them, builds an
ad hoc IPA and uploads it encrypted with `IPA_PASSPHRASE` (the repo is public, so the plain IPA
is never uploaded). A failed run reports every package failure and every app compile error at
once (`ipa.py status <id>` lists them): fix them all before the next run. Load the `ios-testflight` skill before touching signing, `ipa.yml` or
`ios/project.yml`; its TestFlight parts do not apply.

1. Test on Windows first: `swift test --package-path Packages/GalleryCore`,
   `uv run --project helper pytest helper/tests -q`, `uvx pytest scripts/tests -q`,
   `python scripts/check_no_network.py`. `GalleryStore` (GRDB) is tested in CI only.
2. Commit and `git push origin main`.
3. `python scripts/ipa.py build` (`--checks-only` to run just the checks; `--create-signing`
   for the first build or a renewal). Then one look with `python scripts/ipa.py status <id>`
   when it should be done (about 10 minutes), or at once if it failed. Never `gh run watch`
   or a polling loop.
4. `python scripts/ipa.py install <id>` with the iPhone plugged in and trusted
   (`uvx pymobiledevice3 usbmux list` shows it), or `install <id> --wifi` with it unlocked on
   the same Wi-Fi (usbmux does not list Wi-Fi devices on Windows; `--wifi` finds it by Bonjour). It downloads, decrypts with
   `LG_IPA_PASSPHRASE` or `%USERPROFILE%\.lossless-gallery\ipa-passphrase`, installs, and
   deletes the IPA again.
5. Report the build number (the run summary), what changed and numbered steps to try on the
   phone. A change is not verified until it runs there.

After any change to `ipa.yml` or `ipa.py`, run `build --checks-only` first. Once the repo is
set up, commit, push and build without asking; creating the GitHub repo, the `signing`
environment and its secrets is the owner's.

## Rules

- No internet, ever. Only files under `ios/Sources/App/LocalLink/` may reference networking
  APIs, and only for private-range IP literals. `scripts/check_no_network.py` enforces it in
  CI; do not weaken it.
- Never commit or print secrets: `CERT_KEY_B64`, the `.p8`, `IPA_PASSPHRASE`, pairing tokens.
- Never bundle scripts (`.py`, `.sh`) as app resources: keep them outside `ios/`.
- No committed `.xcodeproj` and no project-level xcconfig; `ios/project.yml` is the source.
- Pure Swift logic goes in `Packages/GalleryCore` so Windows can test it.

## Comments

Write them the way an experienced developer would: sparingly, and only for the why. No
comment where the code is clear, none that restate the code or describe what was asked for,
no "Note:" or section dividers. When editing, match the file's existing style and density.
