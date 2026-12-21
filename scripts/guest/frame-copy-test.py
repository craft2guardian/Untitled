# Stage 3b guest test (Documentation/GPU.md). Run as root in a guest booted with
# hvctl boot-iso --probe-virtio gpu-blob, after "systemctl stop display-manager"
# (it takes over the display). Times copying a frame from a host blob into the
# framework GPU's scanout buffer and showing it, and tries a zero-copy import.
import ctypes, fcntl, glob, mmap, os, struct, time

def iowr(nr, size):
    return (3 << 30) | (size << 16) | (ord('d') << 8) | nr

def ioctl(fd, req, buf):
    b = bytearray(buf)
    fcntl.ioctl(fd, req, b, True)
    return b

GETPARAM = iowr(0x43, 16); MAP = iowr(0x41, 16); CREATE_BLOB = iowr(0x4a, 56)
GEM_CLOSE = (1 << 30) | (8 << 16) | (ord('d') << 8) | 0x09
GETRES = iowr(0xA0, 64); GETCONN = iowr(0xA7, 80); GETENC = iowr(0xA6, 20)
CREATE_DUMB = iowr(0xB2, 32); MAP_DUMB = iowr(0xB3, 16); ADDFB = iowr(0xAE, 28)
SETCRTC = iowr(0xA2, 104); DIRTYFB = iowr(0xB1, 24)
H2FD = iowr(0x2d, 12); FD2H = iowr(0x2e, 12)

def param(fd, p):
    v = ctypes.c_int(-1)
    try:
        ioctl(fd, GETPARAM, struct.pack('<QQ', p, ctypes.addressof(v)))
    except OSError as e:
        return -e.errno
    return v.value

# Our device: the render node with host-visible blobs.
ours = None
for path in sorted(glob.glob('/dev/dri/renderD*')):
    fd = os.open(path, os.O_RDWR)
    if param(fd, 4) == 1 and ours is None:
        ours = (path, fd, param(fd, 9))
    else:
        os.close(fd)
rpath, rfd, align = ours
print('BT ours', rpath, 'align', align)

# The framework's GPU: the card with a connected output.
card = None
for path in sorted(glob.glob('/dev/dri/card*')):
    fd = os.open(path, os.O_RDWR)
    crtcs = (ctypes.c_uint32 * 8)(); conns = (ctypes.c_uint32 * 8)(); encs = (ctypes.c_uint32 * 8)()
    try:
        r = ioctl(fd, GETRES, struct.pack('<QQQQ IIII IIII', 0, ctypes.addressof(crtcs), ctypes.addressof(conns),
                                         ctypes.addressof(encs), 0, 8, 8, 8, 0, 0, 0, 0))
    except OSError as e:
        print('BT', path, 'GETRES', e); os.close(fd); continue
    ncrtc, nconn = struct.unpack_from('<II', r, 36)
    found = None
    for i in range(min(nconn, 8)):
        # First call probes and counts, second copies the modes.
        c = ioctl(fd, GETCONN, struct.pack('<QQQQ' + 'I' * 12, 0, 0, 0, 0, 0, 0, 0, 0, conns[i], 0, 0, 0, 0, 0, 0, 0))
        n = struct.unpack_from('<I', c, 32)[0]
        modes = (ctypes.c_uint8 * (68 * max(n, 1)))()
        c = ioctl(fd, GETCONN, struct.pack('<QQQQ' + 'I' * 12, 0, ctypes.addressof(modes), 0, 0, n, 0, 0, 0, conns[i], 0, 0, 0, 0, 0, 0, 0))
        count_modes, _, _, enc_id, conn_id, _, _, connection = struct.unpack_from('<' + 'I' * 8, c, 32)
        print('BT connector', conns[i], 'connection', connection, 'modes', n, count_modes, 'first', bytes(modes[0:16]).hex())
        if connection == 1 and count_modes > 0:
            mode = bytes(modes[0:68])
            crtc = crtcs[0]
            if enc_id:
                e = ioctl(fd, GETENC, struct.pack('<IIIII', enc_id, 0, 0, 0, 0))
                crtc = struct.unpack_from('<I', e, 8)[0] or crtcs[0]
            found = (conn_id, crtc, mode)
            break
    print('BT', path, 'crtcs', ncrtc, 'connectors', nconn, 'connected' if found else 'no output')
    if found and card is None:
        card = (path, fd, found)
    else:
        os.close(fd)
cpath, cfd, (conn_id, crtc_id, mode) = card
w, h = struct.unpack_from('<H', mode, 4)[0], struct.unpack_from('<H', mode, 14)[0]
print('BT display', cpath, '%dx%d' % (w, h), 'mode', mode[36:68].split(b'\0')[0])

# Scanout buffer on the framework's GPU.
d = ioctl(cfd, CREATE_DUMB, struct.pack('<IIIIIIQ', h, w, 32, 0, 0, 0, 0))
dhandle, pitch, dsize = struct.unpack_from('<IIQ', d, 16)
off = struct.unpack_from('<Q', ioctl(cfd, MAP_DUMB, struct.pack('<IIQ', dhandle, 0, 0)), 8)[0]
dumb = mmap.mmap(cfd, dsize, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=off)
fb = struct.unpack_from('<I', ioctl(cfd, ADDFB, struct.pack('<IIIIIII', 0, w, h, pitch, 32, 24, dhandle)), 0)[0]
cid = (ctypes.c_uint32 * 1)(conn_id)
ioctl(cfd, SETCRTC, struct.pack('<QIIIIIII', ctypes.addressof(cid), 1, crtc_id, fb, 0, 0, 0, 1) + mode)
print('BT scanout set: fb', fb, 'pitch', pitch, 'size', dsize)
frame = pitch * h

# A host blob on our device standing in for a rendered frame.
bsize = (frame + align - 1) // align * align
b = ioctl(rfd, CREATE_BLOB, struct.pack('<IIIIQIIQQII', 2, 1, 0, 0, bsize, 0, 0, 0, 1, 0, 0))
bo = struct.unpack_from('<I', b, 8)[0]
boff = struct.unpack_from('<Q', ioctl(rfd, MAP, struct.pack('<QII', 0, bo, 0)), 0)[0]
blob = mmap.mmap(rfd, bsize, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=boff)
stripe = bytes([0x40, 0x80, 0xff, 0]) * (pitch // 4)
blob[:frame] = stripe * h
anon = mmap.mmap(-1, frame); anon[:] = stripe * h
bmv, dmv, amv = memoryview(blob), memoryview(dumb), memoryview(anon)

clip = struct.pack('<HHHH', 0, 0, w, h)
cbuf = ctypes.create_string_buffer(clip)
def dirty():
    ioctl(cfd, DIRTYFB, struct.pack('<IIIIQ', fb, 0, 0, 1, ctypes.addressof(cbuf)))

def timed(label, fn, n=60):
    fn()  # warm up
    ts = []
    for _ in range(n):
        t = time.perf_counter(); fn(); ts.append(time.perf_counter() - t)
    ts.sort()
    print('BT %-34s median %6.2f ms  p90 %6.2f ms  min %6.2f ms' % (label, ts[n // 2] * 1e3, ts[n * 9 // 10] * 1e3, ts[0] * 1e3))
    return ts[n // 2]

print('BT frame bytes', frame)
c1 = timed('copy host blob -> scanout buffer', lambda: dmv.__setitem__(slice(0, frame), bmv[:frame]))
c2 = timed('copy guest RAM -> scanout buffer', lambda: dmv.__setitem__(slice(0, frame), amv[:frame]))
f1 = timed('DIRTYFB full frame (host transfer)', dirty)
def both():
    dmv[:frame] = bmv[:frame]
    dirty()
small = ctypes.create_string_buffer(struct.pack('<HHHH', 0, 0, 64, 64))
timed('DIRTYFB 64x64 clip', lambda: ioctl(cfd, DIRTYFB, struct.pack('<IIIIQ', fb, 0, 0, 1, ctypes.addressof(small))))
# Cold copies: rotate through 8 frames (74 MB) in a second, larger blob.
cb = ioctl(rfd, CREATE_BLOB, struct.pack('<IIIIQIIQQII', 2, 1, 0, 0, 8 * bsize, 0, 0, 0, 2, 0, 0))
cbo = struct.unpack_from('<I', cb, 8)[0]
coff = struct.unpack_from('<Q', ioctl(rfd, MAP, struct.pack('<QII', 0, cbo, 0)), 0)[0]
cold = mmap.mmap(rfd, 8 * bsize, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=coff)
for i in range(8): cold[i * bsize:i * bsize + frame] = stripe * h
cmv = memoryview(cold); k = [0]
def cold_copy():
    i = k[0] % 8; k[0] += 1
    dmv[:frame] = cmv[i * bsize:i * bsize + frame]
timed('copy host blob -> scanout, 8 frames', cold_copy, 64)
t = time.perf_counter(); n = 120
for _ in range(n): both()
fps = n / (time.perf_counter() - t)
print('BT copy + DIRTYFB loop: %.1f frames/s (%.2f ms/frame)' % (fps, 1000 / fps))

# Zero copy would need the framework's GPU to import our blob.
try:
    fdp = struct.unpack_from('<i', ioctl(rfd, H2FD, struct.pack('<IIi', bo, 0x80002, -1)), 8)[0]
    print('BT exported blob as dma-buf fd', fdp)
    try:
        hnd = struct.unpack_from('<I', ioctl(cfd, FD2H, struct.pack('<IIi', 0, 0, fdp)), 0)[0]
        print('BT framework GPU imported it: handle', hnd)
    except OSError as e:
        print('BT framework GPU import failed:', e)
except OSError as e:
    print('BT export failed:', e)
print('BT DONE')
