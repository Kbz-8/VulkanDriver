const std = @import("std");
pub const base = @import("base");
const vk = @import("vulkan");

pub const config = base.config;

pub const RocketBinarySemaphore = @import("RocketBinarySemaphore.zig");
pub const RocketBuffer = @import("RocketBuffer.zig");
pub const RocketBufferView = @import("RocketBufferView.zig");
pub const RocketCommandBuffer = @import("RocketCommandBuffer.zig");
pub const RocketCommandPool = @import("RocketCommandPool.zig");
pub const RocketDescriptorPool = @import("RocketDescriptorPool.zig");
pub const RocketDescriptorSet = @import("RocketDescriptorSet.zig");
pub const RocketDescriptorSetLayout = @import("RocketDescriptorSetLayout.zig");
pub const RocketDevice = @import("RocketDevice.zig");
pub const RocketDeviceMemory = @import("RocketDeviceMemory.zig");
pub const RocketEvent = @import("RocketEvent.zig");
pub const RocketFence = @import("RocketFence.zig");
pub const RocketFramebuffer = @import("RocketFramebuffer.zig");
pub const RocketImage = @import("RocketImage.zig");
pub const RocketImageView = @import("RocketImageView.zig");
pub const RocketInstance = @import("RocketInstance.zig");
pub const RocketPhysicalDevice = @import("RocketPhysicalDevice.zig");
pub const RocketPipeline = @import("RocketPipeline.zig");
pub const RocketPipelineCache = @import("RocketPipelineCache.zig");
pub const RocketPipelineLayout = @import("RocketPipelineLayout.zig");
pub const RocketQueryPool = @import("RocketQueryPool.zig");
pub const RocketQueue = @import("RocketQueue.zig");
pub const RocketRenderPass = @import("RocketRenderPass.zig");
pub const RocketSampler = @import("RocketSampler.zig");
pub const RocketShaderModule = @import("RocketShaderModule.zig");

pub const protocol = @import("protocol.zig");
pub const transport = @import("transport.zig");

pub const Instance = RocketInstance;

pub const driver_name = "Rocket";

pub const vulkan_version = vk.makeApiVersion(
    0,
    config.rocket_vulkan_version.major,
    config.rocket_vulkan_version.minor,
    config.rocket_vulkan_version.patch,
);

pub const std_options = base.std_options;

comptime {
    _ = base;
}

test {
    std.testing.refAllDecls(RocketBinarySemaphore);
    std.testing.refAllDecls(RocketBuffer);
    std.testing.refAllDecls(RocketBufferView);
    std.testing.refAllDecls(RocketCommandBuffer);
    std.testing.refAllDecls(RocketCommandPool);
    std.testing.refAllDecls(RocketDescriptorPool);
    std.testing.refAllDecls(RocketDescriptorSet);
    std.testing.refAllDecls(RocketDescriptorSetLayout);
    std.testing.refAllDecls(RocketDevice);
    std.testing.refAllDecls(RocketDeviceMemory);
    std.testing.refAllDecls(RocketEvent);
    std.testing.refAllDecls(RocketFence);
    std.testing.refAllDecls(RocketFramebuffer);
    std.testing.refAllDecls(RocketImage);
    std.testing.refAllDecls(RocketImageView);
    std.testing.refAllDecls(RocketInstance);
    std.testing.refAllDecls(RocketPhysicalDevice);
    std.testing.refAllDecls(RocketPipeline);
    std.testing.refAllDecls(RocketPipelineCache);
    std.testing.refAllDecls(RocketPipelineLayout);
    std.testing.refAllDecls(RocketQueryPool);
    std.testing.refAllDecls(RocketQueue);
    std.testing.refAllDecls(RocketRenderPass);
    std.testing.refAllDecls(RocketSampler);
    std.testing.refAllDecls(RocketShaderModule);
    std.testing.refAllDecls(transport);
    std.testing.refAllDecls(protocol);
    std.testing.refAllDecls(base);
}
