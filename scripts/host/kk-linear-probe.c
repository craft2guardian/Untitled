/* What does the host Vulkan driver allow for VK_IMAGE_TILING_LINEAR images?
 * (Documentation/GPU.md, stage 5: KWin on Zink.) Prints each format's linear
 * and optimal tiling features, then asks vkGetPhysicalDeviceImageFormatProperties2
 * about LINEAR images with and without colour-attachment usage.
 *
 * Build (macOS, after scripts/build-kosmickrisp.sh):
 *   T=build/third_party
 *   clang -I$T/src/vk-headers/include scripts/host/kk-linear-probe.c \
 *         -L$T/prefix-kk/lib -lvulkan -Wl,-rpath,$T/prefix-kk/lib -o kk-linear-probe
 * Run:
 *   VK_DRIVER_FILES=$T/prefix-kk/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json ./kk-linear-probe
 */
#include <stdio.h>
#include <string.h>
#include <vulkan/vulkan.h>

static const struct { VkFormat f; const char *name; } formats[] = {
   { VK_FORMAT_B8G8R8A8_UNORM, "B8G8R8A8_UNORM" },
   { VK_FORMAT_R8G8B8A8_UNORM, "R8G8B8A8_UNORM" },
   { VK_FORMAT_B8G8R8A8_SRGB, "B8G8R8A8_SRGB" },
   { VK_FORMAT_A2R10G10B10_UNORM_PACK32, "A2R10G10B10_UNORM_PACK32" },
   { VK_FORMAT_R16G16B16A16_SFLOAT, "R16G16B16A16_SFLOAT" },
   { VK_FORMAT_R8_UNORM, "R8_UNORM" },
};

static void
features(const char *what, VkFormatFeatureFlags f)
{
   printf("  %-8s 0x%08x%s%s%s%s%s\n", what, f,
          f & VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT ? " SAMPLED" : "",
          f & VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT ? " COLOR_ATTACHMENT" : "",
          f & VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT ? " BLEND" : "",
          f & VK_FORMAT_FEATURE_TRANSFER_SRC_BIT ? " TRANSFER_SRC" : "",
          f & VK_FORMAT_FEATURE_TRANSFER_DST_BIT ? " TRANSFER_DST" : "");
}

static void
try_image(VkPhysicalDevice pd, VkFormat format, VkImageUsageFlags usage, VkImageCreateFlags flags,
          const char *what)
{
   VkPhysicalDeviceImageFormatInfo2 info = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
      .format = format,
      .type = VK_IMAGE_TYPE_2D,
      .tiling = VK_IMAGE_TILING_LINEAR,
      .usage = usage,
      .flags = flags,
   };
   VkImageFormatProperties2 props = { .sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2 };
   VkResult r = vkGetPhysicalDeviceImageFormatProperties2(pd, &info, &props);
   printf("  LINEAR %-44s -> %d", what, r);
   if (r == VK_SUCCESS)
      printf(" (max %ux%u, %u mips, %u layers)", props.imageFormatProperties.maxExtent.width,
             props.imageFormatProperties.maxExtent.height, props.imageFormatProperties.maxMipLevels,
             props.imageFormatProperties.maxArrayLayers);
   printf("\n");
}

int
main(void)
{
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                             .apiVersion = VK_API_VERSION_1_3 };
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                                .pApplicationInfo = &app,
                                .flags = VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR };
   const char *ext = VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME;
   ici.enabledExtensionCount = 1;
   ici.ppEnabledExtensionNames = &ext;
   VkInstance inst;
   VkResult r = vkCreateInstance(&ici, NULL, &inst);
   if (r != VK_SUCCESS) {
      printf("vkCreateInstance: %d\n", r);
      return 1;
   }
   uint32_t n = 1;
   VkPhysicalDevice pd;
   vkEnumeratePhysicalDevices(inst, &n, &pd);
   if (!n) {
      printf("no device\n");
      return 1;
   }
   VkPhysicalDeviceProperties p;
   vkGetPhysicalDeviceProperties(pd, &p);
   printf("device: %s\n", p.deviceName);

   const VkImageUsageFlags rt = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT |
                                VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
   for (unsigned i = 0; i < sizeof(formats) / sizeof(formats[0]); i++) {
      VkFormatProperties fp;
      vkGetPhysicalDeviceFormatProperties(pd, formats[i].f, &fp);
      printf("%s\n", formats[i].name);
      features("linear", fp.linearTilingFeatures);
      features("optimal", fp.optimalTilingFeatures);
      try_image(pd, formats[i].f, VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                VK_IMAGE_USAGE_TRANSFER_DST_BIT, 0, "sampled+transfer");
      try_image(pd, formats[i].f, rt, 0, "color+sampled+transfer");
      try_image(pd, formats[i].f, rt, VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT, "color+sampled+transfer, mutable");
      try_image(pd, formats[i].f, rt | VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT, 0,
                "color+sampled+transfer+input");
   }
   vkDestroyInstance(inst, NULL);
   return 0;
}
