"""Prints the colour of one pixel of a PNG capture as RRGGBB.

Usage: python3 -I scripts/pixel.py FILE X Y
"""
import struct
import sys
import zlib


def pixel(path, px, py):
    d = open(path, 'rb').read()
    i = 8
    idat = b''
    while i < len(d):
        n, t = struct.unpack('>I4s', d[i:i + 8])
        c = d[i + 8:i + 8 + n]
        i += 12 + n
        if t == b'IHDR':
            w, h, _, ct = struct.unpack('>IIBB', c[:10])
        elif t == b'IDAT':
            idat += c
    raw = zlib.decompress(idat)
    bpp = {2: 3, 6: 4}[ct]
    s = w * bpp
    prev = bytearray(s)
    o = 0
    for y in range(py + 1):
        f = raw[o]
        line = bytearray(raw[o + 1:o + 1 + s])
        o += 1 + s
        for x in range(s):
            a = line[x - bpp] if x >= bpp else 0
            b = prev[x]
            cc = prev[x - bpp] if x >= bpp else 0
            if f == 1:
                line[x] = (line[x] + a) & 255
            elif f == 2:
                line[x] = (line[x] + b) & 255
            elif f == 3:
                line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                p = a + b - cc
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - cc)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else cc)) & 255
        prev = line
    return tuple(prev[px * bpp:px * bpp + 3])



print('%02x%02x%02x' % pixel(sys.argv[1], int(sys.argv[2]), int(sys.argv[3])))
