#!/bin/bash
# Regenerates the WebMDemuxTests fixtures with ffmpeg 9.1 (libvpx, libsvtav1, libopus and its native Vorbis encoder).
# The tests read only the committed files; expected values in the tests come from ffprobe on these exact files.
#
#   Tests/WebMDemuxTests/FixtureScripts/make-fixtures.sh [ffmpeg]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out="$here/../Fixtures"
ffmpeg=${1:-ffmpeg}
common=(-hide_banner -loglevel error -y
    -f lavfi -i testsrc2=size=96x64:rate=10:duration=1
    -f lavfi -i sine=frequency=440:sample_rate=48000:duration=1
    -fflags +bitexact -flags +bitexact -threads 1 -b:v 40k -g 5 -ac 1)
opus=(-c:a libopus -b:a 12k)

"$ffmpeg" "${common[@]}" -c:v libvpx "${opus[@]}" "$out/vp8-opus.webm"
"$ffmpeg" "${common[@]}" -c:v libvpx-vp9 "${opus[@]}" "$out/vp9-opus.webm"
"$ffmpeg" "${common[@]}" -c:v libsvtav1 "${opus[@]}" "$out/av1-opus.webm" 2>/dev/null
"$ffmpeg" "${common[@]}" -c:v libvpx-vp9 -c:a vorbis -strict experimental -ac 2 "$out/vp9-vorbis.mkv"

# ffmpeg writes known-size Clusters even with -live 1 and never laces, so these two are rewritten from its output.
"$ffmpeg" "${common[@]}" -c:v libvpx-vp9 "${opus[@]}" -f webm -live 1 -cluster_time_limit 300 pipe:1 |
    python3 -I "$here/remux.py" recorder /dev/stdin "$out/recorder.webm"
python3 -I "$here/remux.py" laced 2 "$out/vp9-vorbis.mkv" "$out/vp9-vorbis-laced.mkv"
