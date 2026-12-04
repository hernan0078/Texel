// Hardware rendering for libretro cores: the frontend half of RETRO_ENVIRONMENT_SET_HW_RENDER with the
// Vulkan interface, on MoltenVK, presenting into a CAMetalLayer.
//
// How a frame gets to the screen:
//   1. The core asks for a Vulkan context (SET_HW_RENDER) and may hand over a negotiation interface.
//   2. After retro_load_game, texel_hw_context_create makes the instance, lets the core create the
//      device (or creates one itself), builds a swapchain on the layer and calls context_reset.
//   3. Each retro_run the core renders into its own image, passes it to set_image and calls the video
//      callback. texel_hw_present then draws that image onto the next swapchain image and presents it.
//
// Original Texel code, written against libretro.h / libretro_vulkan.h (MIT) and the Vulkan headers.
// Nothing in this file is specific to one core.

#define VK_NO_PROTOTYPES
#define VK_USE_PLATFORM_METAL_EXT
#include <vulkan/vulkan.h>
#include <libretro.h>
#include <libretro_vulkan.h>

#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "TexelHardwareRender.h"
#include "TexelMetalFX.h"
#include "TexelScreenEffectHW.h"
#include "TexelPresentShaders.h"

// MARK: - Logging

static texel_log_sink_t log_sink;

void texel_log_set_sink(texel_log_sink_t sink) { log_sink = sink; }

static void emit(int level, const char *format, va_list arguments) {
    char line[2048];
    vsnprintf(line, sizeof line, format, arguments);
    size_t length = strlen(line);
    while (length > 0 && (line[length - 1] == '\n' || line[length - 1] == '\r')) line[--length] = 0;
    if (log_sink) log_sink(level, line);
    else fprintf(stderr, "[core %d] %s\n", level, line);
}

/// The function handed to cores as retro_log_printf_t.
static void RETRO_CALLCONV core_log(enum retro_log_level level, const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    emit((int)level, format, arguments);
    va_end(arguments);
}

static char last_error[256];

static void note(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    emit(RETRO_LOG_INFO, format, arguments);
    va_end(arguments);
}

static bool fail(const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(last_error, sizeof last_error, format, arguments);
    va_end(arguments);
    if (log_sink) log_sink(RETRO_LOG_ERROR, last_error);
    else fprintf(stderr, "[texel-hw] %s\n", last_error);
    return false;
}

const char *texel_hw_last_error(void) { return last_error; }

// MARK: - Vulkan entry points

// Every Vulkan function this file calls, loaded by name from the driver. The list doubles as the declarations.
#define GLOBAL_FUNCTIONS(X) \
    X(vkCreateInstance) X(vkEnumerateInstanceExtensionProperties)
#define INSTANCE_FUNCTIONS(X) \
    X(vkDestroyInstance) X(vkEnumeratePhysicalDevices) X(vkGetPhysicalDeviceProperties) \
    X(vkGetPhysicalDeviceQueueFamilyProperties) X(vkEnumerateDeviceExtensionProperties) \
    X(vkCreateDevice) X(vkGetDeviceProcAddr) X(vkCreateMetalSurfaceEXT) X(vkDestroySurfaceKHR) \
    X(vkGetPhysicalDeviceSurfaceSupportKHR) X(vkGetPhysicalDeviceSurfaceCapabilitiesKHR) \
    X(vkGetPhysicalDeviceSurfaceFormatsKHR) X(vkGetPhysicalDeviceMemoryProperties)
#define DEVICE_FUNCTIONS(X) \
    X(vkDestroyDevice) X(vkGetDeviceQueue) X(vkDeviceWaitIdle) X(vkQueueWaitIdle) X(vkQueueSubmit) \
    X(vkCreateSwapchainKHR) X(vkDestroySwapchainKHR) X(vkGetSwapchainImagesKHR) X(vkAcquireNextImageKHR) \
    X(vkQueuePresentKHR) X(vkCreateImageView) X(vkDestroyImageView) X(vkCreateRenderPass) \
    X(vkDestroyRenderPass) X(vkCreateFramebuffer) X(vkDestroyFramebuffer) X(vkCreateShaderModule) \
    X(vkDestroyShaderModule) X(vkCreatePipelineLayout) X(vkDestroyPipelineLayout) \
    X(vkCreateGraphicsPipelines) X(vkDestroyPipeline) X(vkCreateDescriptorSetLayout) \
    X(vkDestroyDescriptorSetLayout) X(vkCreateDescriptorPool) X(vkDestroyDescriptorPool) \
    X(vkAllocateDescriptorSets) X(vkUpdateDescriptorSets) X(vkCreateSampler) X(vkDestroySampler) \
    X(vkCreateCommandPool) X(vkDestroyCommandPool) X(vkAllocateCommandBuffers) X(vkBeginCommandBuffer) \
    X(vkEndCommandBuffer) X(vkResetCommandBuffer) X(vkCmdBeginRenderPass) X(vkCmdEndRenderPass) \
    X(vkCmdBindPipeline) X(vkCmdBindDescriptorSets) X(vkCmdSetViewport) X(vkCmdSetScissor) X(vkCmdDraw) \
    X(vkCreateSemaphore) X(vkDestroySemaphore) X(vkCreateFence) X(vkDestroyFence) X(vkWaitForFences) \
    X(vkResetFences) X(vkCreateImage) X(vkDestroyImage) X(vkGetImageMemoryRequirements) X(vkAllocateMemory) \
    X(vkFreeMemory) X(vkBindImageMemory) X(vkCmdClearAttachments) \
    X(vkCreateBuffer) X(vkDestroyBuffer) X(vkGetBufferMemoryRequirements) X(vkBindBufferMemory) \
    X(vkMapMemory) X(vkUnmapMemory) X(vkCmdPipelineBarrier) X(vkCmdCopyImageToBuffer) X(vkCmdBlitImage)

#define DECLARE(name) static PFN_##name name;
GLOBAL_FUNCTIONS(DECLARE)
INSTANCE_FUNCTIONS(DECLARE)
DEVICE_FUNCTIONS(DECLARE)
#undef DECLARE

static void *driver;
static PFN_vkGetInstanceProcAddr get_instance_proc_addr;

bool texel_hw_load_vulkan(const char *library_path) {
    if (driver) return true;
    driver = dlopen(library_path, RTLD_NOW | RTLD_GLOBAL);
    if (!driver) return fail("Vulkan driver did not load: %s", dlerror());
    get_instance_proc_addr = (PFN_vkGetInstanceProcAddr)dlsym(driver, "vkGetInstanceProcAddr");
    if (!get_instance_proc_addr) return fail("Vulkan driver has no vkGetInstanceProcAddr");
#define LOAD(name) name = (PFN_##name)get_instance_proc_addr(VK_NULL_HANDLE, #name);
    GLOBAL_FUNCTIONS(LOAD)
#undef LOAD
    return vkCreateInstance != NULL;
}

// MARK: - State

enum { FRAME_SLOTS = 3, MAX_SWAPCHAIN_IMAGES = 8, MAX_CORE_SEMAPHORES = 8, MAX_CORE_COMMANDS = 8 };

struct frame_slot {
    VkCommandBuffer commands;
    VkFence fence;
    VkSemaphore acquired;
    VkSemaphore rendered;
    VkDescriptorSet descriptors;
    bool submitted;
};

static struct {
    // What the core gave us.
    struct retro_hw_render_callback render;
    bool requested;
    const struct retro_hw_render_context_negotiation_interface_vulkan *negotiation;

    // The context.
    VkInstance instance;
    VkPhysicalDevice gpu;
    VkDevice device;
    VkQueue queue;
    uint32_t queue_family;
    VkSurfaceKHR surface;
    bool core_owns_device_creation;
    char device_name[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];
    pthread_mutex_t queue_lock;
    bool alive;
    struct retro_hw_render_interface_vulkan interface;

    // Presentation.
    VkSwapchainKHR swapchain;
    VkFormat format;
    VkExtent2D extent;
    uint32_t image_count;
    VkImage images[MAX_SWAPCHAIN_IMAGES];
    VkImageView views[MAX_SWAPCHAIN_IMAGES];
    VkFramebuffer framebuffers[MAX_SWAPCHAIN_IMAGES];
    VkRenderPass render_pass;
    VkDescriptorSetLayout set_layout;
    VkPipelineLayout pipeline_layout;
    VkPipeline pipeline;
    VkDescriptorPool descriptor_pool;
    VkSampler sampler;
    VkCommandPool command_pool;
    struct frame_slot slots[FRAME_SLOTS];
    uint32_t slot;

    // Requested by the view, read on the emulation thread.
    volatile uint32_t wanted_width, wanted_height;
    volatile bool resized;

    // The frame the core last set.
    struct retro_vulkan_image image;
    bool has_image;
    VkSemaphore core_semaphores[MAX_CORE_SEMAPHORES];
    uint32_t core_semaphore_count;
    VkCommandBuffer core_commands[MAX_CORE_COMMANDS];
    uint32_t core_command_count;
    VkSemaphore signal_semaphore;

    uint64_t presented;

    // A copy of the picture as shown, made when asked for: save-state thumbnails and screenshots.
    atomic_bool capture_wanted;
    bool can_capture;
    VkBuffer capture_buffer;
    VkDeviceMemory capture_memory;
    VkDeviceSize capture_capacity;
    pthread_mutex_t capture_lock;
    uint8_t *capture_pixels;
    uint32_t capture_width, capture_height;
    uint64_t capture_serial;

    // Ambient glow: the shown picture scaled down on the GPU, collected when its frame slot comes round again.
    atomic_bool ambient_wanted;
    VkImage ambient_image;
    VkDeviceMemory ambient_image_memory;
    VkBuffer ambient_buffer;
    VkDeviceMemory ambient_buffer_memory;
    int ambient_slot; // the frame slot whose commands hold an uncollected copy, or -1
    uint8_t ambient_pixels[TEXEL_HW_AMBIENT_WIDTH * TEXEL_HW_AMBIENT_HEIGHT * 4];
    uint64_t ambient_serial;

    // MetalFX spatial upscaling (TexelMetalFX.m): the core's image is enlarged on the GPU into `upscaled`,
    // which the present pass then samples instead of the core's image.
    atomic_int upscaler_mode;            // texel_hw_set_upscaler; read once per frame
    PFN_vkExportMetalObjectsEXT export_metal;
    bool metal_checked, metalfx_usable;  // looked up once per context
    void *metal_device, *metal_queue;    // id<MTLDevice>, id<MTLCommandQueue> of hw.queue, borrowed from MoltenVK
    unsigned metalfx_logged;             // fallback reasons already logged this context
    bool metalfx_failed;                 // a submit or encode failed: ordinary path for the rest of the context
    VkImage upscaled_image;
    VkDeviceMemory upscaled_memory;
    VkImageView upscaled_view;
    void *upscaled_texture;              // its id<MTLTexture>
    uint32_t upscaled_width, upscaled_height, upscaled_usage;
    VkFormat upscaled_format;
    VkCommandBuffer upscaled_commands;   // one-off layout change of a new upscaled image
    uint64_t upscaled_frames;

    // Screen effects (TexelScreenEffectHW.m): drawn into `upscaled` in MetalFX's place, which they take over.
    atomic_int effect_mode;              // texel_hw_set_screen_effect; TEXEL_EFFECT_*
    _Atomic uint32_t effect_parameters[2]; // float bits
    bool metal_exported;                 // export of the Metal device and queue tried this context
    bool effect_failed;                  // an encode failed: no effect for the rest of the context
} hw = { .queue_lock = PTHREAD_MUTEX_INITIALIZER, .capture_lock = PTHREAD_MUTEX_INITIALIZER, .ambient_slot = -1 };

static void destroy_capture_buffer(void);
static void destroy_ambient(void);
static void destroy_upscaler(void);

bool texel_hw_requested(void) { return hw.requested; }
uint64_t texel_hw_presented_frames(void) { return hw.presented; }
const char *texel_hw_device_name(void) { return hw.device_name; }

void texel_hw_set_drawable_size(uint32_t width, uint32_t height) {
    if (width == 0 || height == 0 || (width == hw.wanted_width && height == hw.wanted_height)) return;
    hw.wanted_width = width;
    hw.wanted_height = height;
    hw.resized = true;
}

bool texel_hw_frame_size(uint32_t *width, uint32_t *height) {
    if (!hw.has_image) return false;
    *width = hw.extent.width;
    *height = hw.extent.height;
    return true;
}

// MARK: - The interface handed to the core

static void RETRO_CALLCONV if_set_image(void *handle, const struct retro_vulkan_image *image, uint32_t count,
                                        const VkSemaphore *semaphores, uint32_t source_queue_family) {
    (void)handle; (void)source_queue_family;
    hw.has_image = image != NULL;
    if (image) hw.image = *image;
    hw.core_semaphore_count = count > MAX_CORE_SEMAPHORES ? MAX_CORE_SEMAPHORES : count;
    for (uint32_t i = 0; i < hw.core_semaphore_count; i++) hw.core_semaphores[i] = semaphores[i];
}

static uint32_t RETRO_CALLCONV if_get_sync_index(void *handle) { (void)handle; return hw.slot; }
static uint32_t RETRO_CALLCONV if_get_sync_index_mask(void *handle) { (void)handle; return (1u << FRAME_SLOTS) - 1; }

static void RETRO_CALLCONV if_set_command_buffers(void *handle, uint32_t count, const VkCommandBuffer *commands) {
    (void)handle;
    hw.core_command_count = count > MAX_CORE_COMMANDS ? MAX_CORE_COMMANDS : count;
    for (uint32_t i = 0; i < hw.core_command_count; i++) hw.core_commands[i] = commands[i];
}

static void RETRO_CALLCONV if_lock_queue(void *handle) { (void)handle; pthread_mutex_lock(&hw.queue_lock); }
static void RETRO_CALLCONV if_unlock_queue(void *handle) { (void)handle; pthread_mutex_unlock(&hw.queue_lock); }

/// The core calls this before it frees an image it has shown: everything submitted so far must be done.
static void RETRO_CALLCONV if_wait_sync_index(void *handle) {
    (void)handle;
    if (!hw.device) return;
    pthread_mutex_lock(&hw.queue_lock);
    vkQueueWaitIdle(hw.queue);
    pthread_mutex_unlock(&hw.queue_lock);
}

static void RETRO_CALLCONV if_set_signal_semaphore(void *handle, VkSemaphore semaphore) {
    (void)handle;
    hw.signal_semaphore = semaphore;
}

static uintptr_t RETRO_CALLCONV no_framebuffer(void) { return 0; }
static retro_proc_address_t RETRO_CALLCONV no_proc_address(const char *symbol) { (void)symbol; return NULL; }

// MARK: - Environment

int texel_hw_environment(unsigned command, void *data) {
    switch (command) {
    case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
        ((struct retro_log_callback *)data)->log = core_log;
        return 1;

    case RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER:
        *(unsigned *)data = driver ? RETRO_HW_CONTEXT_VULKAN : RETRO_HW_CONTEXT_NONE;
        return driver ? 1 : 0;

    case RETRO_ENVIRONMENT_SET_HW_RENDER: {
        struct retro_hw_render_callback *callback = data;
        // Vulkan is the only API on offer: iOS has no OpenGL worth targeting.
        if (!driver || callback->context_type != RETRO_HW_CONTEXT_VULKAN) return 0;
        callback->get_current_framebuffer = no_framebuffer;
        callback->get_proc_address = no_proc_address;
        hw.render = *callback;
        hw.requested = true;
        return 1;
    }

    case RETRO_ENVIRONMENT_GET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_SUPPORT: {
        struct retro_hw_render_context_negotiation_interface *query = data;
        if (query->interface_type != RETRO_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_VULKAN) return 0;
        // Version 1: get_application_info, create_device, destroy_device.
        query->interface_version = 1;
        return 1;
    }

    case RETRO_ENVIRONMENT_SET_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE: {
        const struct retro_hw_render_context_negotiation_interface *base = data;
        if (!base || base->interface_type != RETRO_HW_RENDER_CONTEXT_NEGOTIATION_INTERFACE_VULKAN) return 0;
        hw.negotiation = data;
        return 1;
    }

    case RETRO_ENVIRONMENT_GET_HW_RENDER_INTERFACE:
        if (!hw.alive) return 0;
        *(const struct retro_hw_render_interface **)data = (const struct retro_hw_render_interface *)&hw.interface;
        return 1;

    default:
        return -1;
    }
}

// MARK: - Instance and device

static bool has_extension(const VkExtensionProperties *list, uint32_t count, const char *name) {
    for (uint32_t i = 0; i < count; i++) if (!strcmp(list[i].extensionName, name)) return true;
    return false;
}

static bool create_instance(void) {
    VkExtensionProperties available[128];
    uint32_t available_count = 128;
    vkEnumerateInstanceExtensionProperties(NULL, &available_count, available);

    static const char *const wanted[] = {
        VK_KHR_SURFACE_EXTENSION_NAME, VK_EXT_METAL_SURFACE_EXTENSION_NAME,
        VK_KHR_GET_PHYSICAL_DEVICE_PROPERTIES_2_EXTENSION_NAME, VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME,
        VK_EXT_SWAPCHAIN_COLOR_SPACE_EXTENSION_NAME, VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME,
    };
    const char *enabled[8];
    uint32_t enabled_count = 0;
    bool portability = false;
    for (size_t i = 0; i < sizeof wanted / sizeof *wanted; i++) {
        if (!has_extension(available, available_count, wanted[i])) continue;
        enabled[enabled_count++] = wanted[i];
        if (!strcmp(wanted[i], VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME)) portability = true;
    }

    VkApplicationInfo fallback = {
        .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "Texel", .pEngineName = "Texel",
        .apiVersion = VK_API_VERSION_1_1,
    };
    const VkApplicationInfo *application = NULL;
    if (hw.negotiation && hw.negotiation->get_application_info) application = hw.negotiation->get_application_info();
    if (!application) application = &fallback;

    VkInstanceCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
        .flags = portability ? VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR : 0,
        .pApplicationInfo = application,
        .enabledExtensionCount = enabled_count, .ppEnabledExtensionNames = enabled,
    };
    VkResult result = vkCreateInstance(&info, NULL, &hw.instance);
    if (result != VK_SUCCESS) return fail("vkCreateInstance failed (%d)", result);
#define LOAD(name) name = (PFN_##name)get_instance_proc_addr(hw.instance, #name);
    INSTANCE_FUNCTIONS(LOAD)
#undef LOAD
    return true;
}

/// Creates the device without the core's help, for cores that set no negotiation interface.
static bool create_own_device(void) {
    VkQueueFamilyProperties families[16];
    uint32_t family_count = 16;
    vkGetPhysicalDeviceQueueFamilyProperties(hw.gpu, &family_count, families);
    uint32_t family = UINT32_MAX;
    for (uint32_t i = 0; i < family_count && family == UINT32_MAX; i++) {
        VkBool32 presents = VK_FALSE;
        vkGetPhysicalDeviceSurfaceSupportKHR(hw.gpu, i, hw.surface, &presents);
        if ((families[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) && presents) family = i;
    }
    if (family == UINT32_MAX) return fail("No graphics queue that can present");

    VkExtensionProperties available[256];
    uint32_t available_count = 256;
    vkEnumerateDeviceExtensionProperties(hw.gpu, NULL, &available_count, available);
    const char *enabled[2] = { VK_KHR_SWAPCHAIN_EXTENSION_NAME };
    uint32_t enabled_count = 1;
    if (has_extension(available, available_count, "VK_KHR_portability_subset")) enabled[enabled_count++] = "VK_KHR_portability_subset";

    float priority = 1;
    VkDeviceQueueCreateInfo queue = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = family, .queueCount = 1,
        .pQueuePriorities = &priority,
    };
    VkDeviceCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue,
        .enabledExtensionCount = enabled_count, .ppEnabledExtensionNames = enabled,
    };
    VkResult result = vkCreateDevice(hw.gpu, &info, NULL, &hw.device);
    if (result != VK_SUCCESS) return fail("vkCreateDevice failed (%d)", result);
    PFN_vkGetDeviceQueue get_queue = (PFN_vkGetDeviceQueue)vkGetDeviceProcAddr(hw.device, "vkGetDeviceQueue");
    get_queue(hw.device, family, 0, &hw.queue);
    hw.queue_family = family;
    return true;
}

static bool create_device(void) {
    VkPhysicalDevice gpus[4];
    uint32_t gpu_count = 4;
    vkEnumeratePhysicalDevices(hw.instance, &gpu_count, gpus);
    if (gpu_count == 0) return fail("No Vulkan device");
    hw.gpu = gpus[0];

    hw.core_owns_device_creation = false;
    if (hw.negotiation && hw.negotiation->create_device) {
        static const char *const required[] = { VK_KHR_SWAPCHAIN_EXTENSION_NAME };
        static const VkPhysicalDeviceFeatures features;   // nothing beyond what the core enables for itself
        struct retro_vulkan_context context = { 0 };
        bool created = hw.negotiation->create_device(&context, hw.instance, hw.gpu, hw.surface, get_instance_proc_addr,
                                                     (const char **)required, 1, NULL, 0, &features);
        if (created && context.device) {
            hw.gpu = context.gpu;
            hw.device = context.device;
            hw.queue = context.presentation_queue ? context.presentation_queue : context.queue;
            hw.queue_family = context.presentation_queue ? context.presentation_queue_family_index : context.queue_family_index;
            if (context.presentation_queue && context.presentation_queue != context.queue)
                note("texel-hw: the core gave a separate presentation queue; using it for everything");
            hw.core_owns_device_creation = true;
        } else {
            note("texel-hw: the core's create_device failed; creating a default device");
        }
    }
    if (!hw.device && !create_own_device()) return false;

#define LOAD(name) name = (PFN_##name)vkGetDeviceProcAddr(hw.device, #name);
    DEVICE_FUNCTIONS(LOAD)
#undef LOAD
    VkPhysicalDeviceProperties properties;
    vkGetPhysicalDeviceProperties(hw.gpu, &properties);
    strlcpy(hw.device_name, properties.deviceName, sizeof hw.device_name);
    note("texel-hw: device \"%s\", Vulkan %u.%u.%u, queue family %u, created by %s", properties.deviceName,
         VK_VERSION_MAJOR(properties.apiVersion), VK_VERSION_MINOR(properties.apiVersion),
         VK_VERSION_PATCH(properties.apiVersion), hw.queue_family, hw.core_owns_device_creation ? "the core" : "Texel");
    return true;
}

// MARK: - Swapchain and the pipeline that draws the core's image onto it

static void destroy_swapchain_views(void) {
    for (uint32_t i = 0; i < hw.image_count; i++) {
        if (hw.framebuffers[i]) vkDestroyFramebuffer(hw.device, hw.framebuffers[i], NULL);
        if (hw.views[i]) vkDestroyImageView(hw.device, hw.views[i], NULL);
        hw.framebuffers[i] = VK_NULL_HANDLE;
        hw.views[i] = VK_NULL_HANDLE;
    }
    hw.image_count = 0;
}

static bool create_swapchain(void) {
    VkSurfaceCapabilitiesKHR capabilities;
    if (vkGetPhysicalDeviceSurfaceCapabilitiesKHR(hw.gpu, hw.surface, &capabilities) != VK_SUCCESS)
        return fail("Surface capabilities unavailable");

    VkSurfaceFormatKHR formats[32];
    uint32_t format_count = 32;
    vkGetPhysicalDeviceSurfaceFormatsKHR(hw.gpu, hw.surface, &format_count, formats);
    if (format_count == 0) return fail("Surface has no formats");
    // A UNORM target: cores hand over display-ready colours, so nothing should be re-encoded on the way out.
    VkSurfaceFormatKHR chosen = formats[0];
    for (uint32_t i = 0; i < format_count; i++) {
        if (formats[i].format == VK_FORMAT_B8G8R8A8_UNORM && formats[i].colorSpace == VK_COLOR_SPACE_SRGB_NONLINEAR_KHR) {
            chosen = formats[i];
            break;
        }
    }

    VkExtent2D extent = capabilities.currentExtent;
    if (extent.width == UINT32_MAX || extent.width == 0 || extent.height == 0) {
        extent.width = hw.wanted_width;
        extent.height = hw.wanted_height;
    }
    if (extent.width == 0 || extent.height == 0) return fail("Surface has no size yet");

    uint32_t count = capabilities.minImageCount < 3 ? 3 : capabilities.minImageCount;
    if (capabilities.maxImageCount && count > capabilities.maxImageCount) count = capabilities.maxImageCount;

    VkSwapchainKHR previous = hw.swapchain;
    VkSwapchainCreateInfoKHR info = {
        .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR, .surface = hw.surface, .minImageCount = count,
        .imageFormat = chosen.format, .imageColorSpace = chosen.colorSpace, .imageExtent = extent,
        .imageArrayLayers = 1,
        .imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | (capabilities.supportedUsageFlags & VK_IMAGE_USAGE_TRANSFER_SRC_BIT),
        .imageSharingMode = VK_SHARING_MODE_EXCLUSIVE, .preTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR,
        .compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR, .presentMode = VK_PRESENT_MODE_FIFO_KHR,
        .clipped = VK_TRUE, .oldSwapchain = previous,
    };
    VkResult result = vkCreateSwapchainKHR(hw.device, &info, NULL, &hw.swapchain);
    if (result != VK_SUCCESS) { hw.swapchain = previous; return fail("vkCreateSwapchainKHR failed (%d)", result); }

    destroy_swapchain_views();
    if (previous) vkDestroySwapchainKHR(hw.device, previous, NULL);

    bool format_changed = hw.format != chosen.format;
    hw.format = chosen.format;
    hw.extent = extent;

    if (!hw.render_pass || format_changed) {
        if (hw.pipeline) { vkDestroyPipeline(hw.device, hw.pipeline, NULL); hw.pipeline = VK_NULL_HANDLE; }
        if (hw.render_pass) vkDestroyRenderPass(hw.device, hw.render_pass, NULL);
        VkAttachmentDescription attachment = {
            .format = hw.format, .samples = VK_SAMPLE_COUNT_1_BIT, .loadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .storeOp = VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE, .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
            .finalLayout = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
        };
        VkAttachmentReference reference = { .attachment = 0, .layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        VkSubpassDescription subpass = {
            .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &reference,
        };
        VkSubpassDependency dependency = {
            .srcSubpass = VK_SUBPASS_EXTERNAL, .dstSubpass = 0,
            .srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .dstStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        };
        VkRenderPassCreateInfo pass = {
            .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 1, .pAttachments = &attachment,
            .subpassCount = 1, .pSubpasses = &subpass, .dependencyCount = 1, .pDependencies = &dependency,
        };
        if (vkCreateRenderPass(hw.device, &pass, NULL, &hw.render_pass) != VK_SUCCESS) return fail("Render pass failed");
    }

    VkImage images[MAX_SWAPCHAIN_IMAGES];
    uint32_t image_count = MAX_SWAPCHAIN_IMAGES;
    vkGetSwapchainImagesKHR(hw.device, hw.swapchain, &image_count, images);
    hw.can_capture = (capabilities.supportedUsageFlags & VK_IMAGE_USAGE_TRANSFER_SRC_BIT) != 0;
    for (uint32_t i = 0; i < image_count; i++) {
        hw.images[i] = images[i];
        VkImageViewCreateInfo view = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = images[i], .viewType = VK_IMAGE_VIEW_TYPE_2D,
            .format = hw.format, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
        if (vkCreateImageView(hw.device, &view, NULL, &hw.views[i]) != VK_SUCCESS) return fail("Swapchain view failed");
        VkFramebufferCreateInfo framebuffer = {
            .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = hw.render_pass, .attachmentCount = 1,
            .pAttachments = &hw.views[i], .width = extent.width, .height = extent.height, .layers = 1,
        };
        if (vkCreateFramebuffer(hw.device, &framebuffer, NULL, &hw.framebuffers[i]) != VK_SUCCESS)
            return fail("Framebuffer failed");
        hw.image_count = i + 1;
    }
    note("texel-hw: swapchain %ux%u, %u images, format %d", extent.width, extent.height, hw.image_count, hw.format);
    return true;
}

static bool create_pipeline(void) {
    if (hw.pipeline) return true;
    if (!hw.set_layout) {
        VkDescriptorSetLayoutBinding binding = {
            .binding = 0, .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 1,
            .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT,
        };
        VkDescriptorSetLayoutCreateInfo layout = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &binding,
        };
        if (vkCreateDescriptorSetLayout(hw.device, &layout, NULL, &hw.set_layout) != VK_SUCCESS) return fail("Set layout failed");
        VkPipelineLayoutCreateInfo pipeline_layout = {
            .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, .setLayoutCount = 1, .pSetLayouts = &hw.set_layout,
        };
        if (vkCreatePipelineLayout(hw.device, &pipeline_layout, NULL, &hw.pipeline_layout) != VK_SUCCESS)
            return fail("Pipeline layout failed");
    }

    VkShaderModule vertex, fragment;
    VkShaderModuleCreateInfo module = {
        .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = sizeof texel_present_vert_spv, .pCode = texel_present_vert_spv,
    };
    if (vkCreateShaderModule(hw.device, &module, NULL, &vertex) != VK_SUCCESS) return fail("Vertex shader failed");
    module.codeSize = sizeof texel_present_frag_spv;
    module.pCode = texel_present_frag_spv;
    if (vkCreateShaderModule(hw.device, &module, NULL, &fragment) != VK_SUCCESS) {
        vkDestroyShaderModule(hw.device, vertex, NULL);
        return fail("Fragment shader failed");
    }

    VkPipelineShaderStageCreateInfo stages[2] = {
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vertex, .pName = "main" },
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fragment, .pName = "main" },
    };
    VkPipelineVertexInputStateCreateInfo input = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
    VkPipelineInputAssemblyStateCreateInfo assembly = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
    };
    VkPipelineViewportStateCreateInfo viewport = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .scissorCount = 1,
    };
    VkPipelineRasterizationStateCreateInfo raster = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .polygonMode = VK_POLYGON_MODE_FILL,
        .cullMode = VK_CULL_MODE_NONE, .frontFace = VK_FRONT_FACE_CLOCKWISE, .lineWidth = 1,
    };
    VkPipelineMultisampleStateCreateInfo multisample = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT,
    };
    VkPipelineColorBlendAttachmentState blend_attachment = { .colorWriteMask = 0xF };
    VkPipelineColorBlendStateCreateInfo blend = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &blend_attachment,
    };
    VkDynamicState dynamic_states[2] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo dynamic = {
        .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, .dynamicStateCount = 2, .pDynamicStates = dynamic_states,
    };
    VkGraphicsPipelineCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .stageCount = 2, .pStages = stages,
        .pVertexInputState = &input, .pInputAssemblyState = &assembly, .pViewportState = &viewport,
        .pRasterizationState = &raster, .pMultisampleState = &multisample, .pColorBlendState = &blend,
        .pDynamicState = &dynamic, .layout = hw.pipeline_layout, .renderPass = hw.render_pass,
    };
    VkResult result = vkCreateGraphicsPipelines(hw.device, VK_NULL_HANDLE, 1, &info, NULL, &hw.pipeline);
    vkDestroyShaderModule(hw.device, vertex, NULL);
    vkDestroyShaderModule(hw.device, fragment, NULL);
    return result == VK_SUCCESS ? true : fail("Present pipeline failed (%d)", result);
}

static bool create_frame_resources(void) {
    VkSamplerCreateInfo sampler = {
        .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO, .magFilter = VK_FILTER_LINEAR, .minFilter = VK_FILTER_LINEAR,
        .mipmapMode = VK_SAMPLER_MIPMAP_MODE_NEAREST, .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE, .addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
    };
    if (vkCreateSampler(hw.device, &sampler, NULL, &hw.sampler) != VK_SUCCESS) return fail("Sampler failed");

    VkDescriptorPoolSize size = { .type = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = FRAME_SLOTS };
    VkDescriptorPoolCreateInfo pool = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = FRAME_SLOTS, .poolSizeCount = 1, .pPoolSizes = &size,
    };
    if (vkCreateDescriptorPool(hw.device, &pool, NULL, &hw.descriptor_pool) != VK_SUCCESS) return fail("Descriptor pool failed");

    VkCommandPoolCreateInfo commands = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
        .queueFamilyIndex = hw.queue_family,
    };
    if (vkCreateCommandPool(hw.device, &commands, NULL, &hw.command_pool) != VK_SUCCESS) return fail("Command pool failed");

    for (int i = 0; i < FRAME_SLOTS; i++) {
        struct frame_slot *slot = &hw.slots[i];
        VkCommandBufferAllocateInfo allocate = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = hw.command_pool,
            .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1,
        };
        VkDescriptorSetAllocateInfo sets = {
            .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = hw.descriptor_pool,
            .descriptorSetCount = 1, .pSetLayouts = &hw.set_layout,
        };
        VkSemaphoreCreateInfo semaphore = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
        VkFenceCreateInfo fence = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
        if (vkAllocateCommandBuffers(hw.device, &allocate, &slot->commands) != VK_SUCCESS ||
            vkAllocateDescriptorSets(hw.device, &sets, &slot->descriptors) != VK_SUCCESS ||
            vkCreateSemaphore(hw.device, &semaphore, NULL, &slot->acquired) != VK_SUCCESS ||
            vkCreateSemaphore(hw.device, &semaphore, NULL, &slot->rendered) != VK_SUCCESS ||
            vkCreateFence(hw.device, &fence, NULL, &slot->fence) != VK_SUCCESS)
            return fail("Frame resources failed");
        slot->submitted = false;
    }
    return true;
}

// MARK: - Test pattern

// Stands in for a core: an image owned by this file, filled with four coloured quadrants and handed to
// the presenter the way a core's set_image would. It checks the swapchain, the pipeline and the layer
// when no core can produce a frame (red top left, green top right, blue bottom left, white bottom right).
static struct {
    VkImage image;
    VkDeviceMemory memory;
    VkImageView view;
    VkRenderPass pass;
    VkFramebuffer framebuffer;
    VkCommandBuffer commands;
    VkFence fence;
} pattern;

enum { PATTERN_WIDTH = 640, PATTERN_HEIGHT = 448 };

static void destroy_test_pattern(void) {
    if (pattern.fence) vkDestroyFence(hw.device, pattern.fence, NULL);
    if (pattern.framebuffer) vkDestroyFramebuffer(hw.device, pattern.framebuffer, NULL);
    if (pattern.pass) vkDestroyRenderPass(hw.device, pattern.pass, NULL);
    if (pattern.view) vkDestroyImageView(hw.device, pattern.view, NULL);
    if (pattern.image) vkDestroyImage(hw.device, pattern.image, NULL);
    if (pattern.memory) vkFreeMemory(hw.device, pattern.memory, NULL);
    memset(&pattern, 0, sizeof pattern);
}

static bool create_test_pattern(void) {
    VkImageCreateInfo image = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM,
        .extent = { PATTERN_WIDTH, PATTERN_HEIGHT, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL, .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
    };
    if (vkCreateImage(hw.device, &image, NULL, &pattern.image) != VK_SUCCESS) return fail("Test image failed");
    VkMemoryRequirements needs;
    vkGetImageMemoryRequirements(hw.device, pattern.image, &needs);
    VkPhysicalDeviceMemoryProperties memory;
    vkGetPhysicalDeviceMemoryProperties(hw.gpu, &memory);
    uint32_t type = UINT32_MAX;
    for (uint32_t i = 0; i < memory.memoryTypeCount && type == UINT32_MAX; i++) {
        if ((needs.memoryTypeBits & (1u << i)) && (memory.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)) type = i;
    }
    VkMemoryAllocateInfo allocate = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = needs.size, .memoryTypeIndex = type,
    };
    if (type == UINT32_MAX || vkAllocateMemory(hw.device, &allocate, NULL, &pattern.memory) != VK_SUCCESS ||
        vkBindImageMemory(hw.device, pattern.image, pattern.memory, 0) != VK_SUCCESS) return fail("Test image memory failed");
    VkImageViewCreateInfo view = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = pattern.image, .viewType = VK_IMAGE_VIEW_TYPE_2D,
        .format = image.format, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
    };
    if (vkCreateImageView(hw.device, &view, NULL, &pattern.view) != VK_SUCCESS) return fail("Test view failed");

    VkAttachmentDescription attachment = {
        .format = image.format, .samples = VK_SAMPLE_COUNT_1_BIT, .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
        .storeOp = VK_ATTACHMENT_STORE_OP_STORE, .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE,
        .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE, .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
        .finalLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
    };
    VkAttachmentReference reference = { .attachment = 0, .layout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
    VkSubpassDescription subpass = {
        .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS, .colorAttachmentCount = 1, .pColorAttachments = &reference,
    };
    VkRenderPassCreateInfo pass = {
        .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, .attachmentCount = 1, .pAttachments = &attachment,
        .subpassCount = 1, .pSubpasses = &subpass,
    };
    if (vkCreateRenderPass(hw.device, &pass, NULL, &pattern.pass) != VK_SUCCESS) return fail("Test pass failed");
    VkFramebufferCreateInfo framebuffer = {
        .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO, .renderPass = pattern.pass, .attachmentCount = 1,
        .pAttachments = &pattern.view, .width = PATTERN_WIDTH, .height = PATTERN_HEIGHT, .layers = 1,
    };
    VkCommandBufferAllocateInfo commands = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = hw.command_pool,
        .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1,
    };
    VkFenceCreateInfo fence = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
    if (vkCreateFramebuffer(hw.device, &framebuffer, NULL, &pattern.framebuffer) != VK_SUCCESS ||
        vkAllocateCommandBuffers(hw.device, &commands, &pattern.commands) != VK_SUCCESS ||
        vkCreateFence(hw.device, &fence, NULL, &pattern.fence) != VK_SUCCESS) return fail("Test resources failed");
    return true;
}

bool texel_hw_present_test_pattern(void) {
    if (!hw.alive) return false;
    if (!pattern.image && !create_test_pattern()) { destroy_test_pattern(); return false; }

    vkResetCommandBuffer(pattern.commands, 0);
    VkCommandBufferBeginInfo begin = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    vkBeginCommandBuffer(pattern.commands, &begin);
    VkClearValue black = { .color = { .float32 = { 0, 0, 0, 1 } } };
    VkRenderPassBeginInfo pass = {
        .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = pattern.pass, .framebuffer = pattern.framebuffer,
        .renderArea = { { 0, 0 }, { PATTERN_WIDTH, PATTERN_HEIGHT } }, .clearValueCount = 1, .pClearValues = &black,
    };
    vkCmdBeginRenderPass(pattern.commands, &pass, VK_SUBPASS_CONTENTS_INLINE);
    static const float colours[4][4] = { { 1, 0, 0, 1 }, { 0, 1, 0, 1 }, { 0, 0, 1, 1 }, { 1, 1, 1, 1 } };
    for (int i = 0; i < 4; i++) {
        VkClearAttachment clear = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .colorAttachment = 0 };
        memcpy(clear.clearValue.color.float32, colours[i], sizeof colours[i]);
        VkClearRect area = {
            .rect = { { (i % 2) * PATTERN_WIDTH / 2, (i / 2) * PATTERN_HEIGHT / 2 }, { PATTERN_WIDTH / 2, PATTERN_HEIGHT / 2 } },
            .layerCount = 1,
        };
        vkCmdClearAttachments(pattern.commands, 1, &clear, 1, &area);
    }
    vkCmdEndRenderPass(pattern.commands);
    vkEndCommandBuffer(pattern.commands);

    VkSubmitInfo submit = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &pattern.commands,
    };
    if_lock_queue(&hw);
    VkResult result = vkQueueSubmit(hw.queue, 1, &submit, pattern.fence);
    if_unlock_queue(&hw);
    if (result != VK_SUCCESS) return fail("Test pattern submit failed (%d)", result);
    vkWaitForFences(hw.device, 1, &pattern.fence, VK_TRUE, UINT64_MAX);
    vkResetFences(hw.device, 1, &pattern.fence);

    // From here on it is exactly what a core does each frame.
    struct retro_vulkan_image image = {
        .image_view = pattern.view, .image_layout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
    };
    hw.interface.set_image(hw.interface.handle, &image, 0, NULL, hw.queue_family);
    texel_hw_present();
    return true;
}

// MARK: - Context lifetime

bool texel_hw_context_create(void *metal_layer, uint32_t width, uint32_t height) {
    last_error[0] = 0;
    if (!hw.requested) return fail("The core did not ask for a hardware context");
    if (!driver) return fail("No Vulkan driver loaded");
    hw.wanted_width = width;
    hw.wanted_height = height;
    hw.resized = false;

    if (!create_instance()) return false;
    VkMetalSurfaceCreateInfoEXT surface = { .sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT, .pLayer = metal_layer };
    VkResult result = vkCreateMetalSurfaceEXT(hw.instance, &surface, NULL, &hw.surface);
    if (result != VK_SUCCESS) return fail("vkCreateMetalSurfaceEXT failed (%d)", result);
    if (!create_device()) return false;

    VkBool32 presents = VK_FALSE;
    vkGetPhysicalDeviceSurfaceSupportKHR(hw.gpu, hw.queue_family, hw.surface, &presents);
    if (!presents) return fail("The core's queue cannot present to the screen");

    if (!create_swapchain() || !create_pipeline() || !create_frame_resources()) return false;

    hw.interface = (struct retro_hw_render_interface_vulkan){
        .interface_type = RETRO_HW_RENDER_INTERFACE_VULKAN, .interface_version = RETRO_HW_RENDER_INTERFACE_VULKAN_VERSION,
        .handle = &hw, .instance = hw.instance, .gpu = hw.gpu, .device = hw.device,
        .get_device_proc_addr = vkGetDeviceProcAddr, .get_instance_proc_addr = get_instance_proc_addr,
        .queue = hw.queue, .queue_index = hw.queue_family,
        .set_image = if_set_image, .get_sync_index = if_get_sync_index, .get_sync_index_mask = if_get_sync_index_mask,
        .set_command_buffers = if_set_command_buffers, .wait_sync_index = if_wait_sync_index,
        .lock_queue = if_lock_queue, .unlock_queue = if_unlock_queue, .set_signal_semaphore = if_set_signal_semaphore,
    };
    hw.alive = true;
    hw.presented = 0;
    hw.slot = 0;
    if (hw.render.context_reset) hw.render.context_reset();
    note("texel-hw: context ready");
    return true;
}

void texel_hw_notify_context_destroy(void) {
    if (hw.alive && hw.render.context_destroy) hw.render.context_destroy();
    hw.alive = false;
}

void texel_hw_context_destroy(void) {
    texel_hw_notify_context_destroy();
    hw.has_image = false;
    atomic_store(&hw.capture_wanted, false);
    pthread_mutex_lock(&hw.capture_lock);
    free(hw.capture_pixels);
    hw.capture_pixels = NULL;
    hw.capture_width = hw.capture_height = 0;
    hw.capture_serial = 0;
    hw.ambient_serial = 0;
    pthread_mutex_unlock(&hw.capture_lock);
    atomic_store(&hw.ambient_wanted, false);
    hw.ambient_slot = -1;

    if (hw.device) {
        pthread_mutex_lock(&hw.queue_lock);
        vkDeviceWaitIdle(hw.device);
        pthread_mutex_unlock(&hw.queue_lock);
        destroy_test_pattern();
        destroy_capture_buffer();
        destroy_ambient();
        destroy_upscaler();

        for (int i = 0; i < FRAME_SLOTS; i++) {
            struct frame_slot *slot = &hw.slots[i];
            if (slot->fence) vkDestroyFence(hw.device, slot->fence, NULL);
            if (slot->acquired) vkDestroySemaphore(hw.device, slot->acquired, NULL);
            if (slot->rendered) vkDestroySemaphore(hw.device, slot->rendered, NULL);
            *slot = (struct frame_slot){ 0 };
        }
        if (hw.command_pool) vkDestroyCommandPool(hw.device, hw.command_pool, NULL);
        if (hw.descriptor_pool) vkDestroyDescriptorPool(hw.device, hw.descriptor_pool, NULL);
        if (hw.sampler) vkDestroySampler(hw.device, hw.sampler, NULL);
        if (hw.pipeline) vkDestroyPipeline(hw.device, hw.pipeline, NULL);
        if (hw.pipeline_layout) vkDestroyPipelineLayout(hw.device, hw.pipeline_layout, NULL);
        if (hw.set_layout) vkDestroyDescriptorSetLayout(hw.device, hw.set_layout, NULL);
        destroy_swapchain_views();
        if (hw.render_pass) vkDestroyRenderPass(hw.device, hw.render_pass, NULL);
        if (hw.swapchain) vkDestroySwapchainKHR(hw.device, hw.swapchain, NULL);
        // The device is the frontend's to destroy even when the core created it; the core gets a last
        // word first, for anything of its own that hangs off it.
        if (hw.core_owns_device_creation && hw.negotiation && hw.negotiation->destroy_device) hw.negotiation->destroy_device();
        vkDestroyDevice(hw.device, NULL);
    }
    if (hw.instance) {
        if (hw.surface) vkDestroySurfaceKHR(hw.instance, hw.surface, NULL);
        vkDestroyInstance(hw.instance, NULL);
    }
    hw.command_pool = VK_NULL_HANDLE; hw.descriptor_pool = VK_NULL_HANDLE; hw.sampler = VK_NULL_HANDLE;
    hw.pipeline = VK_NULL_HANDLE; hw.pipeline_layout = VK_NULL_HANDLE; hw.set_layout = VK_NULL_HANDLE;
    hw.render_pass = VK_NULL_HANDLE; hw.swapchain = VK_NULL_HANDLE; hw.device = VK_NULL_HANDLE;
    hw.surface = VK_NULL_HANDLE; hw.instance = VK_NULL_HANDLE; hw.queue = VK_NULL_HANDLE;
    hw.format = VK_FORMAT_UNDEFINED;
    hw.core_semaphore_count = 0; hw.core_command_count = 0; hw.signal_semaphore = VK_NULL_HANDLE;
}

void texel_hw_reset(void) {
    hw.requested = false;
    hw.negotiation = NULL;
    memset(&hw.render, 0, sizeof hw.render);
}

// MARK: - Presenting

void texel_hw_request_capture(void) { atomic_store(&hw.capture_wanted, true); }

uint64_t texel_hw_copy_capture(uint8_t *destination, size_t capacity, uint32_t *width, uint32_t *height) {
    pthread_mutex_lock(&hw.capture_lock);
    uint64_t serial = 0;
    size_t size = (size_t)hw.capture_width * hw.capture_height * 4;
    if (hw.capture_pixels && size > 0) {
        *width = hw.capture_width;
        *height = hw.capture_height;
        serial = hw.capture_serial;
        if (destination) {
            if (capacity >= size) memcpy(destination, hw.capture_pixels, size);
            else serial = 0;
        }
    }
    pthread_mutex_unlock(&hw.capture_lock);
    return serial;
}

void texel_hw_request_ambient(void) { atomic_store(&hw.ambient_wanted, true); }

uint64_t texel_hw_copy_ambient(uint8_t *destination, size_t capacity) {
    if (!destination || capacity < sizeof hw.ambient_pixels) return 0;
    pthread_mutex_lock(&hw.capture_lock);
    uint64_t serial = hw.ambient_serial;
    if (serial) memcpy(destination, hw.ambient_pixels, sizeof hw.ambient_pixels);
    pthread_mutex_unlock(&hw.capture_lock);
    return serial;
}

static void destroy_ambient(void) {
    if (hw.ambient_image) vkDestroyImage(hw.device, hw.ambient_image, NULL);
    if (hw.ambient_image_memory) vkFreeMemory(hw.device, hw.ambient_image_memory, NULL);
    if (hw.ambient_buffer) vkDestroyBuffer(hw.device, hw.ambient_buffer, NULL);
    if (hw.ambient_buffer_memory) vkFreeMemory(hw.device, hw.ambient_buffer_memory, NULL);
    hw.ambient_image = VK_NULL_HANDLE;
    hw.ambient_image_memory = VK_NULL_HANDLE;
    hw.ambient_buffer = VK_NULL_HANDLE;
    hw.ambient_buffer_memory = VK_NULL_HANDLE;
}

static uint32_t memory_type(uint32_t allowed, VkMemoryPropertyFlags wanted) {
    VkPhysicalDeviceMemoryProperties memory;
    vkGetPhysicalDeviceMemoryProperties(hw.gpu, &memory);
    for (uint32_t i = 0; i < memory.memoryTypeCount; i++) {
        if ((allowed & (1u << i)) && (memory.memoryTypes[i].propertyFlags & wanted) == wanted) return i;
    }
    return UINT32_MAX;
}

/// The small GPU image the picture is scaled into, and the CPU-readable buffer it is copied to.
static bool ensure_ambient(void) {
    if (hw.ambient_image && hw.ambient_buffer) return true;
    destroy_ambient();
    VkImageCreateInfo image = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_B8G8R8A8_UNORM,
        .extent = { TEXEL_HW_AMBIENT_WIDTH, TEXEL_HW_AMBIENT_HEIGHT, 1 }, .mipLevels = 1, .arrayLayers = 1,
        .samples = VK_SAMPLE_COUNT_1_BIT, .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE, .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    VkMemoryRequirements needs;
    if (vkCreateImage(hw.device, &image, NULL, &hw.ambient_image) != VK_SUCCESS) goto failed;
    vkGetImageMemoryRequirements(hw.device, hw.ambient_image, &needs);
    uint32_t type = memory_type(needs.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    if (type == UINT32_MAX) type = memory_type(needs.memoryTypeBits, 0);
    VkMemoryAllocateInfo allocate = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = needs.size, .memoryTypeIndex = type };
    if (type == UINT32_MAX || vkAllocateMemory(hw.device, &allocate, NULL, &hw.ambient_image_memory) != VK_SUCCESS ||
        vkBindImageMemory(hw.device, hw.ambient_image, hw.ambient_image_memory, 0) != VK_SUCCESS) goto failed;

    VkBufferCreateInfo buffer = {
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = sizeof hw.ambient_pixels,
        .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT, .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };
    if (vkCreateBuffer(hw.device, &buffer, NULL, &hw.ambient_buffer) != VK_SUCCESS) goto failed;
    vkGetBufferMemoryRequirements(hw.device, hw.ambient_buffer, &needs);
    type = memory_type(needs.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    allocate.allocationSize = needs.size;
    allocate.memoryTypeIndex = type;
    if (type == UINT32_MAX || vkAllocateMemory(hw.device, &allocate, NULL, &hw.ambient_buffer_memory) != VK_SUCCESS ||
        vkBindBufferMemory(hw.device, hw.ambient_buffer, hw.ambient_buffer_memory, 0) != VK_SUCCESS) goto failed;
    return true;
failed:
    destroy_ambient();
    return false;
}

/// Called once the frame slot that recorded the copy has finished on the GPU.
static void collect_ambient(void) {
    hw.ambient_slot = -1;
    void *mapped = NULL;
    if (vkMapMemory(hw.device, hw.ambient_buffer_memory, 0, sizeof hw.ambient_pixels, 0, &mapped) != VK_SUCCESS) return;
    pthread_mutex_lock(&hw.capture_lock);
    memcpy(hw.ambient_pixels, mapped, sizeof hw.ambient_pixels);
    hw.ambient_serial++;
    pthread_mutex_unlock(&hw.capture_lock);
    vkUnmapMemory(hw.device, hw.ambient_buffer_memory);
}

static void destroy_capture_buffer(void) {
    if (hw.capture_buffer) vkDestroyBuffer(hw.device, hw.capture_buffer, NULL);
    if (hw.capture_memory) vkFreeMemory(hw.device, hw.capture_memory, NULL);
    hw.capture_buffer = VK_NULL_HANDLE;
    hw.capture_memory = VK_NULL_HANDLE;
    hw.capture_capacity = 0;
}

/// A CPU-readable buffer large enough for one swapchain image.
static bool ensure_capture_buffer(void) {
    VkDeviceSize size = (VkDeviceSize)hw.extent.width * hw.extent.height * 4;
    if (hw.capture_buffer && hw.capture_capacity >= size) return true;
    destroy_capture_buffer();
    VkBufferCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT,
        .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    };
    if (vkCreateBuffer(hw.device, &info, NULL, &hw.capture_buffer) != VK_SUCCESS) return false;
    VkMemoryRequirements needs;
    vkGetBufferMemoryRequirements(hw.device, hw.capture_buffer, &needs);
    VkPhysicalDeviceMemoryProperties memory;
    vkGetPhysicalDeviceMemoryProperties(hw.gpu, &memory);
    const VkMemoryPropertyFlags wanted = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    uint32_t type = UINT32_MAX;
    for (uint32_t i = 0; i < memory.memoryTypeCount && type == UINT32_MAX; i++) {
        if ((needs.memoryTypeBits & (1u << i)) && (memory.memoryTypes[i].propertyFlags & wanted) == wanted) type = i;
    }
    VkMemoryAllocateInfo allocate = {
        .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = needs.size, .memoryTypeIndex = type,
    };
    if (type == UINT32_MAX || vkAllocateMemory(hw.device, &allocate, NULL, &hw.capture_memory) != VK_SUCCESS ||
        vkBindBufferMemory(hw.device, hw.capture_buffer, hw.capture_memory, 0) != VK_SUCCESS) {
        destroy_capture_buffer();
        return false;
    }
    hw.capture_capacity = size;
    return true;
}

static void swapchain_barrier(VkCommandBuffer commands, VkImage image, VkImageLayout from, VkImageLayout to,
                              VkAccessFlags source, VkAccessFlags destination) {
    VkImageMemoryBarrier barrier = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .srcAccessMask = source, .dstAccessMask = destination,
        .oldLayout = from, .newLayout = to, .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED, .image = image,
        .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
    };
    vkCmdPipelineBarrier(commands, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0,
                         0, NULL, 0, NULL, 1, &barrier);
}

// MARK: - MetalFX spatial upscaling
//
// When on, each frame goes:
//   1. the core's command buffers (and its semaphores) are submitted on their own;
//   2. a Metal command buffer with the MetalFX spatial scaler is committed on the same MTLCommandQueue that
//      MoltenVK uses for hw.queue. Metal runs a queue's command buffers in order and tracks hazards on
//      MoltenVK's textures, so the scaler reads the finished picture and finishes before step 3 reads its output;
//   3. the ordinary present pass samples the upscaled image instead of the core's.
// Any problem (no MetalFX on this GPU, an image MoltenVK cannot export, a format the scaler refuses, an
// output not at least 1.25x the input) leaves that frame on the ordinary path, and the reason is logged once.

enum {
    MFX_LOG_UNSUPPORTED = 1 << 0, MFX_LOG_EXPORT = 1 << 1, MFX_LOG_INPUT = 1 << 2, MFX_LOG_UNTRACKED = 1 << 3,
    MFX_LOG_RATIO = 1 << 4, MFX_LOG_BUILD = 1 << 5, MFX_LOG_OUTPUT = 1 << 6, MFX_LOG_SUBMIT = 1 << 7, MFX_LOG_EFFECT = 1 << 8,
};

// MTLPixelFormat and MTLTextureUsage values, which this C file cannot include.
enum { MTL_RGBA8_UNORM = 70, MTL_RGBA8_UNORM_SRGB = 71 };
enum { MTL_USAGE_SHADER_READ = 1, MTL_USAGE_SHADER_WRITE = 2, MTL_USAGE_RENDER_TARGET = 4, MTL_USAGE_PIXEL_FORMAT_VIEW = 0x10 };

static void metalfx_note_once(unsigned reason, const char *format, ...) {
    if (hw.metalfx_logged & reason) return;
    hw.metalfx_logged |= reason;
    char line[256];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(line, sizeof line, format, arguments);
    va_end(arguments);
    note("texel-hw: MetalFX %s", line);
}

void texel_hw_set_upscaler(int mode) { atomic_store(&hw.upscaler_mode, mode); }

/// The largest enlargement the scaler is asked for on either axis; beyond it the present pass stretches the
/// scaler's output the rest of the way. TEXEL_METALFX_MAX_SCALE overrides it (0 means up to the drawable).
static double metalfx_max_scale(void) {
    static double scale = -1;
    if (scale < 0) {
        const char *value = getenv("TEXEL_METALFX_MAX_SCALE");
        scale = value ? atof(value) : 0;
        if (scale < 0) scale = 0;
    }
    return scale;
}

static void destroy_upscaled_image(void) {
    if (hw.upscaled_view) vkDestroyImageView(hw.device, hw.upscaled_view, NULL);
    if (hw.upscaled_image) vkDestroyImage(hw.device, hw.upscaled_image, NULL);
    if (hw.upscaled_memory) vkFreeMemory(hw.device, hw.upscaled_memory, NULL);
    hw.upscaled_view = VK_NULL_HANDLE;
    hw.upscaled_image = VK_NULL_HANDLE;
    hw.upscaled_memory = VK_NULL_HANDLE;
    hw.upscaled_texture = NULL;
    hw.upscaled_width = hw.upscaled_height = hw.upscaled_usage = 0;
    hw.upscaled_format = VK_FORMAT_UNDEFINED;
}

/// Everything MetalFX holds for this context. The device must be idle.
static void destroy_upscaler(void) {
    destroy_upscaled_image();
    hw.upscaled_commands = VK_NULL_HANDLE; // freed with the command pool
    texel_mfx_reset();
    hw.metal_checked = hw.metalfx_usable = hw.metalfx_failed = false;
    hw.metal_exported = hw.effect_failed = false;
    texel_effect_reset();
    hw.metal_device = hw.metal_queue = NULL;
    hw.export_metal = NULL;
    hw.metalfx_logged = 0;
    hw.upscaled_frames = 0;
}

static void wait_queue_idle(void) {
    pthread_mutex_lock(&hw.queue_lock);
    vkQueueWaitIdle(hw.queue);
    pthread_mutex_unlock(&hw.queue_lock);
}

/// The MTLDevice and the MTLCommandQueue behind hw.queue, once per context.
static bool metal_objects_ready(void) {
    if (hw.metal_exported) return hw.metal_device && hw.metal_queue;
    hw.metal_exported = true;
    hw.export_metal = (PFN_vkExportMetalObjectsEXT)vkGetDeviceProcAddr(hw.device, "vkExportMetalObjectsEXT");
    if (!hw.export_metal) hw.export_metal = (PFN_vkExportMetalObjectsEXT)dlsym(driver, "vkExportMetalObjectsEXT");
    if (!hw.export_metal) { metalfx_note_once(MFX_LOG_EXPORT, "off: the Vulkan driver has no vkExportMetalObjectsEXT"); return false; }
    VkExportMetalCommandQueueInfoEXT queue = {
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_COMMAND_QUEUE_INFO_EXT, .queue = hw.queue,
    };
    VkExportMetalDeviceInfoEXT device = { .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT, .pNext = &queue };
    VkExportMetalObjectsInfoEXT objects = { .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, .pNext = &device };
    hw.export_metal(hw.device, &objects);
    hw.metal_device = device.mtlDevice;
    hw.metal_queue = queue.mtlCommandQueue;
    if (!hw.metal_device || !hw.metal_queue) {
        metalfx_note_once(MFX_LOG_EXPORT, "off: MoltenVK did not export the Metal device and queue");
        hw.metal_device = hw.metal_queue = NULL;
        return false;
    }
    return true;
}

/// Metal objects, and a GPU with MetalFX spatial scaling.
static bool metalfx_ready(void) {
    if (hw.metal_checked) return hw.metalfx_usable;
    hw.metal_checked = true;
    if (!metal_objects_ready()) return false;
    if (!texel_mfx_available(hw.metal_device)) {
        metalfx_note_once(MFX_LOG_UNSUPPORTED, "off: this GPU has no MetalFX spatial scaler");
        return false;
    }
    hw.metalfx_usable = true;
    return true;
}

static void *export_texture(VkImageView view, VkImage image) {
    VkExportMetalTextureInfoEXT texture = {
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT, .image = view ? VK_NULL_HANDLE : image, .imageView = view,
        .plane = VK_IMAGE_ASPECT_PLANE_0_BIT,
    };
    VkExportMetalObjectsInfoEXT objects = { .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, .pNext = &texture };
    hw.export_metal(hw.device, &objects);
    return texture.mtlTexture;
}

/// The image the scaler writes, at the scaler's output size, kept in VK_IMAGE_LAYOUT_GENERAL.
static bool ensure_upscaled_image(uint32_t width, uint32_t height, VkFormat format, uint32_t metal_usage) {
    if (hw.upscaled_image && hw.upscaled_width == width && hw.upscaled_height == height && hw.upscaled_format == format &&
        hw.upscaled_usage == metal_usage) return true;
    if (hw.upscaled_image) { wait_queue_idle(); destroy_upscaled_image(); }

    VkImageUsageFlags usage = VK_IMAGE_USAGE_SAMPLED_BIT;
    if (metal_usage & MTL_USAGE_SHADER_WRITE) usage |= VK_IMAGE_USAGE_STORAGE_BIT;
    if (metal_usage & MTL_USAGE_RENDER_TARGET) usage |= VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT;
    VkImageCreateInfo image = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = format,
        .flags = (metal_usage & MTL_USAGE_PIXEL_FORMAT_VIEW) ? VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT : 0,
        .extent = { width, height, 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL, .usage = usage, .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
    };
    VkResult result = vkCreateImage(hw.device, &image, NULL, &hw.upscaled_image);
    if (result != VK_SUCCESS) { hw.upscaled_image = VK_NULL_HANDLE; return fail("MetalFX output image failed (%d)", result); }
    VkMemoryRequirements needs;
    vkGetImageMemoryRequirements(hw.device, hw.upscaled_image, &needs);
    uint32_t type = memory_type(needs.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    VkMemoryAllocateInfo allocate = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = needs.size, .memoryTypeIndex = type };
    VkImageViewCreateInfo view = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = hw.upscaled_image, .viewType = VK_IMAGE_VIEW_TYPE_2D,
        .format = format, .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
    };
    if (type == UINT32_MAX || vkAllocateMemory(hw.device, &allocate, NULL, &hw.upscaled_memory) != VK_SUCCESS ||
        vkBindImageMemory(hw.device, hw.upscaled_image, hw.upscaled_memory, 0) != VK_SUCCESS ||
        vkCreateImageView(hw.device, &view, NULL, &hw.upscaled_view) != VK_SUCCESS) {
        destroy_upscaled_image();
        return fail("MetalFX output memory failed");
    }

    // UNDEFINED -> GENERAL once; the scaler writes it and the present pass samples it in that layout.
    if (!hw.upscaled_commands) {
        VkCommandBufferAllocateInfo commands = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = hw.command_pool,
            .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1,
        };
        if (vkAllocateCommandBuffers(hw.device, &commands, &hw.upscaled_commands) != VK_SUCCESS) {
            hw.upscaled_commands = VK_NULL_HANDLE;
            destroy_upscaled_image();
            return fail("MetalFX command buffer failed");
        }
    }
    vkResetCommandBuffer(hw.upscaled_commands, 0);
    VkCommandBufferBeginInfo begin = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    vkBeginCommandBuffer(hw.upscaled_commands, &begin);
    swapchain_barrier(hw.upscaled_commands, hw.upscaled_image, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_GENERAL, 0,
                      VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT);
    vkEndCommandBuffer(hw.upscaled_commands);
    VkSubmitInfo submit = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &hw.upscaled_commands,
    };
    pthread_mutex_lock(&hw.queue_lock);
    result = vkQueueSubmit(hw.queue, 1, &submit, VK_NULL_HANDLE);
    if (result == VK_SUCCESS) vkQueueWaitIdle(hw.queue);
    pthread_mutex_unlock(&hw.queue_lock);
    if (result != VK_SUCCESS) { destroy_upscaled_image(); return fail("MetalFX layout change failed (%d)", result); }

    hw.upscaled_texture = export_texture(hw.upscaled_view, VK_NULL_HANDLE);
    struct texel_mfx_texture_info info;
    if (!hw.upscaled_texture || !texel_mfx_texture_info(hw.upscaled_texture, &info)) {
        destroy_upscaled_image();
        return fail("MetalFX output image has no Metal texture");
    }
    if ((info.usage & metal_usage) != metal_usage || !info.tracked || !info.is_2d) {
        metalfx_note_once(MFX_LOG_OUTPUT, "off: output texture usage 0x%x (scaler needs 0x%x), tracked %d, 2D %d",
                          info.usage, metal_usage, info.tracked, info.is_2d);
        destroy_upscaled_image();
        return false;
    }
    hw.upscaled_width = width;
    hw.upscaled_height = height;
    hw.upscaled_format = format;
    hw.upscaled_usage = metal_usage;
    return true;
}

/// Gets this frame's scaler and textures ready. False means: present the core's image the ordinary way.
static bool prepare_upscale(void **scaler, void **input) {
    int mode = atomic_load_explicit(&hw.upscaler_mode, memory_order_relaxed);
    if (mode != 1 || hw.metalfx_failed) {
        if (hw.upscaled_image) { wait_queue_idle(); destroy_upscaled_image(); }
        return false;
    }
    if (!metalfx_ready() || !hw.image.image_view) return false;

    *input = export_texture(hw.image.image_view, hw.image.create_info.image);
    struct texel_mfx_texture_info in;
    if (!*input || !texel_mfx_texture_info(*input, &in) || in.width == 0 || in.height == 0) {
        metalfx_note_once(MFX_LOG_INPUT, "skipped: the core's image has no Metal texture");
        return false;
    }
    if ((!in.is_2d && !in.is_2d_array) || !(in.usage & MTL_USAGE_SHADER_READ)) {
        metalfx_note_once(MFX_LOG_INPUT, "skipped: the core's image is not a readable 2D texture (usage 0x%x)", in.usage);
        return false;
    }
    if (!in.tracked) {
        metalfx_note_once(MFX_LOG_UNTRACKED, "skipped: the core's texture is not hazard-tracked, so ordering is not guaranteed");
        return false;
    }

    // Up to the drawable, or to the largest enlargement allowed; never for a small enlargement.
    uint32_t width = hw.extent.width, height = hw.extent.height;
    double ratio_x = (double)width / in.width, ratio_y = (double)height / in.height;
    if (ratio_x < 1.25 || ratio_y < 1.25) {
        metalfx_note_once(MFX_LOG_RATIO, "skipped: %ux%u -> %ux%u is less than 1.25x", in.width, in.height, width, height);
        return false;
    }
    double cap = metalfx_max_scale();
    if (cap >= 1.25 && (ratio_x > cap || ratio_y > cap)) {
        double shrink = fmin(cap / ratio_x, cap / ratio_y);
        width = (uint32_t)(width * shrink + 0.5);
        height = (uint32_t)(height * shrink + 0.5);
    }

    VkFormat format = in.srgb ? VK_FORMAT_R8G8B8A8_SRGB : VK_FORMAT_R8G8B8A8_UNORM;
    uint32_t metal_format = in.srgb ? MTL_RGBA8_UNORM_SRGB : MTL_RGBA8_UNORM;
    bool failed = false;
    *scaler = texel_mfx_scaler(hw.metal_device, in.width, in.height, in.pixel_format, width, height, metal_format, in.srgb, &failed);
    if (failed) {
        metalfx_note_once(MFX_LOG_BUILD, "skipped: no scaler for %ux%u (format %u) -> %ux%u", in.width, in.height,
                          in.pixel_format, width, height);
        return false;
    }
    if (!*scaler) return false; // still building
    if (!ensure_upscaled_image(width, height, format, texel_mfx_output_usage(*scaler) | MTL_USAGE_SHADER_READ)) {
        metalfx_note_once(MFX_LOG_OUTPUT, "skipped: %s", last_error);
        return false;
    }
    static uint32_t noted[4];
    if (noted[0] != in.width || noted[1] != in.height || noted[2] != width || noted[3] != height) {
        noted[0] = in.width; noted[1] = in.height; noted[2] = width; noted[3] = height;
        note("texel-hw: MetalFX spatial on: %ux%u (format %u) -> %ux%u, drawable %ux%u", in.width, in.height,
             in.pixel_format, width, height, hw.extent.width, hw.extent.height);
    }
    return true;
}

bool texel_hw_upscaler_active(void) { return hw.upscaled_image && hw.upscaled_frames > 0; }

void texel_hw_set_screen_effect(int effect, float parameter0, float parameter1) {
    uint32_t bits[2];
    memcpy(&bits[0], &parameter0, sizeof bits[0]);
    memcpy(&bits[1], &parameter1, sizeof bits[1]);
    atomic_store(&hw.effect_parameters[0], bits[0]);
    atomic_store(&hw.effect_parameters[1], bits[1]);
    atomic_store(&hw.effect_mode, effect);
}

/// Gets this frame's screen effect ready: the core's image as a Metal texture and an output image the size of the
/// drawable. False means no effect this frame (MetalFX may still upscale).
static bool prepare_effect(int effect, void **input) {
    if (effect == TEXEL_EFFECT_NONE || hw.effect_failed) return false;
    if (!metal_objects_ready() || !hw.image.image_view) return false;
    *input = export_texture(hw.image.image_view, hw.image.create_info.image);
    struct texel_mfx_texture_info in;
    if (!*input || !texel_mfx_texture_info(*input, &in) || in.width == 0 || in.height == 0 ||
        (!in.is_2d && !in.is_2d_array) || !(in.usage & MTL_USAGE_SHADER_READ) || !in.tracked) {
        metalfx_note_once(MFX_LOG_EFFECT, "screen effect skipped: the core's image is not a tracked, readable 2D texture");
        return false;
    }
    if (!ensure_upscaled_image(hw.extent.width, hw.extent.height, VK_FORMAT_R8G8B8A8_UNORM,
                               MTL_USAGE_RENDER_TARGET | MTL_USAGE_SHADER_READ)) {
        metalfx_note_once(MFX_LOG_EFFECT, "screen effect skipped: %s", last_error);
        return false;
    }
    return true;
}

void texel_hw_present(void) {
    if (!hw.alive || !hw.has_image || !hw.swapchain) return;

    if (hw.resized) {
        hw.resized = false;
        pthread_mutex_lock(&hw.queue_lock);
        vkDeviceWaitIdle(hw.device);
        pthread_mutex_unlock(&hw.queue_lock);
        if (!create_swapchain()) return;
    }

    struct frame_slot *slot = &hw.slots[hw.slot];
    if (slot->submitted) {
        vkWaitForFences(hw.device, 1, &slot->fence, VK_TRUE, UINT64_MAX);
        vkResetFences(hw.device, 1, &slot->fence);
        slot->submitted = false;
        if (hw.ambient_slot == hw.slot) collect_ambient();
    } else if (hw.ambient_slot == hw.slot) {
        hw.ambient_slot = -1;
    }

    uint32_t index = 0;
    VkResult result = vkAcquireNextImageKHR(hw.device, hw.swapchain, UINT64_MAX, slot->acquired, VK_NULL_HANDLE, &index);
    if (result == VK_ERROR_OUT_OF_DATE_KHR) { hw.resized = true; return; }
    if (result != VK_SUCCESS && result != VK_SUBOPTIMAL_KHR) return;

    void *scaler = NULL, *scaler_input = NULL;
    // A screen effect draws the picture at the drawable's size, so it takes MetalFX's place.
    int effect = atomic_load_explicit(&hw.effect_mode, memory_order_relaxed);
    bool effecting = prepare_effect(effect, &scaler_input);
    bool upscaling = effecting || prepare_upscale(&scaler, &scaler_input);
    VkDescriptorImageInfo source = {
        .sampler = hw.sampler, .imageView = upscaling ? hw.upscaled_view : hw.image.image_view,
        .imageLayout = upscaling ? VK_IMAGE_LAYOUT_GENERAL : hw.image.image_layout,
    };
    VkWriteDescriptorSet write = {
        .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = slot->descriptors, .dstBinding = 0,
        .descriptorCount = 1, .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = &source,
    };
    vkUpdateDescriptorSets(hw.device, 1, &write, 0, NULL);

    VkCommandBuffer commands = slot->commands;
    vkResetCommandBuffer(commands, 0);
    VkCommandBufferBeginInfo begin = {
        .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
    };
    vkBeginCommandBuffer(commands, &begin);
    VkRenderPassBeginInfo pass = {
        .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO, .renderPass = hw.render_pass,
        .framebuffer = hw.framebuffers[index], .renderArea = { { 0, 0 }, hw.extent },
    };
    vkCmdBeginRenderPass(commands, &pass, VK_SUBPASS_CONTENTS_INLINE);
    VkViewport viewport = { 0, 0, (float)hw.extent.width, (float)hw.extent.height, 0, 1 };
    VkRect2D scissor = { { 0, 0 }, hw.extent };
    vkCmdSetViewport(commands, 0, 1, &viewport);
    vkCmdSetScissor(commands, 0, 1, &scissor);
    vkCmdBindPipeline(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, hw.pipeline);
    vkCmdBindDescriptorSets(commands, VK_PIPELINE_BIND_POINT_GRAPHICS, hw.pipeline_layout, 0, 1, &slot->descriptors, 0, NULL);
    vkCmdDraw(commands, 3, 1, 0, 0);
    vkCmdEndRenderPass(commands);
    // When a copy was asked for, read the finished picture back before it is shown.
    bool capturing = atomic_load_explicit(&hw.capture_wanted, memory_order_relaxed) &&
                     atomic_exchange(&hw.capture_wanted, false) && hw.can_capture &&
                     hw.format == VK_FORMAT_B8G8R8A8_UNORM && ensure_capture_buffer();
    VkExtent2D captured = hw.extent;
    // The ambient copy: one linear blit down to a few dozen pixels, read back when this slot comes round again.
    bool ambient = hw.ambient_slot < 0 && atomic_load_explicit(&hw.ambient_wanted, memory_order_relaxed) &&
                   atomic_exchange(&hw.ambient_wanted, false) && hw.can_capture &&
                   hw.format == VK_FORMAT_B8G8R8A8_UNORM && ensure_ambient();
    if (capturing || ambient) {
        swapchain_barrier(commands, hw.images[index], VK_IMAGE_LAYOUT_PRESENT_SRC_KHR, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                          VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
    }
    if (capturing) {
        VkBufferImageCopy region = {
            .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, .imageExtent = { captured.width, captured.height, 1 },
        };
        vkCmdCopyImageToBuffer(commands, hw.images[index], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, hw.capture_buffer, 1, &region);
    }
    if (ambient) {
        swapchain_barrier(commands, hw.ambient_image, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                          0, VK_ACCESS_TRANSFER_WRITE_BIT);
        VkImageBlit blit = {
            .srcSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
            .srcOffsets = { { 0, 0, 0 }, { (int32_t)captured.width, (int32_t)captured.height, 1 } },
            .dstSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
            .dstOffsets = { { 0, 0, 0 }, { TEXEL_HW_AMBIENT_WIDTH, TEXEL_HW_AMBIENT_HEIGHT, 1 } },
        };
        vkCmdBlitImage(commands, hw.images[index], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, hw.ambient_image,
                       VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &blit, VK_FILTER_LINEAR);
        swapchain_barrier(commands, hw.ambient_image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                          VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
        VkBufferImageCopy region = {
            .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
            .imageExtent = { TEXEL_HW_AMBIENT_WIDTH, TEXEL_HW_AMBIENT_HEIGHT, 1 },
        };
        vkCmdCopyImageToBuffer(commands, hw.ambient_image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, hw.ambient_buffer, 1, &region);
    }
    if (capturing || ambient) {
        swapchain_barrier(commands, hw.images[index], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
                          VK_ACCESS_TRANSFER_READ_BIT, 0);
    }
    vkEndCommandBuffer(commands);

    // The core's own command buffers for this frame go first, then the draw that shows its image. When
    // upscaling, the core's part is submitted on its own so the scaler can run between the two.
    VkCommandBuffer batch[MAX_CORE_COMMANDS + 1];
    uint32_t batch_count = 0;
    for (uint32_t i = 0; i < hw.core_command_count; i++) batch[batch_count++] = hw.core_commands[i];
    uint32_t core_batch_count = batch_count;
    batch[batch_count++] = commands;
    hw.core_command_count = 0;

    VkSemaphore waits[MAX_CORE_SEMAPHORES + 1];
    VkPipelineStageFlags stages[MAX_CORE_SEMAPHORES + 1];
    uint32_t wait_count = 0;
    for (uint32_t i = 0; i < hw.core_semaphore_count; i++) {
        waits[wait_count] = hw.core_semaphores[i];
        stages[wait_count++] = upscaling ? VK_PIPELINE_STAGE_ALL_COMMANDS_BIT : VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
    }
    uint32_t core_wait_count = wait_count;
    waits[wait_count] = slot->acquired;
    stages[wait_count++] = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    hw.core_semaphore_count = 0;

    VkSemaphore signals[2] = { slot->rendered, hw.signal_semaphore };
    uint32_t signal_count = hw.signal_semaphore ? 2 : 1;
    hw.signal_semaphore = VK_NULL_HANDLE;

    VkSubmitInfo submit = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .waitSemaphoreCount = wait_count, .pWaitSemaphores = waits,
        .pWaitDstStageMask = stages, .commandBufferCount = batch_count, .pCommandBuffers = batch,
        .signalSemaphoreCount = signal_count, .pSignalSemaphores = signals,
    };
    VkSubmitInfo core_submit = {
        .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .waitSemaphoreCount = core_wait_count, .pWaitSemaphores = waits,
        .pWaitDstStageMask = stages, .commandBufferCount = core_batch_count, .pCommandBuffers = batch,
    };
    if (upscaling) {
        submit.waitSemaphoreCount = wait_count - core_wait_count;
        submit.pWaitSemaphores = waits + core_wait_count;
        submit.pWaitDstStageMask = stages + core_wait_count;
        submit.commandBufferCount = 1;
        submit.pCommandBuffers = batch + core_batch_count;
    }
    VkPresentInfoKHR present = {
        .sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR, .waitSemaphoreCount = 1, .pWaitSemaphores = &slot->rendered,
        .swapchainCount = 1, .pSwapchains = &hw.swapchain, .pImageIndices = &index,
    };
    pthread_mutex_lock(&hw.queue_lock);
    result = VK_SUCCESS;
    if (upscaling) {
        if (core_submit.waitSemaphoreCount || core_submit.commandBufferCount) result = vkQueueSubmit(hw.queue, 1, &core_submit, VK_NULL_HANDLE);
        // Committed on MoltenVK's own MTLCommandQueue after the core's work and before the present pass.
        if (effecting) {
            float parameters[2];
            for (int i = 0; i < 2; i++) {
                uint32_t bits = atomic_load_explicit(&hw.effect_parameters[i], memory_order_relaxed);
                memcpy(&parameters[i], &bits, sizeof bits);
            }
            if (result != VK_SUCCESS ||
                !texel_effect_encode(hw.metal_queue, effect, parameters[0], parameters[1], scaler_input, hw.upscaled_texture)) {
                hw.effect_failed = true;
                metalfx_note_once(MFX_LOG_EFFECT, "screen effect off for this game: the core's submit (%d) or the encoding failed", result);
            } else {
                hw.upscaled_frames++;
            }
        } else if (result != VK_SUCCESS || !texel_mfx_encode(hw.metal_queue, scaler, scaler_input, hw.upscaled_texture)) {
            hw.metalfx_failed = true;
            metalfx_note_once(MFX_LOG_SUBMIT, "off for this game: the core's submit (%d) or the scaler's encoding failed", result);
        } else {
            hw.upscaled_frames++;
        }
    }
    result = vkQueueSubmit(hw.queue, 1, &submit, slot->fence);
    if (result == VK_SUCCESS) {
        slot->submitted = true;
        if (ambient) hw.ambient_slot = hw.slot;
        result = vkQueuePresentKHR(hw.queue, &present);
    }
    pthread_mutex_unlock(&hw.queue_lock);
    if (result == VK_ERROR_OUT_OF_DATE_KHR || result == VK_SUBOPTIMAL_KHR) hw.resized = true;

    if (capturing && slot->submitted) {
        vkWaitForFences(hw.device, 1, &slot->fence, VK_TRUE, UINT64_MAX);
        void *mapped = NULL;
        size_t size = (size_t)captured.width * captured.height * 4;
        if (vkMapMemory(hw.device, hw.capture_memory, 0, size, 0, &mapped) == VK_SUCCESS) {
            pthread_mutex_lock(&hw.capture_lock);
            if ((size_t)hw.capture_width * hw.capture_height * 4 != size) {
                free(hw.capture_pixels);
                hw.capture_pixels = malloc(size);
            }
            if (hw.capture_pixels) {
                memcpy(hw.capture_pixels, mapped, size);
                hw.capture_width = captured.width;
                hw.capture_height = captured.height;
                hw.capture_serial++;
            }
            pthread_mutex_unlock(&hw.capture_lock);
            vkUnmapMemory(hw.device, hw.capture_memory);
        }
    }

    hw.presented++;
    hw.slot = (hw.slot + 1) % FRAME_SLOTS;
}
