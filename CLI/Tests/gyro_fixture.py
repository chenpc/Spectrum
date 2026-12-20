"""Append a synthetic 200 Hz CAMM gyroscope track to our ten-second MP4 fixture."""
import math
from pathlib import Path
import struct
import sys


def ints(*values):
    return struct.pack(">" + "I" * len(values), *values)


def box(name, data):
    return ints(len(data) + 8) + name.encode("ascii") + data


source = Path("SpectrumUITests/E2EFixtures/video_01.mp4").read_bytes()
start = source.index(b"moov") - 4
end = start + int.from_bytes(source[start:start+4], "big")
assert source.index(b"mdat") < start and source[start+12:start+16] == b"mvhd"
scale, duration = struct.unpack_from(">II", source, start+28)
hz = 200
count = round(duration * hz / scale)
samples = b"".join(struct.pack("<HHfff", 0, 2, 0.2 * math.sin(i / 10), 0.01, 0.02)
                   for i in range(count))
matrix = ints(65536, 0, 0, 0, 65536, 0, 0, 0, 1 << 30)
tkhd = box("tkhd", ints(7, 0, 0, 99, 0, duration, 0, 0, 0, 0) + matrix + ints(0, 0))
mdhd = box("mdhd", ints(0, 0, 0, hz, count, 0))
hdlr = box("hdlr", ints(0, 0) + b"meta" + ints(0, 0, 0) + b"CAMM\0")
dinf = box("dinf", box("dref", ints(0, 1) + box("url ", ints(1))))
tables = (box("stsd", ints(0, 1) + box("camm", ints(0, 1)))
          + box("stts", ints(0, 1, count, 1))
          + box("stsc", ints(0, 1, 1, count, 1))
          + box("stsz", ints(0, 16, count))
          + box("stco", ints(0, 1, start + 8)))
minf = box("minf", box("nmhd", ints(0)) + dinf + box("stbl", tables))
track = box("trak", tkhd + box("mdia", mdhd + hdlr + minf))
Path(sys.argv[1]).write_bytes(source[:start] + box("mdat", samples)
                              + box("moov", source[start+8:end] + track) + source[end:])
