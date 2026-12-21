#!/usr/bin/env python3
"""Stage 5 guest test (Documentation/GPU.md): OpenGL ES through Zink.

Renders offscreen (EGL surfaceless, no window system) with whatever Mesa
driver the environment selects, so the same script measures Zink on Venus
(`MESA_LOADER_DRIVER_OVERRIDE=zink`) and llvmpipe (`LIBGL_ALWAYS_SOFTWARE=1`).
Uses only the system libEGL and libGLESv2 through ctypes:

1. prints the renderer and version strings;
2. draws a gradient into a 1920x1080 framebuffer and checks pixels read back;
3. times a fragment-heavy shader and a blended fill-rate test, and the
   readback of one full frame.

Uses OpenGL ES 3 when the driver offers it, else ES 2.0 (Zink on KosmicKrisp
has no transform feedback, which caps it at ES 2.0). GL_ES=2 forces ES 2.0, so
another driver can run the identical workload for comparison.

Prints lines starting with "GL " and a tag given as the first argument.
Every number is measured here.
"""
import ctypes as C
import os
import sys
import time

TAG = sys.argv[1] if len(sys.argv) > 1 else "gl"
W, H = 1920, 1080

egl = C.CDLL("libEGL.so.1")
gl = C.CDLL("libGLESv2.so.2")
egl.eglGetProcAddress.restype = C.c_void_p
egl.eglGetProcAddress.argtypes = [C.c_char_p]
get_platform_display = C.CFUNCTYPE(C.c_void_p, C.c_uint, C.c_void_p, C.c_void_p)(
    egl.eglGetProcAddress(b"eglGetPlatformDisplayEXT"))
egl.eglInitialize.argtypes = [C.c_void_p, C.POINTER(C.c_int), C.POINTER(C.c_int)]
egl.eglCreateContext.restype = C.c_void_p
egl.eglCreateContext.argtypes = [C.c_void_p, C.c_void_p, C.c_void_p, C.POINTER(C.c_int)]
egl.eglMakeCurrent.argtypes = [C.c_void_p, C.c_void_p, C.c_void_p, C.c_void_p]
egl.eglQueryString.restype = C.c_char_p
egl.eglQueryString.argtypes = [C.c_void_p, C.c_int]
gl.glGetString.restype = C.c_char_p
gl.glReadPixels.argtypes = [C.c_int, C.c_int, C.c_int, C.c_int, C.c_uint, C.c_uint, C.c_void_p]
gl.glUniform1f.argtypes = [C.c_int, C.c_float]
gl.glClearColor.argtypes = [C.c_float] * 4
gl.glBufferData.argtypes = [C.c_uint, C.c_ssize_t, C.c_void_p, C.c_uint]
gl.glVertexAttribPointer.argtypes = [C.c_uint, C.c_int, C.c_uint, C.c_ubyte, C.c_int, C.c_void_p]
gl.glTexImage2D.argtypes = [C.c_uint, C.c_int, C.c_int, C.c_int, C.c_int, C.c_int, C.c_uint, C.c_uint, C.c_void_p]


def out(text):
    print(f"GL {TAG} {text}", flush=True)


def fail(text):
    out(f"FAIL {text}")
    sys.exit(1)


EGL_PLATFORM_SURFACELESS_MESA = 0x31DD
display = get_platform_display(EGL_PLATFORM_SURFACELESS_MESA, None, None)
major, minor = C.c_int(), C.c_int()
if not display or not egl.eglInitialize(display, C.byref(major), C.byref(minor)):
    fail(f"eglInitialize: 0x{egl.eglGetError():x}")
out(f"EGL {major.value}.{minor.value} vendor {egl.eglQueryString(display, 0x3053).decode()}")
egl.eglBindAPI(0x30A0)  # EGL_OPENGL_ES_API


def make_context(version):
    attributes = (C.c_int * 3)(0x3098, version, 0x3038)  # EGL_CONTEXT_MAJOR_VERSION, EGL_NONE
    handle = egl.eglCreateContext(display, None, None, attributes)  # EGL_KHR_no_config_context
    return handle if handle and egl.eglMakeCurrent(display, None, None, handle) else None


ES = int(os.environ.get("GL_ES", "3"))
context = make_context(ES)
if not context and ES == 3:
    out(f"no OpenGL ES 3 context (0x{egl.eglGetError():x}); using OpenGL ES 2.0")
    ES = 2
    context = make_context(ES)
if not context:
    fail(f"OpenGL ES {ES} context: 0x{egl.eglGetError():x}")
out(f"renderer {gl.glGetString(0x1F01).decode()}")
out(f"version {gl.glGetString(0x1F02).decode()}")

GL_FRAMEBUFFER, GL_TEXTURE_2D = 0x8D40, 0x0DE1
framebuffer, texture = C.c_uint(), C.c_uint()
gl.glGenTextures(1, C.byref(texture))
gl.glBindTexture(GL_TEXTURE_2D, texture)
gl.glTexImage2D(GL_TEXTURE_2D, 0, 0x1908, W, H, 0, 0x1908, 0x1401, None)  # RGBA, UNSIGNED_BYTE
gl.glTexParameteri(GL_TEXTURE_2D, 0x2801, 0x2600)  # MIN_FILTER NEAREST (no mipmaps)
gl.glGenFramebuffers(1, C.byref(framebuffer))
gl.glBindFramebuffer(GL_FRAMEBUFFER, framebuffer)
gl.glFramebufferTexture2D(GL_FRAMEBUFFER, 0x8CE0, GL_TEXTURE_2D, texture, 0)  # COLOR_ATTACHMENT0
if gl.glCheckFramebufferStatus(GL_FRAMEBUFFER) != 0x8CD5:
    fail("framebuffer incomplete")
gl.glViewport(0, 0, W, H)

# One triangle covering the viewport, from a vertex buffer (ES 2.0 has no gl_VertexID).
VERTEX = b"""attribute vec2 pos;
void main() { gl_Position = vec4(pos, 0.0, 1.0); }
"""
GRADIENT = b"""precision highp float;
void main() { gl_FragColor = vec4(gl_FragCoord.x / 1920.0, gl_FragCoord.y / 1080.0, 0.25, 1.0); }
"""
HEAVY = b"""precision highp float;
uniform float t;
void main() {
    vec2 p = gl_FragCoord.xy / vec2(1920.0, 1080.0);
    float v = 0.0;
    for (int i = 0; i < 64; i++) { v += sin(p.x * float(i) + t) * cos(p.y * float(i) - t); }
    gl_FragColor = vec4(fract(v), fract(v * 0.5), fract(v * 0.25), 1.0);
}
"""
FLAT = b"""precision mediump float;
void main() { gl_FragColor = vec4(0.8, 0.4, 0.2, 0.1); }
"""
# GLSL ES 1.00 runs on both ES 2.0 and ES 3 contexts, so both measure the same shaders.
out(f"shaders: GLSL ES 1.00 on OpenGL ES {ES}")

vertices = (C.c_float * 6)(-1.0, -1.0, 3.0, -1.0, -1.0, 3.0)
vbo = C.c_uint()
gl.glGenBuffers(1, C.byref(vbo))
gl.glBindBuffer(0x8892, vbo)  # ARRAY_BUFFER
gl.glBufferData(0x8892, C.c_ssize_t(C.sizeof(vertices)), vertices, 0x88E4)  # STATIC_DRAW
gl.glEnableVertexAttribArray(0)
gl.glVertexAttribPointer(0, 2, 0x1406, 0, 0, None)  # FLOAT


def program(fragment):
    handle = gl.glCreateProgram()
    for kind, source in ((0x8B31, VERTEX), (0x8B30, fragment)):
        shader = gl.glCreateShader(kind)
        text = C.c_char_p(source)
        gl.glShaderSource(shader, 1, C.byref(text), None)
        gl.glCompileShader(shader)
        ok = C.c_int()
        gl.glGetShaderiv(shader, 0x8B81, C.byref(ok))
        if not ok.value:
            log = C.create_string_buffer(2048)
            gl.glGetShaderInfoLog(shader, 2048, None, log)
            fail(f"shader: {log.value.decode()}")
        gl.glAttachShader(handle, shader)
    gl.glBindAttribLocation(handle, 0, b"pos")
    gl.glLinkProgram(handle)
    ok = C.c_int()
    gl.glGetProgramiv(handle, 0x8B82, C.byref(ok))
    if not ok.value:
        fail("link failed")
    return handle


def full_screen():
    gl.glDrawArrays(0x0004, 0, 3)  # GL_TRIANGLES, one triangle covering the viewport


pixels = (C.c_ubyte * (W * H * 4))()


def read_frame():
    gl.glReadPixels(0, 0, W, H, 0x1908, 0x1401, pixels)  # GL_RGBA, GL_UNSIGNED_BYTE


# 1. Correctness.
gradient = program(GRADIENT)
gl.glUseProgram(gradient)
full_screen()
read_frame()
worst = 0
for x, y in ((0, 0), (W - 1, 0), (0, H - 1), (W - 1, H - 1), (960, 540), (123, 987), (1700, 300)):
    i = (y * W + x) * 4
    expected = (round((x + 0.5) / W * 255), round((y + 0.5) / H * 255), round(0.25 * 255), 255)
    worst = max(worst, max(abs(a - b) for a, b in zip(pixels[i:i + 4], expected)))
out(f"gradient readback: {'correct' if worst <= 2 else 'WRONG'} (largest difference {worst}/255 over 7 pixels)")


def timed(label, frames, draw):
    draw(0)
    gl.glFinish()
    t0 = time.perf_counter()
    for frame in range(frames):
        draw(frame)
    gl.glFinish()
    elapsed = time.perf_counter() - t0
    out(f"{label}: {frames} frames in {elapsed * 1000:.0f} ms = {frames / elapsed:.1f} frames/s "
        f"({elapsed / frames * 1000:.2f} ms/frame)")


# 2. Fragment-heavy shader, 64 sin/cos pairs per pixel at 1920x1080.
heavy = program(HEAVY)
gl.glUseProgram(heavy)
location = gl.glGetUniformLocation(heavy, b"t")


def draw_heavy(frame):
    gl.glUniform1f(location, frame * 0.01)
    full_screen()


timed("heavy shader 1920x1080", 60, draw_heavy)


def heavy_expected(x, y, t):
    """The heavy shader's colour for pixel (x, y), computed on the CPU."""
    import math
    px, py = (x + 0.5) / 1920.0, (y + 0.5) / 1080.0
    v = sum(math.sin(px * i + t) * math.cos(py * i - t) for i in range(64))
    f = lambda a: a - math.floor(a)
    return tuple(round(c * 255) for c in (f(v), f(v * 0.5), f(v * 0.25))) + (255,)


def check(label, expected_at, points, tolerance=3):
    """Compare read-back pixels with CPU values. A colour channel near a wrap of
    fract() can legitimately differ by almost 255, so count channels off by
    more than the tolerance instead of trusting a single maximum."""
    read_frame()
    off = 0
    for x, y in points:
        i = (y * W + x) * 4
        off += sum(1 for a, b in zip(pixels[i:i + 4], expected_at(x, y)) if b is not None and abs(a - b) > tolerance)
    out(f"{label}: {'matches the CPU' if off <= 1 else 'DOES NOT MATCH the CPU'} "
        f"({off} of {len(points) * 4} channels off by more than {tolerance}/255)")


# GLSL lets sin/cos lose precision for large arguments (up to about 63 rad
# here), so the CPU comparison uses pixels near the origin, where they stay
# under about 2 rad.
POINTS = [(0, 0), (10, 5), (31, 17), (3, 40), (47, 2), (20, 30), (44, 44), (7, 23)]
check("heavy shader, last frame", lambda x, y: heavy_expected(x, y, 59 * 0.01), POINTS)

# Each frame read back before the next starts, so no frame can still be in flight.
synced = []
for frame in range(20):
    t0 = time.perf_counter()
    draw_heavy(frame)
    read_frame()
    synced.append(time.perf_counter() - t0)
synced.sort()
out(f"heavy shader 1920x1080, each frame read back: median {synced[10] * 1000:.2f} ms/frame "
    f"(includes one glReadPixels)")
check("heavy shader, synced run", lambda x, y: heavy_expected(x, y, 19 * 0.01), POINTS)

# 3. Fill rate: 20 blended full-screen layers per frame.
flat = program(FLAT)
gl.glUseProgram(flat)
gl.glEnable(0x0BE2)  # GL_BLEND
gl.glBlendFunc(0x0302, 0x0303)  # SRC_ALPHA, ONE_MINUS_SRC_ALPHA


def draw_layers(_):
    for _ in range(20):
        full_screen()


timed("20 blended layers 1920x1080", 30, draw_layers)

# One frame of 20 layers over black, against the same blend done in 8-bit steps.
gl.glClearColor(0.0, 0.0, 0.0, 1.0)
gl.glClear(0x4000)  # COLOR_BUFFER_BIT
draw_layers(0)
# Blending may round to 8 bits after each layer or keep more, so compare with the
# exact sum and allow the drift 20 rounded steps can add up to.
keep = 0.9 ** 20
value = tuple(round(c * 0.1 * (1 - keep) / 0.1 * 255) for c in (0.8, 0.4, 0.2))
alpha = round((0.1 * 0.1 * (1 - keep) / 0.1 + keep) * 255)  # alpha blends too, from 1.0
check("20 blended layers over black", lambda x, y: value + (alpha,), POINTS, tolerance=6)
gl.glDisable(0x0BE2)

# 4. Readback of a full frame (what a CPU copy to another GPU costs).
gl.glUseProgram(gradient)
full_screen()
gl.glFinish()
times = []
for _ in range(10):
    t0 = time.perf_counter()
    read_frame()
    times.append(time.perf_counter() - t0)
times.sort()
out(f"glReadPixels 1920x1080 RGBA: median {times[5] * 1000:.2f} ms")
out("DONE")
