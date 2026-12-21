#!/usr/bin/env python3
"""Stage 5: the buffer path a Wayland compositor needs, on Zink over Venus.

Does what KWin's swapchain and its clients do, one step at a time, and
prints "ZG ok" or "ZG FAIL" for each:

  1. EGL on GBM for a render node, OpenGL ES 2.0 context
  2. the dma-buf formats EGL offers (eglQueryDmaBufFormatsEXT)
  3. gbm_bo_create, 256x256 XRGB8888, for rendering; export it as a dma-buf
  4. import the dma-buf as an EGLImage, attach it to a framebuffer
  5. clear it to a colour; read it back with glReadPixels
  6. mmap the dma-buf and compare the bytes with the colour
  7. in a forked child process (its own GBM, EGL and Venus context):
     import the same dma-buf and read the colour back

Use: MESA_LOADER_DRIVER_OVERRIDE=zink VK_DRIVER_FILES=.../virtio_icd.aarch64.json \
         python3 zink-gbm-test.py [/dev/dri/renderD129]
"""
import ctypes as C
import mmap
import os
import sys

NODE = sys.argv[1] if len(sys.argv) > 1 else "/dev/dri/renderD129"
W = H = 256
FOURCC_XRGB8888 = 0x34325258
GBM_BO_USE_RENDERING = 1 << 2
COLOUR = (0.25, 0.5, 0.75, 1.0)
EXPECTED_RGBA = tuple(round(c * 255) for c in COLOUR)

EGL_NONE = 0x3038
EGL_PLATFORM_GBM_KHR = 0x31D7
EGL_OPENGL_ES_API = 0x30A0
EGL_CONTEXT_CLIENT_VERSION = 0x3098
EGL_LINUX_DMA_BUF_EXT = 0x3270
EGL_WIDTH, EGL_HEIGHT = 0x3057, 0x3056
EGL_LINUX_DRM_FOURCC_EXT = 0x3271
EGL_DMA_BUF_PLANE0_FD_EXT = 0x3272
EGL_DMA_BUF_PLANE0_OFFSET_EXT = 0x3273
EGL_DMA_BUF_PLANE0_PITCH_EXT = 0x3274
EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT = 0x3443
EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT = 0x3444
EGL_VENDOR, EGL_VERSION, EGL_EXTENSIONS = 0x3053, 0x3054, 0x3055
DRM_FORMAT_MOD_INVALID = (1 << 56) - 1

GL_TEXTURE_2D = 0x0DE1
GL_FRAMEBUFFER = 0x8D40
GL_COLOR_ATTACHMENT0 = 0x8CE0
GL_FRAMEBUFFER_COMPLETE = 0x8CD5
GL_COLOR_BUFFER_BIT = 0x4000
GL_RGBA = 0x1908
GL_UNSIGNED_BYTE = 0x1401
GL_RENDERER, GL_VERSION = 0x1F01, 0x1F02

failures = 0


def report(ok, what):
    global failures
    failures += 0 if ok else 1
    print(f"ZG {'ok  ' if ok else 'FAIL'} {what}", flush=True)
    return ok


gbm = C.CDLL("libgbm.so.1")
egl = C.CDLL("libEGL.so.1")
gl = C.CDLL("libGLESv2.so.2")
gbm.gbm_create_device.restype = C.c_void_p
gbm.gbm_create_device.argtypes = [C.c_int]
gbm.gbm_bo_create.restype = C.c_void_p
gbm.gbm_bo_create.argtypes = [C.c_void_p, C.c_uint32, C.c_uint32, C.c_uint32, C.c_uint32]
gbm.gbm_bo_get_fd.argtypes = [C.c_void_p]
gbm.gbm_bo_get_stride.restype = C.c_uint32
gbm.gbm_bo_get_stride.argtypes = [C.c_void_p]
gbm.gbm_bo_get_offset.restype = C.c_uint32
gbm.gbm_bo_get_offset.argtypes = [C.c_void_p, C.c_int]
gbm.gbm_bo_get_modifier.restype = C.c_uint64
gbm.gbm_bo_get_modifier.argtypes = [C.c_void_p]
egl.eglGetProcAddress.restype = C.c_void_p
egl.eglGetProcAddress.argtypes = [C.c_char_p]
egl.eglInitialize.argtypes = [C.c_void_p, C.c_void_p, C.c_void_p]
egl.eglQueryString.restype = C.c_char_p
egl.eglQueryString.argtypes = [C.c_void_p, C.c_int]
egl.eglCreateContext.restype = C.c_void_p
egl.eglCreateContext.argtypes = [C.c_void_p, C.c_void_p, C.c_void_p, C.c_void_p]
egl.eglMakeCurrent.argtypes = [C.c_void_p, C.c_void_p, C.c_void_p, C.c_void_p]
egl.eglGetError.restype = C.c_int
gl.glGetString.restype = C.c_char_p
gl.glCheckFramebufferStatus.restype = C.c_uint
gl.glGetError.restype = C.c_uint
gl.glClearColor.argtypes = [C.c_float] * 4


def proc(name, restype, *argtypes):
    addr = egl.eglGetProcAddress(name.encode())
    return C.CFUNCTYPE(restype, *argtypes)(addr) if addr else None


def egl_error():
    return f"EGL error 0x{egl.eglGetError():04x}"


def setup(label):
    """GBM device, EGL display and a current ES 2.0 context on NODE."""
    fd = os.open(NODE, os.O_RDWR)
    dev = gbm.gbm_create_device(fd)
    if not report(bool(dev), f"{label}: gbm_create_device({NODE})"):
        return None
    get_display = proc("eglGetPlatformDisplayEXT", C.c_void_p, C.c_int, C.c_void_p, C.c_void_p)
    dpy = get_display(EGL_PLATFORM_GBM_KHR, dev, None)
    major, minor = C.c_int(), C.c_int()
    if not report(bool(dpy) and egl.eglInitialize(dpy, C.byref(major), C.byref(minor)),
                  f"{label}: eglInitialize on GBM ({egl_error()})"):
        return None
    egl.eglBindAPI(EGL_OPENGL_ES_API)
    attrs = (C.c_int * 3)(EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE)
    ctx = egl.eglCreateContext(dpy, None, None, attrs)
    if not report(bool(ctx) and egl.eglMakeCurrent(dpy, None, None, ctx),
                  f"{label}: OpenGL ES 2.0 context, surfaceless ({egl_error()})"):
        return None
    print(f"   {label}: GL_RENDERER {gl.glGetString(GL_RENDERER).decode()}; "
          f"GL_VERSION {gl.glGetString(GL_VERSION).decode()}", flush=True)
    return dev, dpy


def import_and_attach(dpy, label, dmabuf_fd, stride, offset, modifier):
    """dma-buf -> EGLImage -> texture -> framebuffer. Returns True if complete."""
    create_image = proc("eglCreateImageKHR", C.c_void_p, C.c_void_p, C.c_void_p, C.c_int,
                        C.c_void_p, C.c_void_p)
    attrs = [EGL_WIDTH, W, EGL_HEIGHT, H, EGL_LINUX_DRM_FOURCC_EXT, FOURCC_XRGB8888,
             EGL_DMA_BUF_PLANE0_FD_EXT, dmabuf_fd, EGL_DMA_BUF_PLANE0_OFFSET_EXT, offset,
             EGL_DMA_BUF_PLANE0_PITCH_EXT, stride]
    if modifier != DRM_FORMAT_MOD_INVALID:
        attrs += [EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, modifier & 0xFFFFFFFF,
                  EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, modifier >> 32]
    attrs.append(EGL_NONE)
    image = create_image(dpy, None, EGL_LINUX_DMA_BUF_EXT, None, (C.c_int * len(attrs))(*attrs))
    if not report(bool(image), f"{label}: eglCreateImage from the dma-buf ({egl_error()})"):
        return False
    target = proc("glEGLImageTargetTexture2DOES", None, C.c_uint, C.c_void_p)
    tex, fbo = C.c_uint(), C.c_uint()
    gl.glGenTextures(1, C.byref(tex))
    gl.glBindTexture(GL_TEXTURE_2D, tex)
    target(GL_TEXTURE_2D, image)
    gl.glGenFramebuffers(1, C.byref(fbo))
    gl.glBindFramebuffer(GL_FRAMEBUFFER, fbo)
    gl.glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0)
    status = gl.glCheckFramebufferStatus(GL_FRAMEBUFFER)
    return report(status == GL_FRAMEBUFFER_COMPLETE,
                  f"{label}: framebuffer on the imported image (status 0x{status:04x}, "
                  f"GL error 0x{gl.glGetError():04x})")


def read_pixel(label):
    px = (C.c_ubyte * 16)()
    gl.glReadPixels(W // 2, H // 2, 2, 2, GL_RGBA, GL_UNSIGNED_BYTE, px)
    got = tuple(px[0:4])
    ok = all(abs(a - b) <= 1 for a, b in zip(got[:3], EXPECTED_RGBA[:3]))
    report(ok, f"{label}: glReadPixels {got[:3]}, expected {EXPECTED_RGBA[:3]}")


# 1-2
first = setup("parent")
if not first:
    sys.exit(1)
dev, dpy = first
exts = egl.eglQueryString(dpy, EGL_EXTENSIONS).decode().split()
report("EGL_EXT_image_dma_buf_import" in exts, "EGL_EXT_image_dma_buf_import")
print(f"   EGL_EXT_image_dma_buf_import_modifiers: {'EGL_EXT_image_dma_buf_import_modifiers' in exts}")
query_formats = proc("eglQueryDmaBufFormatsEXT", C.c_int, C.c_void_p, C.c_int, C.c_void_p,
                     C.POINTER(C.c_int))
if query_formats:
    n = C.c_int()
    query_formats(dpy, 0, None, C.byref(n))
    formats = (C.c_int * max(n.value, 1))()
    query_formats(dpy, n.value, formats, C.byref(n))
    names = [int(f).to_bytes(4, "little").decode("ascii", "replace") for f in formats[: n.value]]
    report(n.value > 0, f"eglQueryDmaBufFormatsEXT: {n.value} formats {' '.join(names)}")
    report(FOURCC_XRGB8888 in formats[: n.value], "XR24 (XRGB8888) offered")

# 3
bo = gbm.gbm_bo_create(dev, W, H, FOURCC_XRGB8888, GBM_BO_USE_RENDERING)
if not report(bool(bo), f"gbm_bo_create {W}x{H} XRGB8888, rendering"):
    sys.exit(1)
dmabuf = gbm.gbm_bo_get_fd(bo)
stride, offset, modifier = gbm.gbm_bo_get_stride(bo), gbm.gbm_bo_get_offset(bo, 0), gbm.gbm_bo_get_modifier(bo)
report(dmabuf >= 0, f"gbm_bo_get_fd: fd {dmabuf}, stride {stride}, offset {offset}, modifier 0x{modifier:x}")
if dmabuf < 0:
    sys.exit(1)

# 4-5
if import_and_attach(dpy, "parent", dmabuf, stride, offset, modifier):
    gl.glViewport(0, 0, W, H)
    gl.glClearColor(*COLOUR)
    gl.glClear(GL_COLOR_BUFFER_BIT)
    gl.glFinish()
    read_pixel("parent")

    # 6
    try:
        size = os.lseek(dmabuf, 0, os.SEEK_END)
        m = mmap.mmap(dmabuf, size, mmap.MAP_SHARED, mmap.PROT_READ)
        at = offset + (H // 2) * stride + (W // 2) * 4
        b, g, r = m[at], m[at + 1], m[at + 2]
        ok = all(abs(a - e) <= 1 for a, e in zip((r, g, b), EXPECTED_RGBA[:3]))
        report(ok, f"mmap of the dma-buf ({size} bytes): pixel {(r, g, b)} "
                   f"(linear layout assumed; modifier 0x{modifier:x})")
        m.close()
    except OSError as e:
        report(False, f"mmap of the dma-buf: {e}")

    # 7
    pid = os.fork()
    if pid == 0:
        failures = 0
        child = setup("child")
        if child and import_and_attach(child[1], "child", dmabuf, stride, offset, modifier):
            read_pixel("child")
        os._exit(1 if failures else 0)
    _, status = os.waitpid(pid, 0)
    report(os.WEXITSTATUS(status) == 0, "child process imported the buffer and read the colour")

print(f"ZG done: {failures} failed", flush=True)
sys.exit(1 if failures else 0)
