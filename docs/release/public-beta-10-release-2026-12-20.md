# 3.0.0 Beta 10 public release record

Release identity: **3.0.0-beta.10**, build **749**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `df6d362feb343a6b6dbc62e5881c7c0ba45831e0`.
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the beta label. The Sparkle item uses the **beta** channel and build 749.

## Changes

Beta 10 ships everything merged since Beta 9 (#143 plus the pre-release cache reliability fix):
constrained `FlowLayout` and `MissionFlowChipLayout` wrapping with single-line tail truncation,
full-text tooltips, capped partial-keyword promotion popovers, and sidebar clipping so long
keyword or person chips no longer overflow the Metadata panel or Mission Planning editor;
much faster multi-split pane switching in Organize via a shared filter/sort toolbar,
frame-0 active-pane selection border updates, bounded warm face and technical metadata caches,
isolated active-pane face-count observation, and debounced session persistence; individually
collapsible and drag-reorderable Develop sidebar scopes (`Waveform`, `RGB Parade`,
`Vectorscope`, `Chromaticity`) that skip hidden render work and persist order; Image Analysis
toolbar streamlining, Space-pan beep suppression, middle-mouse drag panning, direct scope
region dragging from Full Image mode, and full Retina vector rendering for annotations, scope
regions, and pixel crosshairs at any zoom level; plus clearing stale `CGImage` addresses from
`RedactionPlaceholderTracking` on clean tracked renders so reused heap addresses never skip
edited thumbnail or preview cache insertion, as listed in the changelog.

## Verification

- Full local CI (`scripts/ci/validate_repository.sh`, clean `build-for-testing`, and
  unfiltered `test-without-building` — 5,254 tests across 494 suites, 5,252 passed, 0 failed,
  2 skipped) passes on the exact application source (`df6d362feb343a6b6dbc62e5881c7c0ba45831e0`)
  per user request to perform CI, build, and signing locally. The release test gate override
  is recorded in `build/release/release-test-gate.json` and `release-test-gate-audit.jsonl`.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Release test gate (AuraFace app-level preprocessing/reference) passes; AuraFace is
  included in the app bundle.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled
  tickets. Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `7e5aa11c-4786-4e13-9b2f-8c03bf48f32b` — **Accepted**.
- DMG notarization: `c4cea0dc-ce54-4aad-9edb-5a4f1bc51f7d` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-beta.10.dmg`
Size: **268,801,190 bytes**
SHA-256: `70cf89e6e708d72b71ae558ccb3da7d6d4c6bff16a461c18a455def22248a93c`

FFmpeg corresponding source (GPLv3 §6), published as a release asset next to the DMG:
`ffmpeg-9.0.2-photo-agent-source.tar`, SHA-256
`7537e7d1e12647073caee42d2d86b411d5b79fe35a5725baf57eef7c554012c1`. The bundled FFmpeg
binary and its recipe are unchanged since Beta 4, so this is the same archive as Beta 9's
(re-downloaded from that release and hash-checked).

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-beta.10/Aagedal-Photo-Agent-3.0.0-beta.10.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Betas are not mirrored to the
aagedal.me backup host (`https://aagedal.me/apps/photoagent/`); it is only updated for
stable releases.
