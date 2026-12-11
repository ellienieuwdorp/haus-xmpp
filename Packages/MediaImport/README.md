# MediaImport

Converts WebM and Matroska videos, which AVFoundation cannot open, into something it can. `WebMDemux` reads the
container; the decoders here turn its packets into pixel buffers and PCM, all in software on arm64.

## Decoders

| Codec | Library | Output |
|---|---|---|
| VP8, VP9 (profiles 0 to 3) | libvpx, NEON | 4:2:0 biplanar, 8-bit, or 10-bit for deeper streams |
| AV1 | dav1d, NEON assembly | the same |
| Opus | AudioToolbox | interleaved Float32 at 48 kHz, pre-skip dropped |
| Vorbis | libvorbis with libogg | interleaved Float32 at the stream's rate |

Pixel buffers are IOSurface-backed, video or full range as the stream says, with colour primaries, transfer function
and matrix as attachments: from the bitstream where it signals them, else from the container's Colour element,
else implied by the matrix. 4:2:2 and 4:4:4 chroma is averaged down to 4:2:0. RGB (identity matrix) streams are
refused.

Timing contract for the converter:

- A video frame carries the time of the packet that produced it; frames leave in presentation order, none for a
  packet holding only a hidden frame. Call `drain()` at the end of the stream.
- An audio chunk starts at its packet's time, moved past any frames cut from its start. Opus's pre-skip is dropped,
  so the caller subtracts Matroska's `CodecDelay` from block times. End trimming (`DiscardPadding`) is the caller's.
- AudioToolbox drops the first 120 frames of an Opus stream itself; the decoder counts them toward the pre-skip.

Measured on an M1 Pro, release build, 150-frame 1080p clips, four threads: VP8 220 fps, VP9 450 fps (8-bit) and 440
(10-bit), AV1 290 (8-bit) and 270 (10-bit). Peak memory footprint of the decoding process: VP8 19 MB, VP9 26 and
43 MB, AV1 40 and 72 MB. dav1d runs without frame threading, which would raise AV1 10-bit to about 120 MB. The
libraries add about 1.2 MB to an arm64 release binary.

## Vendored sources

| Library | Version | Revision | Licence |
|---|---|---|---|
| [libvpx](https://chromium.googlesource.com/webm/libvpx/+/6df3ec34557879fff673706f4a1d9fbd0f3a6f0e) | v1.17.0 | `6df3ec34557879fff673706f4a1d9fbd0f3a6f0e` | BSD-3-Clause and the WebM patent grant |
| [dav1d](https://code.videolan.org/videolan/dav1d/-/tree/6c7bee685677fd997a431302be4fea8ea4017606) | 1.5.5 | `6c7bee685677fd997a431302be4fea8ea4017606` | BSD-2-Clause |
| [libvorbis](https://gitlab.xiph.org/xiph/vorbis/-/tree/0657aee69dec8508a0011f47f3b69d7538e9d262) | v1.3.7 | `0657aee69dec8508a0011f47f3b69d7538e9d262` | BSD-3-Clause |
| [libogg](https://gitlab.xiph.org/xiph/ogg/-/tree/be05b13e98b048f0b5a0f5fa8ce514d56db5f822) | v1.3.6 | `be05b13e98b048f0b5a0f5fa8ce514d56db5f822` | BSD-3-Clause |

Retrieved 2026-12-11. Only the files the decoders compile are vendored, unmodified, under each C target's
`upstream/` (public headers under `include/`). The generated files are libvpx's `configure` output (decoders only,
VP9 high bit depth, plain NEON without dot-product, i8mm or SVE extensions, frames capped at 4096x4096), dav1d's
meson `config.h`, one wrapper per dav1d template and bit depth (meson compiles those files twice with
`-DBITDEPTH`), libogg's `config_types.h` and the module maps. `VendorManifest.json` records every file's SHA-256 and
how each generated one was made. Never patch vendored source; an upgrade replaces the whole inventory.

The C targets build for arm64 only: an x86_64 simulator slice fails to compile.

## Testing

```sh
swift test --package-path Packages/MediaImport
python3 -I Packages/MediaImport/Scripts/verify_vendor.py
```

The fixtures are a few kilobytes each, made by `Tests/MediaImportTests/make_fixtures.py` with ffmpeg; tests read
only the committed files. Video tests compare sampled pixels with ffmpeg's decode of the same stream, which
conforming decoders match exactly.
