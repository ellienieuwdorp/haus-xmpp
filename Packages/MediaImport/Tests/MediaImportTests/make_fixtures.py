#!/usr/bin/env python3
"""Regenerate the decoder fixtures: python3 -I Tests/MediaImportTests/make_fixtures.py (needs ffmpeg and ffprobe).

Each stream is encoded into Matroska, so its packets and CodecPrivate are exactly what a WebM file carries, then
its packets are written as IVF (timestamps in milliseconds) and its CodecPrivate beside it. Video shows a solid red
16x16 square at the top left over a moving pattern; audio is a sine per channel. VP9 is encoded in two passes over a
zooming fractal, which makes libvpx emit hidden alt-ref frames inside superframes. testsrc2 rounds odd sizes down, so
odd-sized streams use the fractal too. SVT-AV1 takes its colour signalling only through its own parameters.

The converter tests also read whole files: the two made here and copies of four of WebMDemuxTests' fixtures
(vp8-opus.webm, av1-opus.webm, vp9-vorbis.mkv and recorder.webm), which its make-fixtures.sh makes.
"""
import json
import os
import re
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "Fixtures")
TEST_PATTERN = "testsrc2=size={size}:rate=30"
FRACTAL = "mandelbrot=size={size}:rate=30,format=yuv420p"
RED_SQUARE = ",drawbox=x=0:y=0:w=16:h=16:color=red@1:t=fill"


def run(*args):
    subprocess.run(args, check=True, capture_output=True)


def hexdump(text):
    data = bytearray()
    for line in text.strip().splitlines():
        match = re.match(r"^[0-9a-f]{8}: (.{39})", line)
        if match:
            data += bytes.fromhex(match.group(1).replace(" ", ""))
    return bytes(data)


def dump(path):
    probe = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_packets", "-show_data", "-of", "json",
                            path], check=True, capture_output=True, text=True).stdout
    info = json.loads(probe)
    stream = info["streams"][0]
    num, den = (int(x) for x in stream["time_base"].split("/"))
    packets = [(round(int(p["pts"]) * 1000 * num / den), hexdump(p["data"])) for p in info["packets"]]
    return packets, hexdump(stream.get("extradata", ""))


def write_ivf(name, fourcc, packets, width=0, height=0):
    with open(os.path.join(OUT, name), "wb") as f:
        f.write(struct.pack("<4sHH4sHHIII4x", b"DKIF", 0, 32, fourcc, width, height, 1000, 1, len(packets)))
        for pts, data in packets:
            f.write(struct.pack("<IQ", len(data), pts & 0xFFFFFFFFFFFFFFFF) + data)


def encode(tmp, name, inputs, codec_args, frames=None, seconds=None, two_pass=False):
    path = os.path.join(tmp, name + ".mkv")
    limit = ["-frames:v", str(frames)] if frames else ["-t", str(seconds)]
    passes = [["-pass", "1", "-passlogfile", os.path.join(tmp, name)],
              ["-pass", "2", "-passlogfile", os.path.join(tmp, name)]] if two_pass else [[]]
    for extra in passes:
        run("ffmpeg", "-y", "-v", "error", *inputs, *limit, *codec_args, *extra, "-f", "matroska", path)
    return dump(path)


def video(tmp, name, size, codec_args, frames=12, source=TEST_PATTERN, two_pass=False):
    inputs = ["-f", "lavfi", "-i", source.format(size=size) + RED_SQUARE]
    return encode(tmp, name, inputs, codec_args, frames=frames, two_pass=two_pass)


def main():
    os.makedirs(OUT, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        vp8 = ["-c:v", "libvpx", "-b:v", "300k", "-auto-alt-ref", "1", "-lag-in-frames", "8"]
        packets, _ = video(tmp, "vp8", "97x63", vp8, source=FRACTAL)
        write_ivf("vp8.ivf", b"VP80", packets, 97, 63)

        vp9 = ["-c:v", "libvpx-vp9", "-b:v", "200k", "-auto-alt-ref", "1", "-lag-in-frames", "8"]
        first, _ = video(tmp, "vp9a", "96x64", vp9, frames=20, source=FRACTAL, two_pass=True)
        second, _ = video(tmp, "vp9b", "81x59", vp9, frames=10, source=FRACTAL, two_pass=True)
        offset = first[-1][0] + 33
        write_ivf("vp9.ivf", b"VP90", first + [(pts + offset, data) for pts, data in second], 96, 64)

        vp9_10 = vp9 + ["-pix_fmt", "yuv420p10le", "-profile:v", "2", "-colorspace", "bt2020nc",
                        "-color_primaries", "bt2020", "-color_trc", "smpte2084"]
        packets, _ = video(tmp, "vp9-10bit", "64x48", vp9_10, frames=6)
        write_ivf("vp9-10bit.ivf", b"VP90", packets, 64, 48)

        av1 = ["-c:v", "libsvtav1", "-preset", "8", "-crf", "30", "-g", "6"]
        packets, av1c = video(tmp, "av1", "98x66", av1)
        write_ivf("av1.ivf", b"AV01", packets, 98, 66)
        open(os.path.join(OUT, "av1.av1c"), "wb").write(av1c)

        av1_10 = av1 + ["-pix_fmt", "yuv420p10le", "-color_range", "pc", "-colorspace", "bt2020nc",
                        "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-svtav1-params",
                        "color-primaries=9:transfer-characteristics=16:matrix-coefficients=9:color-range=1"]
        packets, av1c = video(tmp, "av1-10bit", "64x64", av1_10, frames=6)
        write_ivf("av1-10bit.ivf", b"AV01", packets, 64, 64)
        open(os.path.join(OUT, "av1-10bit.av1c"), "wb").write(av1c)

        stereo = ["-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-f", "lavfi", "-i",
                  "sine=frequency=1000:sample_rate=48000", "-filter_complex", "amerge=inputs=2"]
        packets, head = encode(tmp, "opus", stereo, ["-c:a", "libopus", "-b:a", "96k"], seconds=0.5)
        write_ivf("opus.ivf", b"OPUS", packets)
        open(os.path.join(OUT, "opus.head"), "wb").write(head)

        stereo44 = [arg.replace("48000", "44100") for arg in stereo]
        packets, headers = encode(tmp, "vorbis", stereo44, ["-c:a", "vorbis", "-strict", "-2", "-b:a", "128k"],
                                  seconds=0.5)
        write_ivf("vorbis.ivf", b"VRBS", packets)
        open(os.path.join(OUT, "vorbis.headers"), "wb").write(headers)

        # Whole files for the converter: 10-bit VP9 tagged BT.2020 PQ, and H.264 in Matroska, which has no decoder here.
        # Only setparams makes the muxer write the Colour element; the encoder options alone reach the bitstream.
        tags = ",setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv"
        pattern = ["-f", "lavfi", "-i", TEST_PATTERN.format(size="64x48") + RED_SQUARE + tags, "-frames:v", "6"]
        run("ffmpeg", "-y", "-v", "error", *pattern, *vp9_10, "-f", "webm", os.path.join(OUT, "vp9-10bit.webm"))
        run("ffmpeg", "-y", "-v", "error", *pattern, "-c:v", "libx264", "-f", "matroska", os.path.join(OUT, "h264.mkv"))
    for name in sorted(os.listdir(OUT)):
        print(name, os.path.getsize(os.path.join(OUT, name)))


if __name__ == "__main__":
    sys.exit(main())
