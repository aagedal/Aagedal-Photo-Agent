# 3.0.0 RC 1 public release record

Release identity: **3.0.0-rc.1**, build **753**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `a3da1711cd3191edf0de843c543abddb34182411`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the release-candidate label. The Sparkle item uses the **beta** channel and build 753
so existing 3.0 beta testers receive the release candidate and RC installs receive future RCs
and the eventual stable 3.0.0 release, while 2.x stable installations remain untouched.

## Changes

RC 1 ships everything merged since Beta 13 (#157, #158, #159, #160, #161, #162) plus
`SwiftMediaMetadata` 3.1.5 and `-rc.<N>` prerelease channel support: tracked metadata variable
provenance with instant processing, conditional non-empty prefixes/suffixes, the Settings →
Metadata → Variables tab, display-only provenance highlights with hover Update/Detach popovers,
and Retry/Discard actions in the Variable Processing Needs Attention sheet; Organize automatic
metadata writing with an animated save confirmation indicator, orange C2PA force-embed
confirmation popover, clickable Copy popovers on keyword and Person Shown chips, and quick
Provider/Model/Language controls for Description transcription and Apple Speech; Planning
Spacebar clip repositioning during drag-creation; horizontally scrollable browser tabs,
full-cell grid scroll reveal above the floating bottom bar, matched trailing justified rows,
and reliable Full Screen exit selection restore; CR/CRLF and outer-whitespace normalization in
XMP/IPTC description conflict detection; broad Metal, C2PA, metadata, sync, ViewModel, and
memory-safety fixes; and `SwiftMediaMetadata` updated from `3.0.1` to `3.1.5` (`d657d64c`)
fixing WebP EXIF/GPS writing on files with framed EXIF headers alongside MXF, ProRes 4444,
Matroska, and fragmented MP4/MOV improvements.

## Verification

- Full local CI (`scripts/ci/validate_repository.sh`,
  `Vendor/web-download-runtime/bin/python3 -I -B scripts/web_downloads/test_bridge.py` — 10 tests,
  clean `build-for-testing`, and unfiltered `test-without-building` — 5,511 tests across 503
  suites, 0 failed) passes on the exact application source
  (`a3da1711cd3191edf0de843c543abddb34182411`). The local-CI release test gate override is
  recorded in `build/release/release-test-gate.json` and `release-test-gate-audit.jsonl`.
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
- App notarization: `c6b617eb-5608-4dd4-9a79-00a7060dac7d` — **Accepted**.
- DMG notarization: `b667b85d-82e1-4e27-b5e9-844123df28ec` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-rc.1.dmg`
Size: **273,441,811 bytes**
SHA-256: `c407b4978ddfba57acf33c58cd30ac2fca708ad195aaa0ff550fbc032f53a387`

Bundled FFmpeg provenance (GPLv3 §6): RC 1 bundles the static `photo-agent` FFmpeg 9.1 ("Gauss")
binary (`474407d87ee58a70502e18cc41b1c2ba0d82f66c02e3e5def470dec34f8bde25`), built from
`ffmpeg-apple-silicon` commit `88fdd9f613078bfa68cf53b6b03a0e796e697765`. The full retained
build recipe and Photo Agent patches are committed in
`docs/provenance/ffmpeg-photo-agent-9.1-build/` and documented in
`docs/provenance/ffmpeg-photo-agent-9.1.md`.

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-rc.1/Aagedal-Photo-Agent-3.0.0-rc.1.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Prereleases (betas and release
candidates) are not mirrored to the aagedal.me backup host
(`https://aagedal.me/apps/photoagent/`); it is only updated for stable releases.
