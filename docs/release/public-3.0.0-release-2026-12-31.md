# 3.0.0 public release record

Release identity: **3.0.0**, build **756**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `bb5d247ac2ed749c7460f584627e2b2503ba47af` (merge of #192; same tree as
`e006b1f6357cd53697e733e7e43b7d568add377d`).
This is the stable 3.0.0 release. The Sparkle item has **no channel**, so 2.x stable installs and 3.0
beta/RC installs all receive it. `sparkle:minimumAutoupdateVersion` 740 makes installs older than the
first 3.0 build (2.x) show the update alert with its "back up first" notes instead of installing
silently.

## Changes

3.0.0 ships everything since RC 3 (#177–#191) plus a final audit pass (#192):
- fixed colour-label read-back verification broken by #188,
- data-language defaults kept on the Mac's language instead of the App Language override,
- "Force Full" face + jersey rescans that weren't full,
- Known People rematches dropping review undo,
- MCP team updates overwriting category and emblem,
- What's New items,
- the Description Assistant hidden until 3.1 (`DescriptionAssistantAvailability.isAvailable`); dictation
  ships.

## Verification

- Full local CI on `8c884aa6` (tree differs from the release source only by one docs whitespace fix):
  `scripts/ci/validate_repository.sh`,
  `Vendor/web-download-runtime/bin/python3 -I -B scripts/web_downloads/test_bridge.py`, clean
  `build-for-testing`, and serial unfiltered `test-without-building`: 5,769 tests in 529 suites. The
  only 2 failures were environment-only: the signed Whisper admission test (needs a signed bundle) and
  the MCP helper hardened-runtime check (always fails with `ENABLE_HARDENED_RUNTIME=NO`).
- Repository validation passed on GitHub for `e006b1f6`. GitHub's macOS runners did not pick up the main
  push CI run, so the local-CI release test gate override is recorded in
  `build/release/release-test-gate.json` and `release-test-gate-audit.jsonl`.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Bundled components match `bundled-components.json`. The exported app has no AuraFace model payload
  (`validate_model_omission.py`), and the AuraFace reference test gate passes against the pinned model.
- `whisper-runtime.json` matches the Developer ID-signed FFmpeg 9.1 binary and the bundled Silero VAD
  model.
- The Apple Silicon Release archive and Developer ID export succeed.
- Gatekeeper accepts the DMG.
- The app and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled tickets.
- The Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `89215045-687d-4861-b40e-e5b6b7ee6ca0`: **Accepted**.
- DMG notarization: `8f7ad95c-278f-4e2f-965b-6eb257a77775`: **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0.dmg`
Size: **158,249,263 bytes**
SHA-256: `05a3337bb0d3521e82e0541b7ea6d8e492007c3f645656c072badc6492895c72`

Bundled FFmpeg provenance (GPLv3 §6) is unchanged from RC 2: the static `photo-agent` FFmpeg 9.1
("Gauss") binary built from `ffmpeg-apple-silicon` commit
`88fdd9f613078bfa68cf53b6b03a0e796e697765`, with the retained build recipe and patches in
`docs/provenance/ffmpeg-photo-agent-9.1-build/` and `docs/provenance/ffmpeg-photo-agent-9.1.md`.

## Publication

- **Primary:** GitHub is the primary download host and appcast source. The Sparkle enclosure points at
  `https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0/Aagedal-Photo-Agent-3.0.0.dmg`.
  The canonical feed is the GitHub `main` `appcast.xml`.
- **Backup:** as a stable release, 3.0.0 is also mirrored to the aagedal.me backup host at
  `https://aagedal.me/apps/photoagent/Aagedal-Photo-Agent-3.0.0.dmg`, with the fallback feed
  `https://aagedal.me/apps/appcast/photoagent.xml`.
