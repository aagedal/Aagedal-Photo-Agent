# 3.0.0 Beta 8 public release record

Release identity: **3.0.0-beta.8**, build **747**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `39426e0ab5ce3487140798d955605fa0edb38721`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the beta label. The Sparkle item uses the **beta** channel and build 747.

## Changes

Beta 8 ships everything merged since Beta 7 (#128–#131): background Metal shader prewarming,
persistent Develop Metal pipelines, directional RAW texture caching, and prioritized grid
thumbnail decoding; remappable Auto Draft shortcut (`⇧⌘A`), Activity Monitor progress and
cancellation for Auto Draft, prominent-face exposure priority over bright background lights,
and refined white-balance damping for cool/magenta casts; notch-safe native macOS Full Screen
preview and reliable edited RAW loading indicators; serialized face-data and metadata writes;
Develop fallback drawable clearing, crop aspect-ratio fixes, and adding favorite subfolders to
Favorites; plus lock-backed auxiliary `CIContext` storage in `MetalEditPipeline`, as listed in
the changelog.

## Verification

- [Required clean CI](https://github.com/aagedal/Aagedal-Photo-Agent/actions/runs/50513218332)
  passes on the exact application source (clean build and full unfiltered test suite). No
  emergency release-gate override was used.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Release test gate (AuraFace app-level preprocessing/reference) passes; AuraFace is
  included in the app bundle.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations and stapled tickets. Sparkle EdDSA
  signature matches the app's embedded public key.
- App notarization: `864e54b5-2772-49fd-875a-404ef0c869d8` — **Accepted**.
- DMG notarization: `5282c4e6-1745-4ac4-9565-48e60ee6eee9` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-beta.8.dmg`
Size: **266,004,370 bytes**
SHA-256: `66e9b53fc3b78b569c6d1485c4d989c6c22d0b7d0f77b3ac9a3a0572ba286abd`

FFmpeg corresponding source (GPLv3 §6), published as a release asset next to the DMG:
`ffmpeg-9.0.2-photo-agent-source.tar`, SHA-256
`7537e7d1e12647073caee42d2d86b411d5b79fe35a5725baf57eef7c554012c1`. The bundled FFmpeg
binary and its recipe are unchanged since Beta 4, so this is the same archive as Beta 7's
(re-downloaded from that release and hash-checked).

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-beta.8/Aagedal-Photo-Agent-3.0.0-beta.8.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Betas are not mirrored to the
aagedal.me backup host (`https://aagedal.me/apps/photoagent/`); it is only updated for
stable releases.
