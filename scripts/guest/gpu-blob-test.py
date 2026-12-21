# Stage 3a guest test (Documentation/GPU.md). Run as root in a guest booted with
# hvctl boot-iso --probe-virtio gpu-blob. Maps host blobs on our render node and
# checks data both ways; the host report logs a matching checksum.
import ctypes, fcntl, glob, mmap, os, struct, time

def iowr(nr, size):
    return (3 << 30) | (size << 16) | (ord('d') << 8) | nr

GETPARAM = iowr(0x43, 16)
MAP = iowr(0x41, 16)
CREATE_BLOB = iowr(0x4a, 56)
GEM_CLOSE = (1 << 30) | (8 << 16) | (ord('d') << 8) | 0x09

def param(fd, p):
    v = ctypes.c_int(-1)
    buf = bytearray(struct.pack('<QQ', p, ctypes.addressof(v)))
    try:
        fcntl.ioctl(fd, GETPARAM, buf, True)
    except OSError as e:
        return 'E%d' % e.errno
    return v.value

def fnv(b):
    h = 0xcbf29ce484222325
    for x in b:
        h = ((h ^ x) * 0x100000001b3) & 0xffffffffffffffff
    return h

def create(fd, size, blob_id):
    buf = bytearray(struct.pack('<IIIIQIIQQII', 2, 1, 0, 0, size, 0, 0, 0, blob_id, 0, 0))
    fcntl.ioctl(fd, CREATE_BLOB, buf, True)
    _, _, bo, res = struct.unpack_from('<IIII', buf)
    return bo, res

def mapping(fd, bo, size):
    buf = bytearray(struct.pack('<QII', 0, bo, 0))
    fcntl.ioctl(fd, MAP, buf, True)
    off = struct.unpack_from('<Q', buf)[0]
    return mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=off)

def close(fd, bo):
    fcntl.ioctl(fd, GEM_CLOSE, bytearray(struct.pack('<II', bo, 0)))

node = None
for path in sorted(glob.glob('/dev/dri/renderD*')):
    fd = os.open(path, os.O_RDWR)
    ps = {n: param(fd, i) for i, n in [(1, '3d'), (3, 'blob'), (4, 'hostvis'), (6, 'ctxinit'), (9, 'align')]}
    print('BT', path, ps)
    if ps['blob'] == 1 and ps['hostvis'] == 1 and node is None:
        node = (path, fd, ps['align'] if isinstance(ps['align'], int) and ps['align'] > 0 else 16384)
    else:
        os.close(fd)

path, fd, align = node
print('BT using', path, 'align', align)
size = 4 * align
bo, res = create(fd, size, 1)
m = mapping(fd, bo, size)
head = m[:16]
print('BT host->guest res', res, 'head', head.hex(), 'stamp ok', head[:6] == b'HVHOST' and struct.unpack_from('<I', head, 8)[0] == res)
pattern = bytes((i * 7 + 3) & 0xff for i in range(size))
m[:] = pattern
print('BT guest wrote res', res, 'head', pattern[:16].hex(), 'fnv1a64 %016x' % fnv(pattern))
m.close()
close(fd, bo)

bo2, res2 = create(fd, size, 2)
bo3, res3 = create(fd, size, 3)
m2, m3 = mapping(fd, bo2, size), mapping(fd, bo3, size)
print('BT two blobs', res2, m2[:6], res3, m3[:6])
m2.close(); m3.close(); close(fd, bo2); close(fd, bo3)

big = 64 << 20
def bench(mm, label):
    data = b'\xab' * big
    t = time.perf_counter()
    for _ in range(5):
        mm[:] = data
    w = 5 * big / (time.perf_counter() - t) / 1e9
    t = time.perf_counter()
    for _ in range(5):
        x = mm[:]
    r = 5 * big / (time.perf_counter() - t) / 1e9
    print('BT %s write %.2f GB/s read %.2f GB/s' % (label, w, r))

t = time.perf_counter()
bo4, res4 = create(fd, big, 4)
m4 = mapping(fd, bo4, big)
print('BT create+map 64 MiB: %.1f ms' % ((time.perf_counter() - t) * 1000))
bench(m4, 'host blob 64MiB')
m4.close(); close(fd, bo4)
anon = mmap.mmap(-1, big)
bench(anon, 'guest anon 64MiB')
print('BT DONE')
