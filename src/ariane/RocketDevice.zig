const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");

const Kmd = @import("kmd.zig");

const RocketBinarySemaphore = @import("RocketBinarySemaphore.zig");
const RocketBuffer = @import("RocketBuffer.zig");
const RocketBufferView = @import("RocketBufferView.zig");
const RocketCommandPool = @import("RocketCommandPool.zig");
const RocketDescriptorPool = @import("RocketDescriptorPool.zig");
const RocketDescriptorSetLayout = @import("RocketDescriptorSetLayout.zig");
const RocketDeviceMemory = @import("RocketDeviceMemory.zig");
const RocketEvent = @import("RocketEvent.zig");
const RocketFence = @import("RocketFence.zig");
const RocketFramebuffer = @import("RocketFramebuffer.zig");
const RocketImage = @import("RocketImage.zig");
const RocketImageView = @import("RocketImageView.zig");
const RocketPhysicalDevice = @import("RocketPhysicalDevice.zig");
const RocketPipeline = @import("RocketPipeline.zig");
const RocketPipelineCache = @import("RocketPipelineCache.zig");
const RocketPipelineLayout = @import("RocketPipelineLayout.zig");
const RocketQueryPool = @import("RocketQueryPool.zig");
const RocketQueue = @import("RocketQueue.zig");
const RocketRenderPass = @import("RocketRenderPass.zig");
const RocketSampler = @import("RocketSampler.zig");
const RocketShaderModule = @import("RocketShaderModule.zig");

const VkError = base.VkError;

const Self = @This();
pub const Interface = base.Device;

interface: Interface,
kernel_device: Kmd.Device,

pub fn fromBase(interface: *Interface) *Self {
    return @alignCast(@fieldParentPtr("interface", interface));
}

pub fn create(instance: *base.Instance, physical_device: *base.PhysicalDevice, allocator: std.mem.Allocator, info: *const vk.DeviceCreateInfo) VkError!*Self {
    const self = allocator.create(Self) catch return VkError.OutOfHostMemory;
    var initialized = false;
    errdefer {
        if (initialized) {
            self.interface.destroy(allocator) catch @panic("Caught an error while handling an error");
        } else {
            allocator.destroy(self);
        }
    }

    const rocket_physical_device: *const RocketPhysicalDevice = @alignCast(@fieldParentPtr("interface", physical_device));
    var kernel_device = try Kmd.Device.open(instance.io(), rocket_physical_device.getNodePath());
    errdefer if (!initialized) kernel_device.close(instance.io());

    var interface = try Interface.init(allocator, instance, physical_device, info);

    interface.vtable = &.{
        .createQueue = RocketQueue.create,
        .destroyQueue = RocketQueue.destroy,
    };

    interface.dispatch_table = &.{
        .allocateMemory = allocateMemory,
        .createBuffer = createBuffer,
        .createBufferView = createBufferView,
        .createCommandPool = createCommandPool,
        .createComputePipeline = createComputePipeline,
        .createDescriptorPool = createDescriptorPool,
        .createDescriptorSetLayout = createDescriptorSetLayout,
        .createEvent = createEvent,
        .createFence = createFence,
        .createFramebuffer = createFramebuffer,
        .createGraphicsPipeline = createGraphicsPipeline,
        .createImage = createImage,
        .createImageView = createImageView,
        .createPipelineCache = createPipelineCache,
        .createPipelineLayout = createPipelineLayout,
        .createQueryPool = createQueryPool,
        .createRenderPass = createRenderPass,
        .createSampler = createSampler,
        .createSemaphore = createSemaphore,
        .createShaderModule = createShaderModule,
        .destroy = destroy,
        .getDeviceGroupPeerMemoryFeatures = getDeviceGroupPeerMemoryFeatures,
        .getDeviceGroupPresentCapabilitiesKHR = getDeviceGroupPresentCapabilitiesKHR,
        .getDeviceGroupSurfacePresentModesKHR = getDeviceGroupSurfacePresentModesKHR,
    };

    self.* = .{
        .interface = interface,
        .kernel_device = kernel_device,
    };

    initialized = true;

    try self.interface.createQueues(allocator, info);

    return self;
}

pub fn destroy(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    self.kernel_device.close(interface.io());
    allocator.destroy(self);
}

pub fn allocateMemory(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.MemoryAllocateInfo) VkError!*base.DeviceMemory {
    const self = fromBase(interface);
    const device_memory = try RocketDeviceMemory.create(self, allocator, info.allocation_size, info.memory_type_index);
    return &device_memory.interface;
}

pub fn createBuffer(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.BufferCreateInfo) VkError!*base.Buffer {
    return &(try RocketBuffer.create(interface, allocator, info)).interface;
}

pub fn createBufferView(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.BufferViewCreateInfo) VkError!*base.BufferView {
    return &(try RocketBufferView.create(interface, allocator, info)).interface;
}

pub fn createCommandPool(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.CommandPoolCreateInfo) VkError!*base.CommandPool {
    return &(try RocketCommandPool.create(interface, allocator, info)).interface;
}

pub fn createComputePipeline(interface: *Interface, allocator: std.mem.Allocator, cache: ?*base.PipelineCache, info: *const vk.ComputePipelineCreateInfo) VkError!*base.Pipeline {
    return &(try RocketPipeline.createCompute(interface, allocator, cache, info)).interface;
}

pub fn createDescriptorPool(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.DescriptorPoolCreateInfo) VkError!*base.DescriptorPool {
    return &(try RocketDescriptorPool.create(interface, allocator, info)).interface;
}

pub fn createDescriptorSetLayout(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.DescriptorSetLayoutCreateInfo) VkError!*base.DescriptorSetLayout {
    return &(try RocketDescriptorSetLayout.create(interface, allocator, info)).interface;
}

pub fn createEvent(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.EventCreateInfo) VkError!*base.Event {
    return &(try RocketEvent.create(interface, allocator, info)).interface;
}

pub fn createFence(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.FenceCreateInfo) VkError!*base.Fence {
    return &(try RocketFence.create(interface, allocator, info)).interface;
}

pub fn createFramebuffer(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.FramebufferCreateInfo) VkError!*base.Framebuffer {
    return &(try RocketFramebuffer.create(interface, allocator, info)).interface;
}

pub fn createGraphicsPipeline(interface: *Interface, allocator: std.mem.Allocator, cache: ?*base.PipelineCache, info: *const vk.GraphicsPipelineCreateInfo) VkError!*base.Pipeline {
    return &(try RocketPipeline.createGraphics(interface, allocator, cache, info)).interface;
}

pub fn createImage(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.ImageCreateInfo) VkError!*base.Image {
    return &(try RocketImage.create(interface, allocator, info)).interface;
}

pub fn createImageView(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.ImageViewCreateInfo) VkError!*base.ImageView {
    return &(try RocketImageView.create(interface, allocator, info)).interface;
}

pub fn createPipelineCache(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.PipelineCacheCreateInfo) VkError!*base.PipelineCache {
    return &(try RocketPipelineCache.create(interface, allocator, info)).interface;
}

pub fn createPipelineLayout(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.PipelineLayoutCreateInfo) VkError!*base.PipelineLayout {
    return &(try RocketPipelineLayout.create(interface, allocator, info)).interface;
}

pub fn createQueryPool(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.QueryPoolCreateInfo) VkError!*base.QueryPool {
    return &(try RocketQueryPool.create(interface, allocator, info)).interface;
}

pub fn createRenderPass(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.RenderPassCreateInfo) VkError!*base.RenderPass {
    return &(try RocketRenderPass.create(interface, allocator, info)).interface;
}

pub fn createSampler(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.SamplerCreateInfo) VkError!*base.Sampler {
    return &(try RocketSampler.create(interface, allocator, info)).interface;
}

pub fn createSemaphore(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.SemaphoreCreateInfo) VkError!*base.BinarySemaphore {
    return &(try RocketBinarySemaphore.create(interface, allocator, info)).interface;
}

pub fn createShaderModule(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.ShaderModuleCreateInfo) VkError!*base.ShaderModule {
    return &(try RocketShaderModule.create(interface, allocator, info)).interface;
}

pub fn getDeviceGroupPeerMemoryFeatures(_: *Interface, _: u32, _: u32, _: u32) VkError!vk.PeerMemoryFeatureFlags {
    return .{};
}

pub fn getDeviceGroupPresentCapabilitiesKHR(_: *Interface, capabilities: *vk.DeviceGroupPresentCapabilitiesKHR) VkError!void {
    capabilities.present_mask = @splat(0);
    capabilities.modes = .{};
}

pub fn getDeviceGroupSurfacePresentModesKHR(_: *Interface, _: *base.SurfaceKHR) VkError!vk.DeviceGroupPresentModeFlagsKHR {
    return .{};
}
