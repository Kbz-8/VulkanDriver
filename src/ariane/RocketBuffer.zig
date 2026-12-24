const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");

const RocketPhysicalDevice = @import("RocketPhysicalDevice.zig");

const VkError = base.VkError;

const Self = @This();
pub const Interface = base.Buffer;

interface: Interface,

pub fn create(device: *base.Device, allocator: std.mem.Allocator, info: *const vk.BufferCreateInfo) VkError!*Self {
    const self = allocator.create(Self) catch return VkError.OutOfHostMemory;
    errdefer allocator.destroy(self);

    var interface = try Interface.init(device, allocator, info);
    interface.allowed_memory_types = .{ .mask = RocketPhysicalDevice.all_memory_type_bits };

    interface.vtable = &.{
        .destroy = destroy,
        .getMemoryRequirements = getMemoryRequirements,
    };

    self.* = .{
        .interface = interface,
    };

    return self;
}

pub fn destroy(interface: *Interface, allocator: std.mem.Allocator) void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));

    allocator.destroy(self);
}

pub fn getMemoryRequirements(interface: *Interface, requirements: *vk.MemoryRequirements) void {
    requirements.alignment = 16;
    if (interface.usage.uniform_texel_buffer or interface.usage.storage_texel_buffer) {
        requirements.alignment = @max(requirements.alignment, interface.owner.physical_device.props.limits.min_texel_buffer_offset_alignment);
    }
    if (interface.usage.storage_buffer) {
        requirements.alignment = @max(requirements.alignment, interface.owner.physical_device.props.limits.min_storage_buffer_offset_alignment);
    }
    if (interface.usage.uniform_buffer) {
        requirements.alignment = @max(requirements.alignment, interface.owner.physical_device.props.limits.min_uniform_buffer_offset_alignment);
    }
    requirements.size = interface.size;
    requirements.memory_type_bits = interface.allowed_memory_types.mask;
}
