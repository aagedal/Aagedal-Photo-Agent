# 3.0.0 Beta 11 public release record

Release identity: **3.0.0-beta.11**, build **750**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `09beeeb3f76ced906015a63c38fee6d394fa5bf9`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the beta label. The Sparkle item uses the **beta** channel and build 750.

## Changes

Beta 11 ships everything merged since Beta 10 (#144, #145, #146, #147, #148, plus the
release-test fixture update): pop-out detached scope windows for Develop and Analysis and
redesigned stacked Analysis scope cards with selection mini-scopes; the journalist
planning-to-ingest workflow with multi-tab imports, live mission links, multiple contacts per
planned shoot, clip-edge resize cursors, and `Ingest This Shoot`; import variable processing
and simplified multi-source and backup ingest with hardened preflight backup security scopes,
per-source duplicate/voice-memo scoping, and fail-closed physical-device eject safety; faster
Full Screen edited RAW previews (1280 px bilinear draft pass, Retina-matched `CIRAWFilter`
scaling, coalesced in-flight renders across `D`/`M` holds, instant zero-copy crop-only `D`
holds, reliable key-up release, and cached zoomed hi-res A/B comparisons) plus Metal
texel-center alignment (`+ 0.5` offset in `EditAdjustments.metal` and `MaskOverlay.metal`),
exact y-up/y-down fast-crop rounding, and zero-origin integer preview scaling; Develop crop
resize cursors and proportional aspect-ratio buttons; a compact Organize filter bar with
`Always Show Sub-folders` and empty-folder suggestions; collapsible Technical Metadata;
XMP/IPTC description conflict highlighting and comparison sheet; and reorganized Metadata,
Keywords, and Structured Person Shown settings with category search and bulk-add, as listed
in the changelog.

## Verification

- Full local CI (`scripts/ci/validate_repository.sh`, `build-for-testing`, and unfiltered
  `test-without-building` — 5,312 tests across 496 suites, 0 failed) passes on the exact
  application source (`09beeeb3f76ced906015a63c38fee6d394fa5bf9`) per user request to cut
  `3.0.0-beta.11` locally. The release test gate override is recorded in
  `build/release/release-test-gate.json` and `release-test-gate-audit.jsonl`.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Release test gate (AuraFace app-level preprocessing/reference) passes; AuraFace is
  included in the app bundle.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled
  tickets. Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `b26dbc2a-999c-4bec-8007-5bd3ebe7d597` — **Accepted**.
- DMG notarization: `247269be-b807-44f5-adbb-48edc7af3fcc` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-beta.11.dmg`
Size: **268,386,694 bytes**
SHA-256: `61b31c2a5bbd6850a82f5162957ba7b7d842750d49b86517384e16c286d0f229`

FFmpeg corresponding source (GPLv3 §6), published as a release asset next to the DMG:
`ffmpeg-9.0.2-photo-agent-source.tar`, SHA-256
`7537e7d1e12647073caee42d2d86b411d5b79fe35a5725baf57eef7c554012c1`. The bundled FFmpeg
binary and its recipe are unchanged since Beta 4, so this is the same archive as Beta 10's
(re-downloaded from that release and hash-checked).

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-beta.11/Aagedal-Photo-Agent-3.0.0-beta.11.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Betas are not mirrored to the
aagedal.me backup host (`https://aagedal.me/apps/photoagent/`); it is only updated for
stable releases.
