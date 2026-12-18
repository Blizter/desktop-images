#!/usr/bin/env python3
"""A 1 kHz sine, 48 kHz s16le stereo, for ever, on stdout (test only: piped into `pacat` for the
desktop's null sink, so that the web client's audio player has something to buffer)."""
import math
import struct
import sys

phase = 0
out = sys.stdout.buffer
while True:
    block = bytearray()
    for n in range(phase, phase + 960):
        sample = int(0.5 * 32767 * math.sin(2 * math.pi * 1000 * n / 48000))
        block += struct.pack("<hh", sample, sample)
    out.write(block)
    out.flush()
    phase += 960
