# 3.0.0 Beta 13 public release record

Release identity: **3.0.0-beta.13**, build **752**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `acd542809e4711122e1e68201b8fdac18366d64d`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the beta label. The Sparkle item uses the **beta** channel and build 752.

## Changes

Beta 13 ships everything merged since Beta 12 (FFmpeg 9.1 upgrade, #153, #154, #155, #156, plus
pre-release audit fixes): upgraded Develop masking with smoother brush/eraser strokes, fixed
low-feather luminance mask pixelation and mask overlay matte/UV handling (including muted,
multi-mask, and cropped views), fixed Metal `smoothstep` edge ordering UB in `stampBrush`,
collapsible Luminance Range controls, improved highlight recovery, zoomed interaction fixes, and
per-image RAW decode override; Default version and All Versions export modes (fixing empty live
Named Version inheritance, export flush backup gating, and post-promotion XMP baseline sync);
faster JPEG XL high-resolution decoding and direct EXIF/technical metadata reads; expanded local
MCP automation with folder browsing, Planning, Auto Draft, Ingest, and Export tools and native
review views (with hardened output-directory symlink checks, default `customSubfolderName`
sanitization, HDR Gain Map folder naming, cooperative cancellation and operation finalization,
off-main-thread Ingest EXIF/ledger work, and `MissionPlanStore` external-change serialization);
Organize startup defaulting to Organize with safe last-image pre-selection, tab "Show in Sidebar",
and faster subfolder refreshes with trailing-slash canonicalization; bundled FFmpeg 9.1 ("Gauss")
with Whisper 9.1 JSON word-detail support; retuned Auto Draft face highlight protection; and broad
Compare, Export, Video, Backup, C2PA, and XMP fixes, as listed in the changelog.

## Verification

- Full local CI (`scripts/ci/validate_repository.sh`, `build-for-testing`, and unfiltered
  `test-without-building` — 5,453 tests across 501 suites, 0 failed) passes on the exact
  application source (`acd542809e4711122e1e68201b8fdac18366d64d`). GitHub hosted `macos-26`
  arm64 runners were experiencing capacity timeouts; the local-CI release test gate override is
  recorded in `build/release/release-test-gate.json` and `release-test-gate-audit.jsonl`.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Release test gate (AuraFace app-level preprocessing/reference) passes; AuraFace is
  included in the app bundle, and `whisper-runtime.json` is re-sealed and verified against the
  Developer ID-signed FFmpeg 9.1 binary and bundled Silero VAD model.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled
  tickets. Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `33fe3f64-d1c8-4e19-aaaf-08e5b1b7ac10` — **Accepted**.
- DMG notarization: `473aea1e-d552-429e-ab65-89bb041d1d4d` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-beta.13.dmg`
Size: **272,995,020 bytes**
SHA-256: `adc535d6f3dd8c2d295b73b7cbb9dca7ac6e9401248e29fb3e85ed612c2d672b`

Bundled FFmpeg provenance (GPLv3 §6): Beta 13 updates the bundled static `photo-agent` FFmpeg
binary from 9.0.2 to **9.1 ("Gauss")** (`474407d87ee58a70502e18cc41b1c2ba0d82f66c02e3e5def470dec34f8bde25`),
built from `ffmpeg-apple-silicon` commit `88fdd9f613078bfa68cf53b6b03a0e796e697765`. The full
retained build recipe and Photo Agent patches are committed in
`docs/provenance/ffmpeg-photo-agent-9.1-build/` and documented in
`docs/provenance/ffmpeg-photo-agent-9.1.md`. Note: the offline FFmpeg 9.1 corresponding-source
companion archive (`ffmpeg-9.1-photo-agent-source.tar`) was not present locally because the
temporary `t3/build-ffmpeg-9-1` worktree had been pruned; regenerate and attach it from the
9.1 build sources using `scripts/ffmpeg/make_source_companion.py` updated for 9.1.

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-beta.13/Aagedal-Photo-Agent-3.0.0-beta.13.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Betas are not mirrored to the
aagedal.me backup host (`https://aagedal.me/apps/photoagent/`); it is only updated for
stable releases.
