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
43 MB, AV1 40 and 72 MB. The libraries add about 1.2 MB to an arm64 release binary.

The C libraries build with `-Os` and `NDEBUG`, and the Swift targets with `-O`, in every configuration, so a Debug
app decodes as fast as a Release one; unoptimised, 1080p 10-bit VP9 decoded at about 30 fps. `DecoderThreading`
picks the threads: `.frugal`, four threads with each frame decoded by itself as measured above, is for share
extensions; `.allCores` uses every active core with VP9 row threading and dav1d frame threading two frames deep, for
the app. Deeper frame threading would convert 2160p 10-bit AV1 40 percent faster for another 230 MB.

## Conversion

`WebMSource(url:)` picks the first enabled video track and audio track (the default one if any is), refuses codecs
without a decoder (`unsupportedCodec`) and files without video (`noVideoTrack`), and decodes the first picture to
learn its size, bit depth and colour. `WebMConversion.convert` then writes an MP4 to edit and encode from:

- Video: HEVC, Main for 8-bit and Main 10 with the colour tags for deeper, at 0.18 bits per pixel per frame (less
  for a long source, down to 0.1, so the copy stays near 1 GiB) and never more than twice the source file's rate,
  encoded for speed, one key frame a second, no B-frames. The display size keeps its aspect ratio, its short edge at
  most 1080; at most `maximumFrameRate` pictures a second, 60 at most, keeping every second or third picture of a
  faster source so they stay evenly spaced, and dropping the rest before they are copied out of the decoder; a stream
  that changes size is scaled to its first. Alpha is ignored. The app asks for the rate
  VideoSizePlan sends the converted length at, so a long 60 fps source converts at 30.
- Audio: AAC stereo at 192 kb/s, at 44.1 or 48 kHz as the source, else resampled to 48 kHz. Opus and Vorbis
  multichannel is mixed down from the Vorbis channel order. The track is laid out gaplessly: a chunk within its own
  length or 50 ms of where the last ended follows on; real gaps get silence.
- Time zero is the first video frame. A length cap stops both tracks and marks the output cut; cancellation and the
  deadline, on an injected clock, delete the output.

Each track has its own reader and pump: the writer holds one input back until the other catches up, so one loop in
file order would stall. Readiness comes from the inputs' key-value observation; the async receivers stop resuming
once appends outpace a non-real-time encoder. Within the video pump, decoding runs one picture ahead of scaling and
appending, in a task of its own, so the decoder never waits for the hardware scaler. Pictures go through a pool of
three, which bounds the frames the writer queues.

The hardware encoder sets the pace at 1080p: on an M1 Pro, HEVC takes about 165 pictures a second, 250 when it
favours speed, and H.264 about 180 either way. Measured there with synthetic `testsrc2` clips with Opus, Debug and
Release alike, `.allCores` unless noted:

| Source | Converts in | Times real time | Peak footprint |
|---|---|---|---|
| 30 s 1080p30 VP8, VP9, AV1 | 4.0, 3.4, 3.4 s | 7.4 to 8.8 | 72, 118, 136 MB |
| the same, `.frugal` | 4.0, 3.4, 3.5 s | 7.5 to 8.9 | 73, 88, 105 MB |
| 3 min 1920x1088 59.94 fps 10-bit PQ VP9, 12.6 Mb/s, at 30 fps | 20.7 s | 8.7 | 191 MB |
| the same at 60 fps | 40.7 s | 4.4 | 192 MB |
| 20 s 2160p30 10-bit VP9, AV1 | 4.1, 4.7 s | 4.9, 4.2 | 380, 515 MB |
| 10 s 2160p60 10-bit VP9, at 30 and 60 fps | 3.3, 4.0 s | 3.0, 2.5 | 385 MB |

The 3-minute clip's copy is 254 MB at 30 fps. Decoding alone takes 26 to 80 MB of the `.frugal` figures at 1080p and
104 to 270 MB at 2160p; the rest is the encoder, which costs the same for any source of the copy's size.
`WebMSource.decodingFootprint` estimates the decoding share from these figures. Audio stays within 0.5 ms of the
video for Opus and for Vorbis at 22.05, 44.1, 48 and 96 kHz.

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
