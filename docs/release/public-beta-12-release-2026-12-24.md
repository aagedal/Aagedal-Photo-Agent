# 3.0.0 Beta 12 public release record

Release identity: **3.0.0-beta.12**, build **751**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `1bf15f173806aca58eb2f00ff531001e5185c594`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the beta label. The Sparkle item uses the **beta** channel and build 751.

## Changes

Beta 12 ships everything merged since Beta 11 (#149, #150, #151, #152, plus the pre-release
audit fixes and Import metadata sidebar alignment): Develop multi-select Global editing, live
GPU-snapshot color-matching comparison without slider drag lag, aspect-fitted Develop filmstrip
thumbnails, unified Metadata and Develop template import/export with bundle support, and
Develop templates defaulting crop off; optional proportional-rows layout in Organize alongside
responsive swatch/border color labels, compact stars, hide-filename mode, and closing any
Organize tab (opening an empty tab when the last closes); upgraded Image Analysis with enhanced
annotations, region close-ups, faster Level Sweep, dual-image Compare mode with matched loupe
framing, and PDF/JPEG fixes for flowing-text pagination, OpenStreetMap Web Mercator projection,
and location-privacy redaction; editable draggable Planning Quick Mission Presets, a renamed
Location inspector with inline search and hardened `CoordinateParser`, a dedicated Known People
window, upgraded Teams editing with multi-team export/import and expanded MCP team tools, and
Import IPTC metadata fields matched to the Organize metadata sidebar's visibility and order;
improved FTP Upload render visibility with Render All and policy-safe variable processing on by
default, paired-JPEG redaction guards and sorted/filtered selection in Deliver, bundled Silero
VAD with a 25s Whisper queue and Developer ID runtime seal, and broad Metal, concurrency, and
caching fixes, as listed in the changelog.

## Verification

- Full local CI (`scripts/ci/validate_repository.sh`, `build-for-testing`, and unfiltered
  `test-without-building` — 5,401 tests across 498 suites, 0 failed) passes on the exact
  application source (`1bf15f173806aca58eb2f00ff531001e5185c594`) per user request to cut
  `3.0.0-beta.12` locally. The release test gate override is recorded in
  `build/release/release-test-gate.json` and `release-test-gate-audit.jsonl`.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Release test gate (AuraFace app-level preprocessing/reference) passes; AuraFace is
  included in the app bundle, and `whisper-runtime.json` is re-sealed and verified against the
  Developer ID-signed FFmpeg binary and bundled Silero VAD model.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled
  tickets. Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `70030222-38fc-408d-8577-c6b2218e5662` — **Accepted**.
- DMG notarization: `99944ba6-f80b-4d16-86ea-7d1948142793` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-beta.12.dmg`
Size: **270,620,269 bytes**
SHA-256: `162ad600656500a28acc24ac4f3a979bfcceb82b23f90c3f19ee2666523c7db1`

FFmpeg corresponding source (GPLv3 §6), published as a release asset next to the DMG:
`ffmpeg-9.0.2-photo-agent-source.tar`, SHA-256
`7537e7d1e12647073caee42d2d86b411d5b79fe35a5725baf57eef7c554012c1`. The bundled FFmpeg
binary and its recipe are unchanged since Beta 4, so this is the same archive as Beta 11's
(re-downloaded from that release and hash-checked).

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-beta.12/Aagedal-Photo-Agent-3.0.0-beta.12.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Betas are not mirrored to the
aagedal.me backup host (`https://aagedal.me/apps/photoagent/`); it is only updated for
stable releases.
