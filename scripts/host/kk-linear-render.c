/* Render into a LINEAR image the way Zink's dma-buf export makes one
 * (Documentation/GPU.md, stage 5: runs 20-22), then check the bytes on the CPU.
 *
 * The image is what Zink asks Venus for when it exports a GBM buffer:
 * B8G8R8A8_UNORM, 256x256, LINEAR, MUTABLE_FORMAT with a UNORM/SRGB format list,
 * usage TRANSFER_SRC|TRANSFER_DST|SAMPLED|COLOR_ATTACHMENT|INPUT_ATTACHMENT.
 * It is bound to host-visible memory, cleared by a dynamic-rendering pass
 * (loadOp CLEAR), and read back through the mapping.
 *
 * Needs KosmicKrisp with scripts/patches/mesa-26.3.2-kosmickrisp and
 * MESA_KK_EXPERIMENTAL=linear_render_target.
 *
 * Build (macOS, after scripts/build-kosmickrisp.sh):
 *   T=build/third_party
 *   clang -Wall -I$T/src/vk-headers/include scripts/host/kk-linear-render.c \
 *         -L$T/prefix-kk/lib -lvulkan -Wl,-rpath,$T/prefix-kk/lib -o kk-linear-render
 * Run:
 *   MESA_KK_EXPERIMENTAL=linear_render_target \
 *   VK_DRIVER_FILES=$T/prefix-kk/share/vulkan/icd.d/kosmickrisp_mesa_icd.aarch64.json ./kk-linear-render
 * Prints "KR ok" or "KR FAIL" for each step; exit status 0 only if all pass.
 *
 * With an argument, ./kk-linear-render ROWPITCH chains a
 * VkImageDrmFormatModifierExplicitCreateInfoEXT (modifier LINEAR, offset 0,
 * that row pitch) the way virglrenderer 0013 passes a guest's layout on, and
 * checks that the image gets that row pitch (runs 25-27).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define W 256
#define H 256

static int failures;

static int
check(int ok, const char *what, VkResult r)
{
   printf("KR %s %s (%d)\n", ok ? "ok  " : "FAIL", what, r);
   failures += !ok;
   return ok;
}

#define STEP(call, what)                                                                       \
   do {                                                                                        \
      VkResult r_ = (call);                                                                    \
      if (!check(r_ == VK_SUCCESS, what, r_))                                                  \
         return 1;                                                                             \
   } while (0)

int
main(int argc, char **argv)
{
   const VkDeviceSize want_pitch = argc > 1 ? strtoull(argv[1], NULL, 0) : 0;
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                             .apiVersion = VK_API_VERSION_1_3 };
   const char *iext = VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME;
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                                .flags = VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR,
                                .pApplicationInfo = &app,
                                .enabledExtensionCount = 1,
                                .ppEnabledExtensionNames = &iext };
   VkInstance inst;
   STEP(vkCreateInstance(&ici, NULL, &inst), "vkCreateInstance");
   uint32_t n = 1;
   VkPhysicalDevice pd;
   vkEnumeratePhysicalDevices(inst, &n, &pd);
   if (!check(n == 1, "a physical device", VK_SUCCESS))
      return 1;

   VkPhysicalDeviceVulkan13Features f13 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
                                            .dynamicRendering = VK_TRUE };
   float prio = 1.0f;
   VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                   .queueFamilyIndex = 0,
                                   .queueCount = 1,
                                   .pQueuePriorities = &prio };
   VkDeviceCreateInfo dci = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
                              .pNext = &f13,
                              .queueCreateInfoCount = 1,
                              .pQueueCreateInfos = &qci };
   VkDevice dev;
   STEP(vkCreateDevice(pd, &dci, NULL, &dev), "vkCreateDevice");
   VkQueue queue;
   vkGetDeviceQueue(dev, 0, 0, &queue);

   const VkFormat view_formats[2] = { VK_FORMAT_B8G8R8A8_UNORM, VK_FORMAT_B8G8R8A8_SRGB };
   VkImageFormatListCreateInfo fl = { .sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO,
                                      .viewFormatCount = 2,
                                      .pViewFormats = view_formats };
   const VkImageUsageFlags usage =
      VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
      VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT |
      VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT;
   const VkSubresourceLayout plane = { .offset = 0, .rowPitch = want_pitch };
   VkImageDrmFormatModifierExplicitCreateInfoEXT explicit_info = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
      .drmFormatModifier = 0, /* DRM_FORMAT_MOD_LINEAR */
      .drmFormatModifierPlaneCount = 1,
      .pPlaneLayouts = &plane,
   };
   if (want_pitch)
      fl.pNext = &explicit_info;
   VkImageCreateInfo imci = { .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
                              .pNext = &fl,
                              .flags = VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT,
                              .imageType = VK_IMAGE_TYPE_2D,
                              .format = VK_FORMAT_B8G8R8A8_UNORM,
                              .extent = { W, H, 1 },
                              .mipLevels = 1,
                              .arrayLayers = 1,
                              .samples = VK_SAMPLE_COUNT_1_BIT,
                              .tiling = VK_IMAGE_TILING_LINEAR,
                              .usage = usage,
                              .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED };
   VkImage image;
   STEP(vkCreateImage(dev, &imci, NULL, &image), "vkCreateImage LINEAR, colour + input attachment");

   VkMemoryRequirements req;
   vkGetImageMemoryRequirements(dev, image, &req);
   VkPhysicalDeviceMemoryProperties mp;
   vkGetPhysicalDeviceMemoryProperties(pd, &mp);
   uint32_t type = UINT32_MAX;
   const VkMemoryPropertyFlags want =
      VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
      if ((req.memoryTypeBits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & want) == want) {
         type = i;
         break;
      }
   }
   if (!check(type != UINT32_MAX, "host-visible coherent memory type", VK_SUCCESS))
      return 1;
   VkMemoryAllocateInfo mai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                .allocationSize = req.size,
                                .memoryTypeIndex = type };
   VkDeviceMemory mem;
   STEP(vkAllocateMemory(dev, &mai, NULL, &mem), "vkAllocateMemory");
   STEP(vkBindImageMemory(dev, image, mem, 0), "vkBindImageMemory");

   const VkImageSubresource sub = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT };
   VkSubresourceLayout layout;
   vkGetImageSubresourceLayout(dev, image, &sub, &layout);
   printf("   layout: offset %llu, rowPitch %llu, size %llu\n", (unsigned long long)layout.offset,
          (unsigned long long)layout.rowPitch, (unsigned long long)layout.size);
   if (want_pitch)
      check(layout.rowPitch == want_pitch, "row pitch is the requested one", VK_SUCCESS);

   VkImageViewCreateInfo vci = { .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                                 .image = image,
                                 .viewType = VK_IMAGE_VIEW_TYPE_2D,
                                 .format = VK_FORMAT_B8G8R8A8_UNORM,
                                 .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
   VkImageView view;
   STEP(vkCreateImageView(dev, &vci, NULL, &view), "vkCreateImageView 2D UNORM");
   vci.format = VK_FORMAT_B8G8R8A8_SRGB;
   VkImageView view_srgb;
   STEP(vkCreateImageView(dev, &vci, NULL, &view_srgb), "vkCreateImageView 2D SRGB");

   VkCommandPoolCreateInfo pci = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
   VkCommandPool pool;
   STEP(vkCreateCommandPool(dev, &pci, NULL, &pool), "vkCreateCommandPool");
   VkCommandBufferAllocateInfo cai = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                       .commandPool = pool,
                                       .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                       .commandBufferCount = 1 };
   VkCommandBuffer cmd;
   STEP(vkAllocateCommandBuffers(dev, &cai, &cmd), "vkAllocateCommandBuffers");
   VkCommandBufferBeginInfo bi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
   STEP(vkBeginCommandBuffer(cmd, &bi), "vkBeginCommandBuffer");

   VkImageMemoryBarrier to_ca = { .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                                  .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                                  .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
                                  .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                  .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                                  .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                                  .image = image,
                                  .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
   vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                        VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0, 0, NULL, 0, NULL, 1,
                        &to_ca);
   VkRenderingAttachmentInfo att = { .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
                                     .imageView = view,
                                     .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                                     .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
                                     .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
                                     .clearValue.color.float32 = { 0.25f, 0.5f, 0.75f, 1.0f } };
   VkRenderingInfo ri = { .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
                          .renderArea = { { 0, 0 }, { W, H } },
                          .layerCount = 1,
                          .colorAttachmentCount = 1,
                          .pColorAttachments = &att };
   vkCmdBeginRendering(cmd, &ri);
   vkCmdEndRendering(cmd);
   VkImageMemoryBarrier to_host = to_ca;
   to_host.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
   to_host.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
   to_host.oldLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
   to_host.newLayout = VK_IMAGE_LAYOUT_GENERAL;
   vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                        VK_PIPELINE_STAGE_HOST_BIT, 0, 0, NULL, 0, NULL, 1, &to_host);
   STEP(vkEndCommandBuffer(cmd), "vkEndCommandBuffer");
   VkSubmitInfo si = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                       .commandBufferCount = 1,
                       .pCommandBuffers = &cmd };
   STEP(vkQueueSubmit(queue, 1, &si, VK_NULL_HANDLE), "vkQueueSubmit (render pass clear)");
   STEP(vkQueueWaitIdle(queue), "vkQueueWaitIdle");

   uint8_t *map;
   STEP(vkMapMemory(dev, mem, 0, VK_WHOLE_SIZE, 0, (void **)&map), "vkMapMemory");
   /* B8G8R8A8_UNORM bytes for (0.25, 0.5, 0.75, 1.0): B, G, R, A */
   const uint8_t want_px[4] = { 191, 128, 64, 255 };
   unsigned bad = 0;
   for (unsigned y = 0; y < H; y++) {
      const uint8_t *row = map + layout.offset + y * layout.rowPitch;
      for (unsigned x = 0; x < W; x++) {
         for (unsigned c = 0; c < 4; c++) {
            int d = (int)row[x * 4 + c] - (int)want_px[c];
            if (d < -1 || d > 1) {
               if (!bad)
                  printf("   first bad pixel (%u,%u): %u %u %u %u\n", x, y, row[x * 4],
                         row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3]);
               bad++;
               break;
            }
         }
      }
   }
   char what[96];
   snprintf(what, sizeof(what), "CPU readback: %u of %u pixels differ from (191,128,64,255)", bad,
            W * H);
   check(bad == 0, what, VK_SUCCESS);
   vkUnmapMemory(dev, mem);

   vkDestroyCommandPool(dev, pool, NULL);
   vkDestroyImageView(dev, view_srgb, NULL);
   vkDestroyImageView(dev, view, NULL);
   vkDestroyImage(dev, image, NULL);
   vkFreeMemory(dev, mem, NULL);
   vkDestroyDevice(dev, NULL);
   vkDestroyInstance(inst, NULL);
   printf("KR %s\n", failures ? "FAILED" : "all passed");
   return failures ? 1 : 0;
}
