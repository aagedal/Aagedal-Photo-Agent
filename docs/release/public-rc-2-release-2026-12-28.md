# 3.0.0 RC 2 public release record

Release identity: **3.0.0-rc.2**, build **754**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `eb3b7409ea587b93a631f0f745235777546af274`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the release-candidate label. The Sparkle item uses the **beta** channel and build 754
so existing 3.0 beta and RC 1 testers receive RC 2 and future RCs and the eventual stable 3.0.0
release, while 2.x stable installations remain untouched.

## Changes

RC 2 ships everything merged since RC 1 (#163, #164, #165, #166, #167, #168) plus a pre-RC2
bug-audit hardening pass (`030f8673`): upgraded Develop AI masking with optional on-demand
BiRefNet Lite, SkySeg, and SAM 2.1 Large Core ML models, fast Oklab Guided Filter edge
refinement, click and drag-box object selection, Neural Engine warm-up, improved layer strip
reordering, and split Develop Sliders and Masking Models settings; Metadata Template editor live
preview column with editable sample photos, Apply Mode switching, and live `{` variable
autocomplete; Person Names (renamed from Structured Person Shown) with optional `@title` entries,
`{persons:title*}` variables, configurable list variable separators, Slack-style `@person` and
`#keyword` inline mention suggestions, capsule source badges, editor search with quick-add, and
drag-and-drop reparenting; dedicated Keyboard Shortcuts window, updated bundled llama.cpp
(build 13735) with sibling-app Whisper and local model discovery, and Whisper runtime signature
verification fixes; plus pre-release fixes across AI mask FP16 `NaN` safety, prompt point
removal, SAM 2.1 box+add+subtract refinement, Develop layer strip and version session concurrency,
template autocomplete/preview parity, inline mention popover lifecycle and Nordic `ø`/`æ` search
folding, variable provenance serialization and UTF-16 surrogate safety, structured editor save
durability, voice memo transcription races, and offline iCloud preference deletion sync.

## Verification

- Full local CI (`scripts/ci/validate_repository.sh`,
  `Vendor/web-download-runtime/bin/python3 -I -B scripts/web_downloads/test_bridge.py` — 10 tests,
  `build-for-testing`, and unfiltered `test-without-building` — 5,575 tests across 507 suites,
  0 failed) passes on the exact application source (`eb3b7409ea587b93a631f0f745235777546af274`).
  The local-CI release test gate override is recorded in `build/release/release-test-gate.json`
  and `release-test-gate-audit.jsonl`.
- The release archive was built with **Xcode 27.3 (27C47)**.
- All 6 bundled components (`ffmpeg-photo`, `c2patool`, `auraface-r100-coreml`,
  `llama-cpp-description`, `python-web-downloads`, and `silero-vad-ggml`) are present and
  validated against `bundled-components.json`.
- Release test gate (`AuraFaceChannelReferenceTests`) passes; AuraFace is included in the app
  bundle, and `whisper-runtime.json` is re-sealed and verified against the Developer ID-signed
  FFmpeg 9.1 binary and bundled Silero VAD model.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled
  tickets. Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `586a6d6b-ab08-4110-b3e2-e49f7145c39b` — **Accepted**.
- DMG notarization: `752fd2e7-2f69-4fbf-a710-6e4f9fd97fdf` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-rc.2.dmg`
Size: **275,819,555 bytes**
SHA-256: `d898470eecef4c197f7df2d100e9158bdd2feb29fc2da84dba1313472085d920`

Bundled FFmpeg provenance (GPLv3 §6): RC 2 bundles the static `photo-agent` FFmpeg 9.1 ("Gauss")
binary (`474407d87ee58a70502e18cc41b1c2ba0d82f66c02e3e5def470dec34f8bde25`), built from
`ffmpeg-apple-silicon` commit `88fdd9f613078bfa68cf53b6b03a0e796e697765`. The full retained
build recipe and Photo Agent patches are committed in
`docs/provenance/ffmpeg-photo-agent-9.1-build/` and documented in
`docs/provenance/ffmpeg-photo-agent-9.1.md`.

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-rc.2/Aagedal-Photo-Agent-3.0.0-rc.2.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Prereleases (betas and release
candidates) are not mirrored to the aagedal.me backup host
(`https://aagedal.me/apps/photoagent/`); it is only updated for stable releases.
