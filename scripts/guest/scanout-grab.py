#!/usr/bin/env python3
"""Save what /dev/dri/card0 is scanning out right now as a PNG (run as root).

It reads the framebuffer attached to the CRTC, not a compositor screenshot, so
it shows what really goes to the VM display. The hardware cursor is a separate
plane and is not included. Half size and 4 bits per channel, to keep the file
small enough for the serial console.

    sudo python3 scanout-grab.py OUT.png
"""
import ctypes, fcntl, mmap, os, struct, sys, zlib


def ioctl(fd, nr, buf):
    fcntl.ioctl(fd, (3 << 30) | (len(buf) << 16) | (ord('d') << 8) | nr, buf, True)
    return buf


fd = os.open('/dev/dri/card0', os.O_RDWR | os.O_CLOEXEC)
res = ioctl(fd, 0xA0, bytearray(64))                      # GETRESOURCES: counts
ncrtc = struct.unpack_from('8I', res, 32)[1]
ids = (ctypes.c_uint32 * ncrtc)()
req = bytearray(64)
struct.pack_into('4Q8I', req, 0, 0, ctypes.addressof(ids), 0, 0, 0, ncrtc, 0, 0, 0, 0, 0, 0)
ioctl(fd, 0xA0, req)
for crtc in ids:
    c = bytearray(104)                                    # GETCRTC
    struct.pack_into('I', c, 12, crtc)
    ioctl(fd, 0xA1, c)
    fb = struct.unpack_from('I', c, 16)[0]
    if fb:
        break
else:
    sys.exit('no CRTC has a framebuffer')
f = bytearray(28)                                         # GETFB
struct.pack_into('I', f, 0, fb)
_, w, h, pitch, bpp, depth, handle = struct.unpack('7I', ioctl(fd, 0xAD, f))
print(f'scanout: crtc {crtc} fb {fb} {w}x{h} pitch {pitch} bpp {bpp} depth {depth}')
if bpp != 32 or not handle:
    sys.exit('not a readable 32-bit framebuffer')
m = bytearray(16)                                         # MAP_DUMB
struct.pack_into('I', m, 0, handle)
off = struct.unpack_from('Q', ioctl(fd, 0xB3, m), 8)[0]
mem = mmap.mmap(fd, pitch * h, mmap.MAP_SHARED, mmap.PROT_READ, offset=off)
data = mem[:]                                             # one copy, then work on it
coarse = bytes((v & 0xF0) | (v >> 4) for v in range(256))
rows, colours = [], set()
for y in range(0, h - 1, 2):
    line = data[y * pitch:y * pitch + w * 4]
    out = bytearray(w // 2 * 3)
    for i, src in enumerate((2, 1, 0)):                   # BGRX -> RGB
        out[i::3] = line[src::8][:w // 2].translate(coarse)
    rows.append(b'\0' + bytes(out))
    colours.update(line[x:x + 3] for x in range(0, len(line), 64))
print(f'distinct colours in a sample of the scanout: {len(colours)}')


def chunk(tag, body):
    return struct.pack('>I', len(body)) + tag + body + struct.pack('>I', zlib.crc32(tag + body))


with open(sys.argv[1], 'wb') as o:
    o.write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w // 2, len(rows), 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b''.join(rows), 9)) + chunk(b'IEND', b''))
