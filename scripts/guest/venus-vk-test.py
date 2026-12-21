#!/usr/bin/env python3
"""Stage 4c guest test (Documentation/GPU.md): Vulkan through Venus.

Run inside the guest booted with `--probe-virtio gpu-venus`. Uses only the
system Vulkan loader through ctypes (no Python packages needed):

1. lists every Vulkan device the loader finds;
2. on the Venus device (virtio-gpu, Mesa's "virtio" driver), creates a
   device, a 64 MiB host-visible buffer, and has the GPU fill it with
   vkCmdFillBuffer; then reads it back in the guest to check every word;
3. times empty submit + fence wait round trips, GPU fills, and guest CPU
   writes/reads to mapped memory.

Prints lines starting with "VK ". Every number is measured here.
"""
import ctypes as C
import os
import sys
import time

os.environ.setdefault("VN_DEBUG", "init")
os.environ.setdefault("VK_LOADER_DEBUG", "error,warn")

vk = C.CDLL("libvulkan.so.1")

u32, u64, ptr = C.c_uint32, C.c_uint64, C.c_void_p


class InstanceCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("pApplicationInfo", ptr),
                ("enabledLayerCount", u32), ("ppEnabledLayerNames", ptr),
                ("enabledExtensionCount", u32), ("ppEnabledExtensionNames", ptr)]


class PhysicalDeviceProperties(C.Structure):
    _fields_ = [("apiVersion", u32), ("driverVersion", u32), ("vendorID", u32), ("deviceID", u32),
                ("deviceType", u32), ("deviceName", C.c_char * 256), ("uuid", C.c_ubyte * 16),
                ("rest", C.c_ubyte * 1024)]  # limits and sparse properties, not read


class QueueFamilyProperties(C.Structure):
    _fields_ = [("queueFlags", u32), ("queueCount", u32), ("timestampValidBits", u32), ("granularity", u32 * 3)]


class MemoryType(C.Structure):
    _fields_ = [("propertyFlags", u32), ("heapIndex", u32)]


class MemoryHeap(C.Structure):
    _fields_ = [("size", u64), ("flags", u32)]


class MemoryProperties(C.Structure):
    _fields_ = [("memoryTypeCount", u32), ("memoryTypes", MemoryType * 32),
                ("memoryHeapCount", u32), ("memoryHeaps", MemoryHeap * 16)]


class DeviceQueueCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("queueFamilyIndex", u32),
                ("queueCount", u32), ("pQueuePriorities", C.POINTER(C.c_float))]


class DeviceCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("queueCreateInfoCount", u32),
                ("pQueueCreateInfos", C.POINTER(DeviceQueueCreateInfo)), ("enabledLayerCount", u32),
                ("ppEnabledLayerNames", ptr), ("enabledExtensionCount", u32),
                ("ppEnabledExtensionNames", ptr), ("pEnabledFeatures", ptr)]


class BufferCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("size", u64), ("usage", u32),
                ("sharingMode", u32), ("queueFamilyIndexCount", u32), ("pQueueFamilyIndices", ptr)]


class MemoryRequirements(C.Structure):
    _fields_ = [("size", u64), ("alignment", u64), ("memoryTypeBits", u32)]


class MemoryAllocateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("allocationSize", u64), ("memoryTypeIndex", u32)]


class CommandPoolCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("queueFamilyIndex", u32)]


class CommandBufferAllocateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("commandPool", u64), ("level", u32), ("count", u32)]


class CommandBufferBeginInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("pInheritanceInfo", ptr)]


class SubmitInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("waitSemaphoreCount", u32), ("pWaitSemaphores", ptr),
                ("pWaitDstStageMask", ptr), ("commandBufferCount", u32), ("pCommandBuffers", C.POINTER(ptr)),
                ("signalSemaphoreCount", u32), ("pSignalSemaphores", ptr)]


class FenceCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32)]


def check(result, what):
    if result != 0:
        print(f"VK FAIL {what}: VkResult {result}", flush=True)
        sys.exit(1)


def version(v):
    return f"{v >> 22}.{(v >> 12) & 0x3ff}.{v & 0xfff}"


TYPES = {0: "other", 1: "integrated", 2: "discrete", 3: "virtual", 4: "cpu"}

def dump_capsets():
    """The Venus capset as the guest kernel reports it (DRM_IOCTL_VIRTGPU_GET_CAPS)."""
    import fcntl
    import glob
    import struct
    for node in sorted(glob.glob("/dev/dri/renderD*")):
        buf = C.create_string_buffer(4096)
        args = bytearray(struct.pack("<IIQII", 4, 0, C.addressof(buf), 4096, 0))
        try:
            with open(node, "rb+", buffering=0) as f:
                fcntl.ioctl(f.fileno(), 0xC0186449, args)
        except OSError as error:
            print(f"VK capset 4 on {node}: {error}")
            continue
        words = struct.unpack("<12I", buf.raw[:48])
        print(f"VK capset 4 on {node}: first words {' '.join(f'{w:#x}' for w in words)}")


dump_capsets()
for name in sorted(os.listdir("/usr/share/vulkan/icd.d")) if os.path.isdir("/usr/share/vulkan/icd.d") else []:
    print(f"VK icd {name}")

instance = ptr()
check(vk.vkCreateInstance(C.byref(InstanceCreateInfo(sType=1)), None, C.byref(instance)), "vkCreateInstance")
count = u32()
vk.vkEnumeratePhysicalDevices(instance, C.byref(count), None)
devices = (ptr * count.value)()
check(vk.vkEnumeratePhysicalDevices(instance, C.byref(count), devices), "vkEnumeratePhysicalDevices")
print(f"VK devices {count.value}", flush=True)

chosen = None
for index, device in enumerate(devices):
    props = PhysicalDeviceProperties()
    vk.vkGetPhysicalDeviceProperties(C.c_void_p(device), C.byref(props))
    name = props.deviceName.decode(errors="replace")
    print(f"VK device {index}: {name}; type {TYPES.get(props.deviceType, props.deviceType)}; "
          f"API {version(props.apiVersion)}; driver 0x{props.driverVersion:x}; "
          f"vendor 0x{props.vendorID:x} device 0x{props.deviceID:x}", flush=True)
    if "venus" in name.lower() or "virtio" in name.lower():
        chosen = (C.c_void_p(device), name)

if chosen is None:
    print("VK no Venus device")
    sys.exit(1)
physical, name = chosen
print(f"VK using {name}")


class ExtensionProperties(C.Structure):
    _fields_ = [("extensionName", C.c_char * 256), ("specVersion", u32)]


count = u32()
vk.vkEnumerateDeviceExtensionProperties(physical, None, C.byref(count), None)
extensions = (ExtensionProperties * count.value)()
vk.vkEnumerateDeviceExtensionProperties(physical, None, C.byref(count), extensions)
names = {e.extensionName.decode() for e in extensions}
print(f"VK device extensions: {len(names)}")
# What a compositor (KWin through Zink, GBM, dma-buf) would need.
for wanted in ("VK_KHR_swapchain", "VK_EXT_image_drm_format_modifier", "VK_KHR_external_memory_fd",
               "VK_EXT_external_memory_dma_buf", "VK_KHR_external_semaphore_fd", "VK_KHR_timeline_semaphore",
               "VK_EXT_queue_family_foreign", "VK_KHR_dynamic_rendering", "VK_EXT_physical_device_drm"):
    print(f"VK ext {wanted}: {'yes' if wanted in names else 'no'}")

memory_props = MemoryProperties()
vk.vkGetPhysicalDeviceMemoryProperties(physical, C.byref(memory_props))
for i in range(memory_props.memoryHeapCount):
    heap = memory_props.memoryHeaps[i]
    print(f"VK heap {i}: {heap.size >> 20} MiB flags 0x{heap.flags:x}")
for i in range(memory_props.memoryTypeCount):
    t = memory_props.memoryTypes[i]
    print(f"VK memory type {i}: flags 0x{t.propertyFlags:x} heap {t.heapIndex}")

count = u32()
vk.vkGetPhysicalDeviceQueueFamilyProperties(physical, C.byref(count), None)
families = (QueueFamilyProperties * count.value)()
vk.vkGetPhysicalDeviceQueueFamilyProperties(physical, C.byref(count), families)
family = next(i for i in range(count.value) if families[i].queueFlags & 0x1)  # graphics (implies transfer)
print(f"VK queue family {family}: flags 0x{families[family].queueFlags:x} count {families[family].queueCount}")

priority = C.c_float(1.0)
queue_info = DeviceQueueCreateInfo(sType=2, queueFamilyIndex=family, queueCount=1, pQueuePriorities=C.pointer(priority))
device = ptr()
t0 = time.perf_counter()
check(vk.vkCreateDevice(physical, C.byref(DeviceCreateInfo(sType=3, queueCreateInfoCount=1,
                                                           pQueueCreateInfos=C.pointer(queue_info))),
                        None, C.byref(device)), "vkCreateDevice")
print(f"VK device created in {(time.perf_counter() - t0) * 1000:.1f} ms", flush=True)
queue = ptr()
vk.vkGetDeviceQueue(device, family, 0, C.byref(queue))

SIZE = 64 << 20
buffer = u64()
check(vk.vkCreateBuffer(device, C.byref(BufferCreateInfo(sType=12, size=SIZE, usage=0x2)), None,
                        C.byref(buffer)), "vkCreateBuffer")
requirements = MemoryRequirements()
vk.vkGetBufferMemoryRequirements(device, buffer, C.byref(requirements))
wanted = 0x2 | 0x4  # host visible, host coherent
type_index = next(i for i in range(memory_props.memoryTypeCount)
                  if requirements.memoryTypeBits & (1 << i)
                  and memory_props.memoryTypes[i].propertyFlags & wanted == wanted)
memory = u64()
t0 = time.perf_counter()
check(vk.vkAllocateMemory(device, C.byref(MemoryAllocateInfo(sType=5, allocationSize=requirements.size,
                                                             memoryTypeIndex=type_index)),
                          None, C.byref(memory)), "vkAllocateMemory")
check(vk.vkBindBufferMemory(device, buffer, memory, u64(0)), "vkBindBufferMemory")
mapped = ptr()
check(vk.vkMapMemory(device, memory, u64(0), u64(SIZE), 0, C.byref(mapped)), "vkMapMemory")
print(f"VK {SIZE >> 20} MiB host-visible memory (type {type_index}) allocated and mapped in "
      f"{(time.perf_counter() - t0) * 1000:.1f} ms", flush=True)

pool = u64()
check(vk.vkCreateCommandPool(device, C.byref(CommandPoolCreateInfo(sType=39, flags=0x2, queueFamilyIndex=family)),
                             None, C.byref(pool)), "vkCreateCommandPool")
command = ptr()
check(vk.vkAllocateCommandBuffers(device, C.byref(CommandBufferAllocateInfo(sType=40, commandPool=pool.value,
                                                                            level=0, count=1)),
                                  C.byref(command)), "vkAllocateCommandBuffers")
fence = u64()
check(vk.vkCreateFence(device, C.byref(FenceCreateInfo(sType=8)), None, C.byref(fence)), "vkCreateFence")
vk.vkCmdFillBuffer.argtypes = [ptr, u64, u64, u64, u32]


def record_fill(value):
    check(vk.vkResetCommandBuffer(command, 0), "vkResetCommandBuffer")
    check(vk.vkBeginCommandBuffer(command, C.byref(CommandBufferBeginInfo(sType=42, flags=0x1))),
          "vkBeginCommandBuffer")
    vk.vkCmdFillBuffer(command, buffer.value, 0, 0xFFFF_FFFF_FFFF_FFFF, value)
    check(vk.vkEndCommandBuffer(command), "vkEndCommandBuffer")


def submit(with_command=True):
    commands = (ptr * 1)(command.value)
    info = SubmitInfo(sType=4, commandBufferCount=1 if with_command else 0,
                      pCommandBuffers=C.cast(commands, C.POINTER(ptr)))
    check(vk.vkQueueSubmit(queue, 1, C.byref(info), fence), "vkQueueSubmit")
    fences = (u64 * 1)(fence.value)
    check(vk.vkWaitForFences(device, 1, fences, 1, u64(10_000_000_000)), "vkWaitForFences")
    check(vk.vkResetFences(device, 1, fences), "vkResetFences")


view = (C.c_uint32 * (SIZE // 4)).from_address(mapped.value)
C.memset(mapped, 0, SIZE)
record_fill(0xC0FFEE01)
t0 = time.perf_counter()
submit()
elapsed = time.perf_counter() - t0
data = memoryview(view).cast("B").cast("I")
bad = sum(1 for word in data[::4096] if word != 0xC0FFEE01)
full = data.tobytes() == (0xC0FFEE01).to_bytes(4, "little") * (SIZE // 4)
print(f"VK GPU fill of {SIZE >> 20} MiB: {elapsed * 1000:.2f} ms; guest reads it back: "
      f"{'every word correct' if full else f'WRONG ({bad} bad samples)'}", flush=True)

times = []
for i in range(20):
    record_fill(i)
    t0 = time.perf_counter()
    submit()
    times.append(time.perf_counter() - t0)
    if data[i * 1000] != i:
        print(f"VK fill {i} not visible: {data[i * 1000]:#x}")
times.sort()
print(f"VK GPU fill {SIZE >> 20} MiB x20: median {times[10] * 1000:.2f} ms "
      f"({SIZE / times[10] / 1e9:.2f} GB/s incl. submit and fence)")

times = []
for _ in range(200):
    t0 = time.perf_counter()
    submit(with_command=False)
    times.append(time.perf_counter() - t0)
times.sort()
print(f"VK empty submit + fence wait x200: median {times[100] * 1e6:.0f} us, p90 {times[180] * 1e6:.0f} us")

pattern = bytes(range(256)) * (SIZE // 256)
t0 = time.perf_counter()
C.memmove(mapped, pattern, SIZE)
write = time.perf_counter() - t0
t0 = time.perf_counter()
copy = C.string_at(mapped, SIZE)
read = time.perf_counter() - t0
print(f"VK guest CPU on mapped memory: write {SIZE / write / 1e9:.2f} GB/s, read {SIZE / read / 1e9:.2f} GB/s, "
      f"{'matches' if copy == pattern else 'MISMATCH'}")

vk.vkDeviceWaitIdle(device)
vk.vkDestroyFence(device, fence, None)
vk.vkDestroyCommandPool(device, pool, None)
vk.vkUnmapMemory(device, memory)
vk.vkFreeMemory(device, memory, None)
vk.vkDestroyBuffer(device, buffer, None)
vk.vkDestroyDevice(device, None)
vk.vkDestroyInstance(instance, None)
print("VK DONE", flush=True)
