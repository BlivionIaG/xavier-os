/*
 * Copyright © 2026 The xavier project contributors
 * SPDX-License-Identifier: MIT
 *
 * N1 helper: what `vulkaninfo --summary` would show, plus the things that
 * matter for this backend, without needing vulkan-tools.  Creates an instance
 * through the loader (so VK_ICD_FILENAMES is honoured), lists physical
 * devices with their properties and memory model, then tries vkCreateDevice
 * with one queue and prints the result code: until WP3/WP4 land, the
 * expected outcome is VK_ERROR_INITIALIZATION_FAILED (and a message from
 * nvkmd_nvgpu on stderr).
 *
 *   cc -o vk-enum vk-enum.c -lvulkan
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

static const char *dev_type(VkPhysicalDeviceType t)
{
   switch (t) {
   case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: return "INTEGRATED_GPU";
   case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: return "DISCRETE_GPU";
   case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: return "VIRTUAL_GPU";
   case VK_PHYSICAL_DEVICE_TYPE_CPU: return "CPU";
   default: return "OTHER";
   }
}

static const char *vkres(VkResult r)
{
   switch (r) {
   case VK_SUCCESS: return "VK_SUCCESS";
   case VK_ERROR_INITIALIZATION_FAILED: return "VK_ERROR_INITIALIZATION_FAILED";
   case VK_ERROR_INCOMPATIBLE_DRIVER: return "VK_ERROR_INCOMPATIBLE_DRIVER";
   case VK_ERROR_OUT_OF_HOST_MEMORY: return "VK_ERROR_OUT_OF_HOST_MEMORY";
   case VK_ERROR_EXTENSION_NOT_PRESENT: return "VK_ERROR_EXTENSION_NOT_PRESENT";
   case VK_ERROR_FEATURE_NOT_PRESENT: return "VK_ERROR_FEATURE_NOT_PRESENT";
   default: return "other";
   }
}

int main(void)
{
   VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                             .pApplicationName = "vk-enum", .apiVersion = VK_API_VERSION_1_3 };
   VkInstanceCreateInfo ici = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
   VkInstance inst;
   VkResult r = vkCreateInstance(&ici, NULL, &inst);
   printf("vkCreateInstance: %s (%d)\n", vkres(r), r);
   if (r != VK_SUCCESS) return 2;

   uint32_t n = 0;
   r = vkEnumeratePhysicalDevices(inst, &n, NULL);
   printf("vkEnumeratePhysicalDevices: %s, %u device(s)\n", vkres(r), n);
   if (r != VK_SUCCESS || n == 0) return 3;
   VkPhysicalDevice *devs = calloc(n, sizeof(*devs));
   vkEnumeratePhysicalDevices(inst, &n, devs);

   int rc = 0;
   for (uint32_t i = 0; i < n; i++) {
      VkPhysicalDeviceDriverProperties drv = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES };
      VkPhysicalDeviceProperties2 p = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drv };
      vkGetPhysicalDeviceProperties2(devs[i], &p);
      printf("GPU%u:\n  deviceName    = %s\n  deviceType    = %s\n  deviceID      = 0x%x (vendor 0x%x)\n"
             "  apiVersion    = %u.%u.%u\n  driverName    = %s\n  driverInfo    = %s\n  conformance   = %u.%u.%u.%u\n",
             i, p.properties.deviceName, dev_type(p.properties.deviceType), p.properties.deviceID,
             p.properties.vendorID, VK_VERSION_MAJOR(p.properties.apiVersion),
             VK_VERSION_MINOR(p.properties.apiVersion), VK_VERSION_PATCH(p.properties.apiVersion),
             drv.driverName, drv.driverInfo, drv.conformanceVersion.major, drv.conformanceVersion.minor,
             drv.conformanceVersion.subminor, drv.conformanceVersion.patch);

      VkPhysicalDeviceMemoryProperties mp;
      vkGetPhysicalDeviceMemoryProperties(devs[i], &mp);
      for (uint32_t h = 0; h < mp.memoryHeapCount; h++)
         printf("  heap %u: %llu MiB flags 0x%x%s\n", h, (unsigned long long)(mp.memoryHeaps[h].size >> 20),
                mp.memoryHeaps[h].flags, (mp.memoryHeaps[h].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) ? " DEVICE_LOCAL" : "");
      for (uint32_t t = 0; t < mp.memoryTypeCount; t++) {
         VkMemoryPropertyFlags f = mp.memoryTypes[t].propertyFlags;
         printf("  type %u: heap %u %s%s%s%s\n", t, mp.memoryTypes[t].heapIndex,
                (f & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) ? "DEVICE_LOCAL " : "",
                (f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) ? "HOST_VISIBLE " : "",
                (f & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) ? "HOST_COHERENT " : "",
                (f & VK_MEMORY_PROPERTY_HOST_CACHED_BIT) ? "HOST_CACHED" : "");
      }
      uint32_t qn = 0;
      vkGetPhysicalDeviceQueueFamilyProperties(devs[i], &qn, NULL);
      VkQueueFamilyProperties *qp = calloc(qn, sizeof(*qp));
      vkGetPhysicalDeviceQueueFamilyProperties(devs[i], &qn, qp);
      for (uint32_t q = 0; q < qn; q++)
         printf("  queue family %u: count %u flags 0x%x\n", q, qp[q].queueCount, qp[q].queueFlags);

      float prio = 1.0f;
      VkDeviceQueueCreateInfo qci = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                      .queueFamilyIndex = 0, .queueCount = 1, .pQueuePriorities = &prio };
      VkDeviceCreateInfo dci = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
                                 .queueCreateInfoCount = 1, .pQueueCreateInfos = &qci };
      VkDevice dev = VK_NULL_HANDLE;
      r = vkCreateDevice(devs[i], &dci, NULL, &dev);
      printf("  vkCreateDevice: %s (%d)\n", vkres(r), r);
      if (r == VK_SUCCESS) vkDestroyDevice(dev, NULL);
      else rc = 10;
      free(qp);
   }
   vkDestroyInstance(inst, NULL);
   return rc;
}
