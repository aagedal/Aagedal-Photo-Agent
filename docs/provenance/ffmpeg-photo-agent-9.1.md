# Bundled FFmpeg 9.1 Photo Agent variant

Photo Agent bundles the static arm64 `photo-agent` FFmpeg 9.1 ("Gauss") build produced from
`ffmpeg-apple-silicon` commit `88fdd9f613078bfa68cf53b6b03a0e796e697765` (`t3/build-ffmpeg-9-1`).
The previous 9.0.2 record remains historical evidence in
[ffmpeg-photo-agent-9.0.2.md](ffmpeg-photo-agent-9.0.2.md).

## Artifact and source identity

- Supplied archive: `dist/9.1/ffmpeg-9.1-photo-agent-signed.zip`
  (SHA-256 `e9ceb3e82f6444fc0d8891346b8e90499795999a6a5b7e2a36b16b2225f43dee`).
- Bundled destination: `Aagedal Photo Agent/Resources/ffmpeg`.
- SHA-256: `474407d87ee58a70502e18cc41b1c2ba0d82f66c02e3e5def470dec34f8bde25`.
- Size: 60,719,792 bytes.
- Architecture: arm64; Developer ID Application: Truls Aagedal (3R5QGG9DW6),
  hardened runtime and secure timestamp. App builds re-sign the copied helper and
  regenerate `whisper-runtime.json`.
- Recipe deployment target: macOS 11.0.
- Original upstream archive: `ffmpeg-9.1.tar.xz`, SHA-256
  `1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433`.
- Builder revision: `88fdd9f613078bfa68cf53b6b03a0e796e697765` (`t3/build-ffmpeg-9-1`).

## Source modifications

- **Whisper canonical JSON + word details (`libavfilter/af_whisper.c`):**
  - Upstream 9.1 member SHA-256: `ebf55032923ab03d9d2e40c2604198883c3957fe18e089b9157d85105e747dea`.
  - Patched member SHA-256: `426d77efd5678d610d095b9f7552a097a39c7798367b4bbfdb0dcb2fe6d15ee4`.
  - Canonical JSON output with sample-bounded integer millisecond timestamps, propagated
    errors, `initial_prompt`, token probability `p`, and detected `language` (`start,end,text,p,language`).
- **YADIF VideoToolbox Metal autorelease teardown (`libavfilter/vf_yadif_videotoolbox.m`):**
  - Upstream in FFmpeg 9.1 (local patch retired; 9.1 source pinned at
    `ab6841fd7952c472fcbd15b48f2ebe7657ac6146a4d31cd78926e0d203029bac`).
- **OpenJPEG encoder caps & IMF profiles (`libavcodec/libopenjpegenc.c`):**
  - Adds `max_cs_size`, `max_comp_size`, and IMF profiles (`imf_2k`–`imf_8k_r`).
- **MOV H.264 `fiel` atom (`libavformat/movenc.c`):**
  - Writes QuickTime `fiel` atom for interlaced H.264 in MOV containers.

## Retained build recipe and notices

- Full retained recipe snapshot: [ffmpeg-photo-agent-9.1-build/](ffmpeg-photo-agent-9.1-build/).
- Full configure flags and external library versions (including `libaom 3.15.3`,
  `libsvtav1 4.3.0`, `libjxl 0.13.0`, `libwebp 1.6.0`, `whisper 1.9.5`):
  [ffmpeg-photo-agent-9.1-README.md](ffmpeg-photo-agent-9.1-README.md).
- Dependency notices:
  [License-FFmpeg-Dependencies.txt](../../Aagedal%20Photo%20Agent/Resources/Licenses/License-FFmpeg-Dependencies.txt).
- License: GPL-3.0-or-later (`--enable-gpl --enable-version3`, no `--enable-nonfree`).
