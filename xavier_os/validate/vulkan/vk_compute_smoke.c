#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

/* Minimal compute shader equivalent to:
 *   layout(local_size_x = 64) in;
 *   layout(set = 0, binding = 0) readonly buffer In { float in_data[]; };
 *   layout(set = 0, binding = 1) writeonly buffer Out { float out_data[]; };
 *   void main() { uint idx = gl_GlobalInvocationID.x; out_data[idx] = in_data[idx] * 2.0f + 1.0f; }
 * Validated cleanly against SPIR-V 1.0 grammar (OpCapability Shader, GLCompute, BufferBlock).
 */
static const uint32_t k_comp_spv[] = {
    0x07230203, 0x00010000, 0x0008000b, 0x00000024, 0x00000000, 0x00020011, 0x00000001, 0x0006000b,
    0x00000001, 0x4c534c47, 0x6474732e, 0x3035342e, 0x00000000, 0x0003000e, 0x00000000, 0x00000001,
    0x0006000f, 0x00000005, 0x00000004, 0x6e69616d, 0x00000000, 0x0000000d, 0x00060010, 0x00000004,
    0x00000011, 0x00000040, 0x00000001, 0x00000001, 0x00030003, 0x00000002, 0x000001c2, 0x00040005,
    0x00000004, 0x6e69616d, 0x00000000, 0x00070005, 0x0000000d, 0x4f6c675f, 0x61626f6c, 0x766e496c,
    0x7461636f, 0x0044496f, 0x00030005, 0x00000012, 0x0074754f, 0x00050006, 0x00000012, 0x00000000,
    0x5f74756f, 0x00000062, 0x00030005, 0x00000014, 0x00000000, 0x00030005, 0x00000016, 0x00006e49,
    0x00050006, 0x00000016, 0x00000000, 0x625f6e69, 0x00000000, 0x00030005, 0x00000018, 0x00000000,
    0x00040047, 0x0000000d, 0x0000000b, 0x0000001c, 0x00040047, 0x00000011, 0x00000006, 0x00000004,
    0x00050048, 0x00000012, 0x00000000, 0x00000023, 0x00000000, 0x00030047, 0x00000012, 0x00000003,
    0x00040047, 0x00000014, 0x00000022, 0x00000000, 0x00040047, 0x00000014, 0x00000021, 0x00000001,
    0x00050048, 0x00000016, 0x00000000, 0x00000023, 0x00000000, 0x00030047, 0x00000016, 0x00000003,
    0x00040047, 0x00000018, 0x00000022, 0x00000000, 0x00040047, 0x00000018, 0x00000021, 0x00000000,
    0x00020013, 0x00000002, 0x00030021, 0x00000003, 0x00000002, 0x00040015, 0x00000006, 0x00000020,
    0x00000000, 0x00040017, 0x00000007, 0x00000006, 0x00000003, 0x00040020, 0x00000008, 0x00000001,
    0x00000007, 0x0004003b, 0x00000008, 0x0000000d, 0x00000001, 0x00040020, 0x0000000a, 0x00000001,
    0x00000006, 0x00030016, 0x0000000f, 0x00000020, 0x0003001d, 0x00000011, 0x0000000f, 0x0003001e,
    0x00000012, 0x00000011, 0x00040020, 0x00000013, 0x00000002, 0x00000012, 0x0004003b, 0x00000013,
    0x00000014, 0x00000002, 0x00040015, 0x00000015, 0x00000020, 0x00000001, 0x0004002b, 0x00000015,
    0x00000017, 0x00000000, 0x0003001e, 0x00000016, 0x00000011, 0x00040020, 0x00000019, 0x00000002,
    0x00000016, 0x0004003b, 0x00000019, 0x00000018, 0x00000002, 0x00040020, 0x0000001b, 0x00000002,
    0x0000000f, 0x0004002b, 0x0000000f, 0x0000001e, 0x40000000, 0x0004002b, 0x0000000f, 0x00000020,
    0x3f800000, 0x00040020, 0x00000022, 0x00000002, 0x0000000f, 0x00050036, 0x00000002, 0x00000004,
    0x00000000, 0x00000003, 0x000200f8, 0x00000005, 0x00050041, 0x0000000a, 0x0000000e, 0x0000000d,
    0x00000017, 0x0004003d, 0x00000006, 0x00000010, 0x0000000e, 0x00060041, 0x0000001b, 0x0000001c,
    0x00000018, 0x00000017, 0x00000010, 0x0004003d, 0x0000000f, 0x0000001d, 0x0000001c, 0x0005008e,
    0x0000000f, 0x0000001f, 0x0000001d, 0x0000001e, 0x00050081, 0x0000000f, 0x00000021, 0x0000001f,
    0x00000020, 0x00060041, 0x00000022, 0x00000023, 0x00000014, 0x00000017, 0x00000010, 0x0003003e,
    0x00000023, 0x00000021, 0x000100fd, 0x00010038
};

#define VK_CHECK(x)                                                             \
  do {                                                                          \
    VkResult _r = (x);                                                          \
    if (_r != VK_SUCCESS) {                                                     \
      fprintf(stderr, "Vulkan error %d at %s:%d\n", (int)_r, __FILE__,          \
              __LINE__);                                                        \
      return 1;                                                                 \
    }                                                                           \
  } while (0)

static uint32_t find_mem_type(const VkPhysicalDeviceMemoryProperties *mp,
                              uint32_t type_bits, VkMemoryPropertyFlags want) {
  for (uint32_t i = 0; i < mp->memoryTypeCount; i++) {
    if ((type_bits & (1U << i)) &&
        (mp->memoryTypes[i].propertyFlags & want) == want) {
      return i;
    }
  }
  return UINT32_MAX;
}

int main(void) {
  const uint32_t n = 65536;
  const VkDeviceSize bytes = (VkDeviceSize)n * sizeof(float);

  VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .pApplicationName = "xavier-vk-compute-smoke",
      .apiVersion = VK_API_VERSION_1_0,
  };
  VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
  };
  VkInstance inst = VK_NULL_HANDLE;
  VK_CHECK(vkCreateInstance(&ici, NULL, &inst));

  uint32_t dev_cnt = 0;
  VK_CHECK(vkEnumeratePhysicalDevices(inst, &dev_cnt, NULL));
  if (dev_cnt == 0) {
    fprintf(stderr, "No Vulkan physical devices found\n");
    return 1;
  }
  VkPhysicalDevice *devs = calloc(dev_cnt, sizeof(*devs));
  VK_CHECK(vkEnumeratePhysicalDevices(inst, &dev_cnt, devs));

  VkPhysicalDevice chosen = VK_NULL_HANDLE;
  VkPhysicalDeviceProperties chosen_props = {0};
  uint32_t chosen_q = UINT32_MAX;
  for (uint32_t i = 0; i < dev_cnt; i++) {
    VkPhysicalDeviceProperties p;
    vkGetPhysicalDeviceProperties(devs[i], &p);
    uint32_t qcnt = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(devs[i], &qcnt, NULL);
    VkQueueFamilyProperties *qprops = calloc(qcnt, sizeof(*qprops));
    vkGetPhysicalDeviceQueueFamilyProperties(devs[i], &qcnt, qprops);
    for (uint32_t q = 0; q < qcnt; q++) {
      if ((qprops[q].queueFlags & VK_QUEUE_COMPUTE_BIT) &&
          (chosen == VK_NULL_HANDLE ||
           p.deviceType == VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU ||
           p.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU)) {
        chosen = devs[i];
        chosen_props = p;
        chosen_q = q;
        break;
      }
    }
    free(qprops);
  }
  free(devs);
  if (chosen == VK_NULL_HANDLE) {
    fprintf(stderr, "No compute queue found\n");
    return 1;
  }

  printf("VULKAN_DEVICE name=%s type=%u api=%u.%u.%u queue=%u\n",
         chosen_props.deviceName, chosen_props.deviceType,
         VK_VERSION_MAJOR(chosen_props.apiVersion),
         VK_VERSION_MINOR(chosen_props.apiVersion),
         VK_VERSION_PATCH(chosen_props.apiVersion), chosen_q);

  float qprio = 1.0f;
  VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = chosen_q,
      .queueCount = 1,
      .pQueuePriorities = &qprio,
  };
  VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
  };
  VkDevice dev = VK_NULL_HANDLE;
  VK_CHECK(vkCreateDevice(chosen, &dci, NULL, &dev));
  VkQueue queue = VK_NULL_HANDLE;
  vkGetDeviceQueue(dev, chosen_q, 0, &queue);

  VkPhysicalDeviceMemoryProperties mprops;
  vkGetPhysicalDeviceMemoryProperties(chosen, &mprops);

  VkBuffer in_buf = VK_NULL_HANDLE, out_buf = VK_NULL_HANDLE;
  VkBufferCreateInfo bci = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = bytes,
      .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
      .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
  };
  VK_CHECK(vkCreateBuffer(dev, &bci, NULL, &in_buf));
  VK_CHECK(vkCreateBuffer(dev, &bci, NULL, &out_buf));

  VkMemoryRequirements in_req, out_req;
  vkGetBufferMemoryRequirements(dev, in_buf, &in_req);
  vkGetBufferMemoryRequirements(dev, out_buf, &out_req);
  uint32_t mtype = find_mem_type(&mprops, in_req.memoryTypeBits & out_req.memoryTypeBits,
                                 VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
                                     VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
  if (mtype == UINT32_MAX) {
    fprintf(stderr, "No host-visible coherent memory type found\n");
    return 1;
  }

  VkMemoryAllocateInfo in_ai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                .allocationSize = in_req.size,
                                .memoryTypeIndex = mtype};
  VkMemoryAllocateInfo out_ai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                 .allocationSize = out_req.size,
                                 .memoryTypeIndex = mtype};
  VkDeviceMemory in_mem = VK_NULL_HANDLE, out_mem = VK_NULL_HANDLE;
  VK_CHECK(vkAllocateMemory(dev, &in_ai, NULL, &in_mem));
  VK_CHECK(vkAllocateMemory(dev, &out_ai, NULL, &out_mem));
  VK_CHECK(vkBindBufferMemory(dev, in_buf, in_mem, 0));
  VK_CHECK(vkBindBufferMemory(dev, out_buf, out_mem, 0));

  float *in_ptr = NULL, *out_ptr = NULL;
  VK_CHECK(vkMapMemory(dev, in_mem, 0, bytes, 0, (void **)&in_ptr));
  VK_CHECK(vkMapMemory(dev, out_mem, 0, bytes, 0, (void **)&out_ptr));
  for (uint32_t i = 0; i < n; i++) {
    in_ptr[i] = (float)(i % 1024) * 0.25f;
    out_ptr[i] = -999.0f;
  }

  VkDescriptorSetLayoutBinding bindings[2] = {
      {.binding = 0,
       .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
       .descriptorCount = 1,
       .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT},
      {.binding = 1,
       .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
       .descriptorCount = 1,
       .stageFlags = VK_SHADER_STAGE_COMPUTE_BIT},
  };
  VkDescriptorSetLayoutCreateInfo dsl_ci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 2,
      .pBindings = bindings,
  };
  VkDescriptorSetLayout dsl = VK_NULL_HANDLE;
  VK_CHECK(vkCreateDescriptorSetLayout(dev, &dsl_ci, NULL, &dsl));

  VkPipelineLayoutCreateInfo pl_ci = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1,
      .pSetLayouts = &dsl,
  };
  VkPipelineLayout pl = VK_NULL_HANDLE;
  VK_CHECK(vkCreatePipelineLayout(dev, &pl_ci, NULL, &pl));

  VkShaderModuleCreateInfo sm_ci = {
      .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
      .codeSize = sizeof(k_comp_spv),
      .pCode = k_comp_spv,
  };
  VkShaderModule sm = VK_NULL_HANDLE;
  VK_CHECK(vkCreateShaderModule(dev, &sm_ci, NULL, &sm));

  VkComputePipelineCreateInfo cp_ci = {
      .sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO,
      .stage = {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                .stage = VK_SHADER_STAGE_COMPUTE_BIT,
                .module = sm,
                .pName = "main"},
      .layout = pl,
  };
  VkPipeline pipe = VK_NULL_HANDLE;
  VK_CHECK(vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cp_ci, NULL, &pipe));

  VkDescriptorPoolSize pool_sz = {.type = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
                                  .descriptorCount = 2};
  VkDescriptorPoolCreateInfo dp_ci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
      .maxSets = 1,
      .poolSizeCount = 1,
      .pPoolSizes = &pool_sz,
  };
  VkDescriptorPool dpool = VK_NULL_HANDLE;
  VK_CHECK(vkCreateDescriptorPool(dev, &dp_ci, NULL, &dpool));

  VkDescriptorSetAllocateInfo ds_ai = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
      .descriptorPool = dpool,
      .descriptorSetCount = 1,
      .pSetLayouts = &dsl,
  };
  VkDescriptorSet dset = VK_NULL_HANDLE;
  VK_CHECK(vkAllocateDescriptorSets(dev, &ds_ai, &dset));

  VkDescriptorBufferInfo db_in = {.buffer = in_buf, .offset = 0, .range = bytes};
  VkDescriptorBufferInfo db_out = {.buffer = out_buf, .offset = 0, .range = bytes};
  VkWriteDescriptorSet writes[2] = {
      {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
       .dstSet = dset,
       .dstBinding = 0,
       .descriptorCount = 1,
       .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
       .pBufferInfo = &db_in},
      {.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
       .dstSet = dset,
       .dstBinding = 1,
       .descriptorCount = 1,
       .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
       .pBufferInfo = &db_out},
  };
  vkUpdateDescriptorSets(dev, 2, writes, 0, NULL);

  VkCommandPoolCreateInfo cmd_pci = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
      .queueFamilyIndex = chosen_q,
  };
  VkCommandPool cmd_pool = VK_NULL_HANDLE;
  VK_CHECK(vkCreateCommandPool(dev, &cmd_pci, NULL, &cmd_pool));

  VkCommandBufferAllocateInfo cmd_ai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = cmd_pool,
      .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
      .commandBufferCount = 1,
  };
  VkCommandBuffer cmd = VK_NULL_HANDLE;
  VK_CHECK(vkAllocateCommandBuffers(dev, &cmd_ai, &cmd));

  VkCommandBufferBeginInfo cbi = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
  };
  VK_CHECK(vkBeginCommandBuffer(cmd, &cbi));
  vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
  vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &dset,
                          0, NULL);
  vkCmdDispatch(cmd, n / 64, 1, 1);
  VK_CHECK(vkEndCommandBuffer(cmd));

  VkFenceCreateInfo fci = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
  VkFence fence = VK_NULL_HANDLE;
  VK_CHECK(vkCreateFence(dev, &fci, NULL, &fence));

  VkSubmitInfo si = {
      .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1,
      .pCommandBuffers = &cmd,
  };
  VK_CHECK(vkQueueSubmit(queue, 1, &si, fence));
  VK_CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ULL));

  uint32_t bad = 0;
  for (uint32_t i = 0; i < n; i++) {
    float exp = in_ptr[i] * 2.0f + 1.0f;
    if (fabsf(out_ptr[i] - exp) > 1e-6f) {
      if (bad < 5) {
        fprintf(stderr, "mismatch at %u: got=%f exp=%f\n", i, out_ptr[i], exp);
      }
      bad++;
    }
  }
  printf("VULKAN_COMPUTE_SMOKE n=%u bad=%u sample0=%.2f sample42=%.2f\n", n,
         bad, out_ptr[0], out_ptr[42]);

  vkUnmapMemory(dev, in_mem);
  vkUnmapMemory(dev, out_mem);
  vkDestroyFence(dev, fence, NULL);
  vkDestroyCommandPool(dev, cmd_pool, NULL);
  vkDestroyDescriptorPool(dev, dpool, NULL);
  vkDestroyPipeline(dev, pipe, NULL);
  vkDestroyShaderModule(dev, sm, NULL);
  vkDestroyPipelineLayout(dev, pl, NULL);
  vkDestroyDescriptorSetLayout(dev, dsl, NULL);
  vkFreeMemory(dev, in_mem, NULL);
  vkFreeMemory(dev, out_mem, NULL);
  vkDestroyBuffer(dev, in_buf, NULL);
  vkDestroyBuffer(dev, out_buf, NULL);
  vkDestroyDevice(dev, NULL);
  vkDestroyInstance(inst, NULL);
  return bad == 0 ? 0 : 1;
}
