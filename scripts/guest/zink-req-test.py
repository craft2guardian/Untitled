#!/usr/bin/env python3
"""Stage 5 guest test (Documentation/GPU.md): what Zink needs from Venus.

Zink's screen creation fails without a message for several of its checks in
release builds of Mesa. This test asks the Venus device, through the system
Vulkan loader and ctypes, for the things Zink checks, in the order Zink
checks them:

1. the DRM node Venus reports (VK_EXT_physical_device_drm), next to the
   render nodes the guest has;
2. robustness2 nullDescriptor and timeline semaphores (both required);
3. the calibrateable time domains (Zink fails if the device time domain is
   missing while calibrated timestamps are advertised);
4. a device created with the external memory extensions enabled;
5. buffer export: the external buffer query, an exportable allocation, and
   vkGetMemoryFdKHR for a dma-buf, which is then mapped and compared with
   what was written through vkMapMemory.

Prints lines starting with "ZR ". Run with VK_DRIVER_FILES set to the
virtio ICD so only Venus is listed.
"""
import ctypes as C
import mmap
import os
import sys

vk = C.CDLL("libvulkan.so.1")
u32, i64, u64, ptr = C.c_uint32, C.c_int64, C.c_uint64, C.c_void_p
vk.vkGetInstanceProcAddr.restype = ptr
vk.vkGetDeviceProcAddr.restype = ptr
failures = 0


def report(ok, text):
    global failures
    failures += 0 if ok else 1
    print(f"ZR {'ok  ' if ok else 'FAIL'} {text}", flush=True)


class InstanceCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("pApplicationInfo", ptr),
                ("enabledLayerCount", u32), ("ppEnabledLayerNames", ptr),
                ("enabledExtensionCount", u32), ("ppEnabledExtensionNames", ptr)]


class ApplicationInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("pApplicationName", ptr), ("applicationVersion", u32),
                ("pEngineName", ptr), ("engineVersion", u32), ("apiVersion", u32)]


class ExtensionProperties(C.Structure):
    _fields_ = [("extensionName", C.c_char * 256), ("specVersion", u32)]


class DrmProperties(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("hasPrimary", u32), ("hasRender", u32),
                ("primaryMajor", i64), ("primaryMinor", i64), ("renderMajor", i64), ("renderMinor", i64)]


class Properties2(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("properties", C.c_ubyte * 1024)]


class Robustness2Features(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("robustBufferAccess2", u32), ("robustImageAccess2", u32),
                ("nullDescriptor", u32)]


class TimelineFeatures(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("timelineSemaphore", u32)]


class Features2(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("features", u32 * 55)]


class DeviceQueueCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("queueFamilyIndex", u32),
                ("queueCount", u32), ("pQueuePriorities", C.POINTER(C.c_float))]


class DeviceCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("queueCreateInfoCount", u32),
                ("pQueueCreateInfos", C.POINTER(DeviceQueueCreateInfo)), ("enabledLayerCount", u32),
                ("ppEnabledLayerNames", ptr), ("enabledExtensionCount", u32),
                ("ppEnabledExtensionNames", ptr), ("pEnabledFeatures", ptr)]


class ExternalBufferInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("usage", u32), ("handleType", u32)]


class ExternalBufferProperties(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("features", u32), ("exportFrom", u32), ("compatible", u32)]


class ExternalMemoryBufferCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("handleTypes", u32)]


class BufferCreateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("flags", u32), ("size", u64), ("usage", u32),
                ("sharingMode", u32), ("queueFamilyIndexCount", u32), ("pQueueFamilyIndices", ptr)]


class MemoryRequirements(C.Structure):
    _fields_ = [("size", u64), ("alignment", u64), ("memoryTypeBits", u32)]


class MemoryType(C.Structure):
    _fields_ = [("propertyFlags", u32), ("heapIndex", u32)]


class MemoryProperties(C.Structure):
    _fields_ = [("memoryTypeCount", u32), ("memoryTypes", MemoryType * 32),
                ("memoryHeapCount", u32), ("memoryHeaps", (u64 * 2) * 16)]


class ExportMemoryAllocateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("handleTypes", u32)]


class MemoryAllocateInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("allocationSize", u64), ("memoryTypeIndex", u32)]


class MemoryGetFdInfo(C.Structure):
    _fields_ = [("sType", u32), ("pNext", ptr), ("memory", u64), ("handleType", u32)]


OPAQUE_FD, DMA_BUF = 0x1, 0x200
TIME_DOMAINS = {0: "device", 1: "clock_monotonic", 2: "clock_monotonic_raw", 3: "query_performance_counter"}


def strings(names):
    array = (C.c_char_p * len(names))(*[n.encode() for n in names])
    return C.cast(array, ptr), array


app = ApplicationInfo(sType=0, apiVersion=(1 << 22) | (1 << 12))
instance = ptr()
result = vk.vkCreateInstance(C.byref(InstanceCreateInfo(sType=1, pApplicationInfo=C.addressof(app))), None,
                             C.byref(instance))
if result != 0:
    print(f"ZR FAIL vkCreateInstance: VkResult {result}")
    sys.exit(1)
count = u32()
vk.vkEnumeratePhysicalDevices(instance, C.byref(count), None)
devices = (ptr * count.value)()
vk.vkEnumeratePhysicalDevices(instance, C.byref(count), devices)
report(count.value == 1, f"physical devices: {count.value} (Zink skips the DRM match only when there is one)")
physical = C.c_void_p(devices[0])


def instance_proc(name):
    address = vk.vkGetInstanceProcAddr(instance, name.encode())
    return address


count = u32()
vk.vkEnumerateDeviceExtensionProperties(physical, None, C.byref(count), None)
extension_list = (ExtensionProperties * count.value)()
vk.vkEnumerateDeviceExtensionProperties(physical, None, C.byref(count), extension_list)
extensions = {e.extensionName.decode() for e in extension_list}

# 1. DRM node
drm = DrmProperties(sType=1000353000)
props = Properties2(sType=1000059001, pNext=C.addressof(drm))
vk.vkGetPhysicalDeviceProperties2(physical, C.byref(props))
print(f"ZR drm: primary {drm.hasPrimary} {drm.primaryMajor}:{drm.primaryMinor} "
      f"render {drm.hasRender} {drm.renderMajor}:{drm.renderMinor}")
for node in sorted(os.listdir("/dev/dri")):
    st = os.stat(f"/dev/dri/{node}")
    driver = os.path.basename(os.path.realpath(f"/sys/class/drm/{node}/device/driver")) \
        if os.path.exists(f"/sys/class/drm/{node}/device/driver") else "?"
    print(f"ZR node /dev/dri/{node}: {os.major(st.st_rdev)}:{os.minor(st.st_rdev)} driver {driver}")

# 2. required features
robust = Robustness2Features(sType=1000286000)
timeline = TimelineFeatures(sType=1000207000, pNext=C.addressof(robust))
features = Features2(sType=1000059000, pNext=C.addressof(timeline))
vk.vkGetPhysicalDeviceFeatures2(physical, C.byref(features))
report(bool(robust.nullDescriptor), f"robustness2 nullDescriptor {robust.nullDescriptor}")
report(bool(timeline.timelineSemaphore), f"timelineSemaphore {timeline.timelineSemaphore}")

# 3. time domains
for ext, fn in (("VK_KHR_calibrated_timestamps", "vkGetPhysicalDeviceCalibrateableTimeDomainsKHR"),
                ("VK_EXT_calibrated_timestamps", "vkGetPhysicalDeviceCalibrateableTimeDomainsEXT")):
    if ext not in extensions:
        print(f"ZR {ext} not advertised")
        continue
    address = instance_proc(fn)
    if not address:
        report(False, f"{fn} not found")
        continue
    get_domains = C.CFUNCTYPE(C.c_int32, ptr, C.POINTER(u32), C.POINTER(u32))(address)
    n = u32()
    r1 = get_domains(physical, C.byref(n), None)
    domains = (u32 * max(n.value, 1))()
    r2 = get_domains(physical, C.byref(n), domains)
    names = [TIME_DOMAINS.get(d, str(d)) for d in domains[:n.value]]
    report(r1 == 0 and r2 == 0 and 0 in domains[:n.value],
           f"{ext}: results {r1}/{r2}, domains {', '.join(names) or 'none'}")

# 4. device with the external memory extensions
wanted = [e for e in ("VK_KHR_external_memory_fd", "VK_EXT_external_memory_dma_buf",
                      "VK_KHR_external_semaphore_fd") if e in extensions]
names_ptr, keep = strings(wanted)
priority = C.c_float(1.0)
queue_info = DeviceQueueCreateInfo(sType=2, queueFamilyIndex=0, queueCount=1, pQueuePriorities=C.pointer(priority))
device = ptr()
result = vk.vkCreateDevice(physical, C.byref(DeviceCreateInfo(
    sType=3, queueCreateInfoCount=1, pQueueCreateInfos=C.pointer(queue_info),
    enabledExtensionCount=len(wanted), ppEnabledExtensionNames=names_ptr)), None, C.byref(device))
report(result == 0, f"vkCreateDevice with {', '.join(wanted)}: VkResult {result}")
if result != 0:
    sys.exit(1)

# 5. buffer export
for handle, label in ((DMA_BUF, "dma_buf"), (OPAQUE_FD, "opaque_fd")):
    out = ExternalBufferProperties(sType=1000071003)
    vk.vkGetPhysicalDeviceExternalBufferProperties(
        physical, C.byref(ExternalBufferInfo(sType=1000071002, usage=0x3, handleType=handle)), C.byref(out))
    report(bool(out.features & 0x2), f"external buffer {label}: features 0x{out.features:x} "
           f"exportFrom 0x{out.exportFrom:x} compatible 0x{out.compatible:x}")

memory_props = MemoryProperties()
vk.vkGetPhysicalDeviceMemoryProperties(physical, C.byref(memory_props))
SIZE = 4 << 20
external = ExternalMemoryBufferCreateInfo(sType=1000072001, handleTypes=DMA_BUF)
buffer = u64()
result = vk.vkCreateBuffer(device, C.byref(BufferCreateInfo(sType=12, pNext=C.addressof(external), size=SIZE,
                                                            usage=0x3)), None, C.byref(buffer))
report(result == 0, f"vkCreateBuffer (dma_buf external): VkResult {result}")
requirements = MemoryRequirements()
vk.vkGetBufferMemoryRequirements(device, buffer, C.byref(requirements))
type_index = next((i for i in range(memory_props.memoryTypeCount)
                   if requirements.memoryTypeBits & (1 << i)
                   and memory_props.memoryTypes[i].propertyFlags & 0x6 == 0x6), None)
print(f"ZR buffer memory: size {requirements.size} types 0x{requirements.memoryTypeBits:x}, using {type_index}")
export = ExportMemoryAllocateInfo(sType=1000072002, handleTypes=DMA_BUF)
memory = u64()
result = vk.vkAllocateMemory(device, C.byref(MemoryAllocateInfo(sType=5, pNext=C.addressof(export),
                                                                allocationSize=requirements.size,
                                                                memoryTypeIndex=type_index)),
                             None, C.byref(memory))
report(result == 0, f"vkAllocateMemory (exportable dma_buf): VkResult {result}")
if result != 0:
    sys.exit(1)
vk.vkBindBufferMemory(device, buffer, memory, u64(0))
mapped = ptr()
vk.vkMapMemory(device, memory, u64(0), u64(SIZE), 0, C.byref(mapped))
pattern = bytes(range(256)) * (SIZE // 256)
C.memmove(mapped, pattern, SIZE)

get_fd = C.CFUNCTYPE(C.c_int32, ptr, C.POINTER(MemoryGetFdInfo), C.POINTER(C.c_int))(
    vk.vkGetDeviceProcAddr(device, b"vkGetMemoryFdKHR"))
fd = C.c_int(-1)
result = get_fd(device, C.byref(MemoryGetFdInfo(sType=1000074002, memory=memory.value, handleType=DMA_BUF)),
                C.byref(fd))
report(result == 0 and fd.value >= 0, f"vkGetMemoryFdKHR dma_buf: VkResult {result}, fd {fd.value}")
if result == 0 and fd.value >= 0:
    size = os.lseek(fd.value, 0, os.SEEK_END)
    print(f"ZR dma-buf size {size}")
    try:
        view = mmap.mmap(fd.value, SIZE, mmap.MAP_SHARED, mmap.PROT_READ)
        report(view[:SIZE] == pattern, "dma-buf mapping matches what was written through vkMapMemory")
    except OSError as error:
        report(False, f"dma-buf mmap: {error}")

print(f"ZR DONE ({failures} failed)")
