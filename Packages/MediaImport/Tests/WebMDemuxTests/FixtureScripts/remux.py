"""Rewrites an ffmpeg-made Matroska file into layouts ffmpeg does not write.

    remux.py recorder SOURCE OUT   unknown-size Segment and Clusters; only Info, Tracks and Clusters; no Duration
                                   and no DefaultDuration, as a browser's MediaRecorder writes
    remux.py laced TRACK SOURCE OUT
                                   runs of up to four SimpleBlocks of TRACK become one laced SimpleBlock, alternating
                                   Xiph and EBML lacing; SeekHead and Cues are dropped because their offsets go stale
"""
import sys

SEGMENT, SEEK_HEAD, INFO, TRACKS, TRACK_ENTRY, CLUSTER, CUES = (
    0x18538067, 0x114D9B74, 0x1549A966, 0x1654AE6B, 0xAE, 0x1F43B675, 0x1C53BB6B)
DURATION, DEFAULT_DURATION, SIMPLE_BLOCK = 0x4489, 0x23E383, 0xA3
MASTERS = {SEGMENT, INFO, TRACKS, TRACK_ENTRY, CLUSTER}
UNKNOWN_SIZE = b"\x01\xff\xff\xff\xff\xff\xff\xff"


def read_vint(data, pos):
    length = 1
    while not data[pos] & (0x80 >> (length - 1)):
        length += 1
    value = data[pos] & (0xFF >> length)
    all_ones = value == 0xFF >> length
    for byte in data[pos + 1:pos + length]:
        value = value << 8 | byte
        all_ones = all_ones and byte == 0xFF
    return value, length, all_ones


def parse(data, pos, end):
    elements = []
    while pos < end:
        _, id_length, _ = read_vint(data, pos)
        element_id = int.from_bytes(data[pos:pos + id_length], "big")
        size, size_length, unknown = read_vint(data, pos + id_length)
        start = pos + id_length + size_length
        stop = end if unknown else start + size
        body = parse(data, start, stop) if element_id in MASTERS else data[start:stop]
        elements.append([element_id, body])
        pos = stop
    return elements


def vint(value):
    length = 1
    while value >= (1 << (7 * length)) - 1:
        length += 1
    return ((1 << (7 * length)) | value).to_bytes(length, "big")


def signed_vint(value):
    length = 1
    while abs(value) > (1 << (7 * length - 1)) - 1:
        length += 1
    return ((1 << (7 * length)) | (value + (1 << (7 * length - 1)) - 1)).to_bytes(length, "big")


def serialize(elements, unknown_ids=()):
    out = b""
    for element_id, body in elements:
        payload = serialize(body, unknown_ids) if isinstance(body, list) else body
        size = UNKNOWN_SIZE if element_id in unknown_ids else vint(len(payload))
        out += element_id.to_bytes((element_id.bit_length() + 7) // 8, "big") + size + payload
    return out


def without(elements, ids):
    return [[i, without(b, ids) if isinstance(b, list) else b] for i, b in elements if i not in ids]


def recorder(top):
    for element in top:
        if element[0] == SEGMENT:
            element[1] = [e for e in element[1] if e[0] in (INFO, TRACKS, CLUSTER)]
    return serialize(without(top, {DURATION, DEFAULT_DURATION}), {SEGMENT, CLUSTER})


def lace(blocks, use_xiph):
    _, track_length, _ = read_vint(blocks[0], 0)
    header, flags = blocks[0][:track_length + 2], blocks[0][track_length + 2]
    frames = [b[track_length + 3:] for b in blocks]
    sizes = b""
    if use_xiph:
        for frame in frames[:-1]:
            sizes += b"\xff" * (len(frame) // 255) + bytes([len(frame) % 255])
    else:
        sizes = vint(len(frames[0]))
        for previous, frame in zip(frames, frames[1:-1]):
            sizes += signed_vint(len(frame) - len(previous))
    lacing = 0x02 if use_xiph else 0x06
    return header + bytes([flags | lacing, len(frames) - 1]) + sizes + b"".join(frames)


def laced(top, track):
    use_xiph = True
    for segment in (e for e in top if e[0] == SEGMENT):
        segment[1] = [e for e in segment[1] if e[0] not in (SEEK_HEAD, CUES)]
        for cluster in (e for e in segment[1] if e[0] == CLUSTER):
            children, run = [], []
            for child in cluster[1] + [[None, b""]]:
                if child[0] == SIMPLE_BLOCK and read_vint(child[1], 0)[0] == track and len(run) < 4:
                    run.append(child[1])
                    continue
                if len(run) > 1:
                    children.append([SIMPLE_BLOCK, lace(run, use_xiph)])
                    use_xiph = not use_xiph
                elif run:
                    children.append([SIMPLE_BLOCK, run[0]])
                run = [child[1]] if child[0] == SIMPLE_BLOCK and read_vint(child[1], 0)[0] == track else []
                if child[0] is not None and not run:
                    children.append(child)
            cluster[1] = children
    return serialize(top)


def main():
    mode, *rest = sys.argv[1:]
    source, out = rest[-2:]
    with open(source, "rb") as file:
        data = file.read()
    top = parse(data, 0, len(data))
    result = recorder(top) if mode == "recorder" else laced(top, int(rest[0]))
    with open(out, "wb") as file:
        file.write(result)


main()
