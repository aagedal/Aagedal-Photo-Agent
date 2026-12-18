# 3.0.0 Beta 7 public release record

Release identity: **3.0.0-beta.7**, build **746**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `bd4ccb7344b028f6d93fa21387e9161cac59d9b2`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the beta label. The Sparkle item uses the **beta** channel and build 746.

## Changes

Beta 7 ships everything merged since Beta 6 (#116–#126): the Keyboard Shortcuts window
(⌥⌘K) with live layout-aware keyboard, dual bindings and `.apkeys` presets, face-aware
Auto Draft in Develop and Browser (with vectorscope skin-tone tint balancing, expanded
contrast/blacks and background batch queuing), post-import Auto Draft and automatic folder
face scanning, live face group editing during scans with faster scans and larger previews,
browser tab/split/folder session restore, PSD/PSB browsing, full-screen video playback and
Space-safe preview focus restoration, Match Setup inline team creation with a `.txt`
roster guide, `⌘W` background-work close confirmation, Develop folder-switch reliability,
and Metal/security hardening, as listed in the changelog.

## Verification

- [Required clean CI](https://github.com/aagedal/Aagedal-Photo-Agent/actions/runs/50390514120)
  passes on the exact application source (clean build and full unfiltered test suite,
  Xcode 26.6). No emergency release-gate override was used.
- The release archive was built with **Xcode 27.3 (27C47)**, while CI used Xcode 26.6.
- Release test gate (AuraFace app-level preprocessing/reference) passes; AuraFace is
  included in the app bundle.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations and stapled tickets. Sparkle EdDSA
  signature matches the app's embedded public key.
- App notarization: `a43e033a-7a69-4a0b-8382-b87c806b1ee9` — **Accepted**.
- DMG notarization: `5320f91d-c0a2-4fd0-937f-a076d64ef69c` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-beta.7.dmg`
Size: **266,877,107 bytes**
SHA-256: `69a2bc5ab367bac32f2539f42910a5357e309559dfa81ad5ba54787aa29cf992`

FFmpeg corresponding source (GPLv3 §6), published as a release asset next to the DMG:
`ffmpeg-9.0.2-photo-agent-source.tar`, SHA-256
`7537e7d1e12647073caee42d2d86b411d5b79fe35a5725baf57eef7c554012c1`. The bundled FFmpeg
binary and its recipe are unchanged since Beta 4, so this is the same archive as Beta 6's
(re-downloaded from that release and hash-checked).

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-beta.7/Aagedal-Photo-Agent-3.0.0-beta.7.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Betas are not mirrored to the
aagedal.me backup host (`https://aagedal.me/apps/photoagent/`); it is only updated for
stable releases.
