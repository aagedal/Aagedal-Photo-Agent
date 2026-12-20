# 3.0.0 Beta 9 public release record

Release identity: **3.0.0-beta.9**, build **748**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `1cc2caab7485444c2ca59c2ab85b400bd6919754`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the beta label. The Sparkle item uses the **beta** channel and build 748.

## Changes

Beta 9 ships everything merged since Beta 8 (#133–#141): 6-tab primary workspace navigation
(Planning, Organize, Develop, Review, Deliver, Analysis) with unified transitions; Personal
Mission Planning calendar and NLE-style timeline with magnetic snapping, live rolling-edit
seams, pre-programmed IPTC metadata, prioritized Person Shown lists, and live clip title sync
from Headline edits; two-column mission-aware Import with local-reanchored EXIF capture time
suggestions and sanitized shoot folder naming; dedicated Deliver workspace with live star
rating filtering and selection-safe exports; live multi-scope rendering in Develop and cropped
JPEG white-border fix; faster Browser selection and folder switching, fixed tab drag-to-split
gestures, centered aspect-ratio drag thumbnails, hold-D preview toggle and rapid-navigation HQ
loading in Full Screen, compact always-present face bar, resizable full-screen-safe Settings;
EXIF Artist creator fallback, Review Fix/Fix Next field scroll & focus, same-photo reload
XMP/source/Camera Raw baseline preservation, and `MissionPlanStore` startup/corruption
hardening, as listed in the changelog.

## Verification

- [Required clean CI](https://github.com/aagedal/Aagedal-Photo-Agent/actions/runs/50657298118)
  passes on the exact application source (clean build and full unfiltered test suite, 5,247
  tests across 493 suites). No emergency release-gate override was used.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Release test gate (AuraFace app-level preprocessing/reference) passes; AuraFace is
  included in the app bundle.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled
  tickets. Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `18475bcc-bfb7-4c73-ab66-535076306078` — **Accepted**.
- DMG notarization: `23816e20-a919-4dee-9d25-27f581b3c5a2` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-beta.9.dmg`
Size: **266,899,080 bytes**
SHA-256: `c204d0f673971b74d6ec0a172dc29aeb7fbd39f933519d8dc61fc4ed44a30a75`

FFmpeg corresponding source (GPLv3 §6), published as a release asset next to the DMG:
`ffmpeg-9.0.2-photo-agent-source.tar`, SHA-256
`7537e7d1e12647073caee42d2d86b411d5b79fe35a5725baf57eef7c554012c1`. The bundled FFmpeg
binary and its recipe are unchanged since Beta 4, so this is the same archive as Beta 8's
(re-downloaded from that release and hash-checked).

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-beta.9/Aagedal-Photo-Agent-3.0.0-beta.9.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Betas are not mirrored to the
aagedal.me backup host (`https://aagedal.me/apps/photoagent/`); it is only updated for
stable releases.
