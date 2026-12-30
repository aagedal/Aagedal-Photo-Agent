# 3.0.0 RC 3 public release record

Release identity: **3.0.0-rc.3**, build **755**, minimum macOS **26.0**, **Apple Silicon**.
Application source: `a4d871bebaada7978a985c29d77567c6f0a24615` (merge of #175; same tree as
`7eaefcd20133d1b19397811daafe0f592499fa96`).
The numeric bundle short version remains `3.0.0`; `AagedalReleaseVersion`
provides the release-candidate label. The Sparkle item uses the **beta** channel and build 755
so existing 3.0 beta and RC testers receive RC 3 and future RCs and the eventual stable 3.0.0
release, while 2.x stable installations remain untouched.

## Changes

RC 3 ships everything merged since RC 2 (#169, #170, #171, #172, #173, #174) plus a pre-RC3
bug-audit pass (#175): a face review queue next to the face groups (Known People suggestions,
doubtful faces, possible merges, runner-up answers, naming as you go, filter-scoped queues, undo);
Known People labels groups instead of merging them, with same-photo and rejection clustering rules;
Person Names links to Known People and team sheets (team import under sport categories, Move to
Category, multilingual sport categories, external-edit reload); jersey review polish (confirmed
numbers placed in face groups, review during scans, Match Setup kit colours, jersey-only scans);
a missing-list hint for `@`/`#` mentions; and the AuraFace face model downloaded from Hugging Face
on first use instead of bundled. The audit fixed face review undo dropping scan results, Known
People "Yes" merging into a group that no longer had the person, merges losing "no" answers, the
review queue's "name the group" moving one face, and the team import overwriting an unreadable
Person Names list.

## Verification

- Full local CI on `7eaefcd2` (identical tree): `scripts/ci/validate_repository.sh`,
  `Vendor/web-download-runtime/bin/python3 -I -B scripts/web_downloads/test_bridge.py` (10 tests),
  clean `build-for-testing`, and serial unfiltered `test-without-building` — 5,705 tests across
  522 suites. The only 2 failures were environment-only: the signed Whisper admission test (needs a
  signed bundle; passes in a signed build) and the MCP helper hardened-runtime check (always fails
  with `ENABLE_HARDENED_RUNTIME=NO`). GitHub's macOS runners did not pick up the main push CI run,
  so the local-CI release test gate override is recorded in `build/release/release-test-gate.json`
  and `release-test-gate-audit.jsonl`.
- The release archive was built with **Xcode 27.3 (27C47)**.
- Bundled components validated against `bundled-components.json`; the exported app carries no
  AuraFace model payload (`validate_model_omission.py`). The AuraFace reference test gate passes
  against the pinned model.
- `whisper-runtime.json` matches the Developer ID-signed FFmpeg 9.1 binary and bundled Silero VAD
  model.
- Apple Silicon Release archive and Developer ID export succeed; Gatekeeper accepts the DMG.
  App and DMG have accepted Apple notarizations (`notary` keychain profile) and stapled
  tickets. Sparkle EdDSA signature matches the app's embedded public key.
- App notarization: `2a8998d8-9d84-474c-b97a-7a817aaf7d38` — **Accepted**.
- DMG notarization: `860cb110-cbc8-43bd-88b7-6463c0a367c5` — **Accepted**.

## Artifact

File: `Aagedal-Photo-Agent-3.0.0-rc.3.dmg`
Size: **156,332,829 bytes**
SHA-256: `08129d05705c0b10e686b323f2dd7d6769f0fed4965e490e16447975ebbee460`

Bundled FFmpeg provenance (GPLv3 §6): unchanged from RC 2 — the static `photo-agent` FFmpeg 9.1
("Gauss") binary built from `ffmpeg-apple-silicon` commit
`88fdd9f613078bfa68cf53b6b03a0e796e697765`, with the retained build recipe and patches in
`docs/provenance/ffmpeg-photo-agent-9.1-build/` and `docs/provenance/ffmpeg-photo-agent-9.1.md`.

## Publication

GitHub is the primary download host and appcast source: the Sparkle enclosure points at
`https://github.com/aagedal/Aagedal-Photo-Agent/releases/download/3.0.0-rc.3/Aagedal-Photo-Agent-3.0.0-rc.3.dmg`,
and the canonical feed is the GitHub `main` `appcast.xml`. Prereleases are not mirrored to the
aagedal.me backup host; it is only updated for stable releases.
