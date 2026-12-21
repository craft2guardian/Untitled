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

Prints lines starting with "GL " and a tag given as the first argument.
Every number is measured here.
"""
import ctypes as C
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
attributes = (C.c_int * 3)(0x3098, 3, 0x3038)  # EGL_CONTEXT_MAJOR_VERSION 3, EGL_NONE
context = egl.eglCreateContext(display, None, None, attributes)  # EGL_KHR_no_config_context
if not context or not egl.eglMakeCurrent(display, None, None, context):
    error = egl.eglGetError()
    # Say what the driver does offer before giving up.
    for api, name, version in ((0x30A0, "OpenGL ES", 2), (0x30A2, "OpenGL", 1)):
        egl.eglBindAPI(api)
        attributes = (C.c_int * 3)(0x3098, version, 0x3038)
        other = egl.eglCreateContext(display, None, None, attributes)
        if other and egl.eglMakeCurrent(display, None, None, other):
            out(f"{name} {version} context works: renderer {gl.glGetString(0x1F01).decode()}, "
                f"version {gl.glGetString(0x1F02).decode()}, "
                f"GLSL {(gl.glGetString(0x8B8C) or b'?').decode()}")
            egl.eglMakeCurrent(display, None, None, None)
        else:
            out(f"{name} {version} context: 0x{egl.eglGetError():x}")
    fail(f"OpenGL ES 3 context: 0x{error:x}")
out(f"renderer {gl.glGetString(0x1F01).decode()}")
out(f"version {gl.glGetString(0x1F02).decode()}")

GL_FRAMEBUFFER, GL_RENDERBUFFER, GL_RGBA8 = 0x8D40, 0x8D41, 0x8058
framebuffer, renderbuffer = C.c_uint(), C.c_uint()
gl.glGenFramebuffers(1, C.byref(framebuffer))
gl.glBindFramebuffer(GL_FRAMEBUFFER, framebuffer)
gl.glGenRenderbuffers(1, C.byref(renderbuffer))
gl.glBindRenderbuffer(GL_RENDERBUFFER, renderbuffer)
gl.glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, W, H)
gl.glFramebufferRenderbuffer(GL_FRAMEBUFFER, 0x8CE0, GL_RENDERBUFFER, renderbuffer)  # COLOR_ATTACHMENT0
if gl.glCheckFramebufferStatus(GL_FRAMEBUFFER) != 0x8CD5:
    fail("framebuffer incomplete")
gl.glViewport(0, 0, W, H)

VERTEX = b"""#version 300 es
void main() {
    vec2 p = vec2(float((gl_VertexID & 1) << 2), float((gl_VertexID & 2) << 1)) - 1.0;
    gl_Position = vec4(p, 0.0, 1.0);
}
"""
GRADIENT = b"""#version 300 es
precision highp float;
out vec4 color;
void main() { color = vec4(gl_FragCoord.x / 1920.0, gl_FragCoord.y / 1080.0, 0.25, 1.0); }
"""
HEAVY = b"""#version 300 es
precision highp float;
uniform float t;
out vec4 color;
void main() {
    vec2 p = gl_FragCoord.xy / vec2(1920.0, 1080.0);
    float v = 0.0;
    for (int i = 0; i < 64; i++) { v += sin(p.x * float(i) + t) * cos(p.y * float(i) - t); }
    color = vec4(fract(v), fract(v * 0.5), fract(v * 0.25), 1.0);
}
"""
FLAT = b"""#version 300 es
precision mediump float;
out vec4 color;
void main() { color = vec4(0.02, 0.01, 0.005, 0.1); }
"""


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

# 3. Fill rate: 20 blended full-screen layers per frame.
flat = program(FLAT)
gl.glUseProgram(flat)
gl.glEnable(0x0BE2)  # GL_BLEND
gl.glBlendFunc(0x0302, 0x0303)  # SRC_ALPHA, ONE_MINUS_SRC_ALPHA


def draw_layers(_):
    for _ in range(20):
        full_screen()


timed("20 blended layers 1920x1080", 30, draw_layers)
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
