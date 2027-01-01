const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");

const kmd = @import("kmd.zig");

const RocketDevice = @import("RocketDevice.zig");

const VkError = base.VkError;

const Self = @This();
pub const Interface = base.DeviceMemory;

/// Page-granular GPU VRAM allocation alignment (4 KiB)
pub const allocation_alignment: u64 = 4096;

interface: Interface,
allocation: kmd.Memory,
host_visible: bool,
mapped_offset: vk.DeviceSize = 0,
mapped_size: vk.DeviceSize = 0,

pub fn create(device: *RocketDevice, allocator: std.mem.Allocator, size: vk.DeviceSize, memory_type_index: u32) VkError!*Self {
    const mem_props = &device.interface.physical_device.mem_props;
    if (memory_type_index >= mem_props.memory_type_count)
        return VkError.ValidationFailed;

    if (size == 0)
        return VkError.ValidationFailed;

    const memory_type = mem_props.memory_types[memory_type_index];
    const host_visible = memory_type.property_flags.host_visible;

    const self = allocator.create(Self) catch return VkError.OutOfHostMemory;
    errdefer allocator.destroy(self);

    var interface = try Interface.init(&device.interface, size, memory_type_index);

    var allocation = try device.kernel_device.allocateMemory(device.interface.io(), size, host_visible);
    errdefer allocation.deinit(&device.kernel_device, device.interface.io());

    interface.vtable = &.{
        .destroy = destroy,
        .map = map,
        .unmap = unmap,
        .flushRange = flushRange,
        .invalidateRange = invalidateRange,
    };

    self.* = .{
        .interface = interface,
        .allocation = allocation,
        .host_visible = host_visible,
    };

    return self;
}

pub fn destroy(interface: *Interface, allocator: std.mem.Allocator) void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    const device: *RocketDevice = @alignCast(@fieldParentPtr("interface", interface.owner));

    unmap(interface);
    self.allocation.deinit(&device.kernel_device, interface.owner.io());
    allocator.destroy(self);
}

pub fn flushRange(interface: *Interface, offset: vk.DeviceSize, size: vk.DeviceSize) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    const device: *RocketDevice = @alignCast(@fieldParentPtr("interface", interface.owner));

    try self.validateMappedRange(offset, size);
    try self.allocation.flushRange(&device.kernel_device, interface.owner.io(), offset, size);
}

pub fn invalidateRange(interface: *Interface, offset: vk.DeviceSize, size: vk.DeviceSize) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    const device: *RocketDevice = @alignCast(@fieldParentPtr("interface", interface.owner));

    try self.validateMappedRange(offset, size);
    try self.allocation.invalidateRange(&device.kernel_device, interface.owner.io(), offset, size);
}

pub fn map(interface: *Interface, offset: vk.DeviceSize, size: vk.DeviceSize) VkError![]u8 {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    const device: *RocketDevice = @alignCast(@fieldParentPtr("interface", interface.owner));
    if (!self.host_visible or interface.is_mapped)
        return VkError.MemoryMapFailed;

    if (offset >= interface.size)
        return VkError.MemoryMapFailed;

    const available = interface.size - offset;
    const map_size = if (size == vk.WHOLE_SIZE) available else size;
    if (map_size == 0 or map_size > available)
        return VkError.MemoryMapFailed;

    const data = try self.allocation.map(&device.kernel_device, interface.owner.io(), offset, map_size);

    interface.is_mapped = true;
    self.mapped_offset = offset;
    self.mapped_size = map_size;
    return data;
}

pub fn unmap(interface: *Interface) void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    self.allocation.unmap();
    interface.is_mapped = false;
    self.mapped_offset = 0;
    self.mapped_size = 0;
}

fn validateMappedRange(self: *const Self, offset: vk.DeviceSize, size: vk.DeviceSize) VkError!void {
    if (!self.host_visible or !self.interface.is_mapped)
        return VkError.ValidationFailed;

    const mapped_end = self.mapped_offset + self.mapped_size;
    if (offset < self.mapped_offset or offset > mapped_end)
        return VkError.ValidationFailed;

    if (size != vk.WHOLE_SIZE and size > mapped_end - offset)
        return VkError.ValidationFailed;
}
