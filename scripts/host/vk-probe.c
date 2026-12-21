// Stage 4 host check: what MoltenVK reports for this Mac's GPU.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

int main(void) {
    VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vk-probe", 1, NULL, 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ci = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL,
        0, &app, 0, NULL, 0, NULL };
    VkInstance inst;
    VkResult r = vkCreateInstance(&ci, NULL, &inst);
    printf("vkCreateInstance = %d\n", r);
    if (r) return 1;
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(inst, &n, NULL);
    VkPhysicalDevice pd[4];
    if (n > 4) n = 4;
    vkEnumeratePhysicalDevices(inst, &n, pd);
    for (uint32_t i = 0; i < n; i++) {
        VkPhysicalDeviceProperties p;
        vkGetPhysicalDeviceProperties(pd[i], &p);
        printf("device %u: %s, Vulkan %u.%u.%u, driver 0x%x\n", i, p.deviceName,
               VK_API_VERSION_MAJOR(p.apiVersion), VK_API_VERSION_MINOR(p.apiVersion),
               VK_API_VERSION_PATCH(p.apiVersion), p.driverVersion);
        VkPhysicalDeviceMemoryProperties m;
        vkGetPhysicalDeviceMemoryProperties(pd[i], &m);
        for (uint32_t t = 0; t < m.memoryTypeCount; t++)
            printf("  memory type %u: flags 0x%x heap %u (%llu MiB)\n", t, m.memoryTypes[t].propertyFlags,
                   m.memoryTypes[t].heapIndex, (unsigned long long)(m.memoryHeaps[m.memoryTypes[t].heapIndex].size >> 20));
        uint32_t ne = 0;
        vkEnumerateDeviceExtensionProperties(pd[i], NULL, &ne, NULL);
        VkExtensionProperties *e = calloc(ne, sizeof *e);
        vkEnumerateDeviceExtensionProperties(pd[i], NULL, &ne, e);
        const char *want[] = { "VK_KHR_external_memory_fd", "VK_EXT_external_memory_dma_buf",
            "VK_EXT_external_memory_host", "VK_EXT_external_memory_metal", "VK_KHR_timeline_semaphore",
            "VK_KHR_portability_subset", "VK_EXT_image_drm_format_modifier", "VK_KHR_external_semaphore_fd" };
        printf("  %u device extensions;", ne);
        for (unsigned w = 0; w < sizeof want / sizeof *want; w++) {
            int has = 0;
            for (uint32_t k = 0; k < ne; k++) if (!strcmp(e[k].extensionName, want[w])) has = 1;
            printf(" %s%s", has ? "+" : "-", want[w]);
        }
        printf("\n");
        free(e);
        // Zink refuses to start without nullDescriptor (Documentation/GPU.md, stage 5).
        VkPhysicalDeviceRobustness2FeaturesEXT rb2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT };
        VkPhysicalDeviceFeatures2 f2 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &rb2 };
        vkGetPhysicalDeviceFeatures2(pd[i], &f2);
        printf("  robustness2: robustBufferAccess2 %u robustImageAccess2 %u nullDescriptor %u\n",
               rb2.robustBufferAccess2, rb2.robustImageAccess2, rb2.nullDescriptor);
    }
    vkDestroyInstance(inst, NULL);
    return 0;
}
