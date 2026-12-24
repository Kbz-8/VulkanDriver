const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");

const RocketDevice = @import("RocketDevice.zig");

const VkError = base.VkError;

const Self = @This();
pub const Interface = base.DeviceMemory;

/// Page-granular GPU VRAM allocation alignment (4 KiB)
pub const allocation_alignment: u64 = 4096;

interface: Interface,

/// 32 bit GPU global address inside device's VRAM address space
gpu_address: u32,

/// Page-aligned byte extent reserved in the VRAM address space allocator
allocated_size: u64,
backing: []u8,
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

    const allocation = try device.physical_device.allocateVram(size, allocation_alignment);
    errdefer device.physical_device.freeVram(allocation.gpu_address, allocation.allocated_size);

    interface.vtable = &.{
        .destroy = destroy,
        .map = map,
        .unmap = unmap,
        .flushRange = flushRange,
        .invalidateRange = invalidateRange,
    };

    self.* = .{
        .interface = interface,
        .gpu_address = allocation.gpu_address,
        .allocated_size = allocation.allocated_size,
        .backing = allocation.backing,
        .host_visible = host_visible,
    };

    return self;
}

pub fn destroy(interface: *Interface, allocator: std.mem.Allocator) void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    const device: *RocketDevice = @alignCast(@fieldParentPtr("interface", interface.owner));

    unmap(interface);
    device.physical_device.freeVram(self.gpu_address, self.allocated_size);
    allocator.destroy(self);
}

pub fn flushRange(interface: *Interface, offset: vk.DeviceSize, size: vk.DeviceSize) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    try self.validateMappedRange(offset, size);
}

pub fn invalidateRange(interface: *Interface, offset: vk.DeviceSize, size: vk.DeviceSize) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    try self.validateMappedRange(offset, size);
}

pub fn map(interface: *Interface, offset: vk.DeviceSize, size: vk.DeviceSize) VkError![]u8 {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    if (!self.host_visible or interface.is_mapped) {
        return VkError.MemoryMapFailed;
    }

    if (offset >= interface.size) {
        return VkError.MemoryMapFailed;
    }

    const available = interface.size - offset;
    const map_size = if (size == vk.WHOLE_SIZE) available else size;
    if (map_size == 0 or map_size > available) {
        return VkError.MemoryMapFailed;
    }

    const start = std.math.cast(usize, offset) orelse return VkError.MemoryMapFailed;
    const len = std.math.cast(usize, map_size) orelse return VkError.MemoryMapFailed;
    if (start > self.backing.len or len > self.backing.len - start) {
        return VkError.MemoryMapFailed;
    }

    interface.is_mapped = true;
    self.mapped_offset = offset;
    self.mapped_size = map_size;
    return self.backing[start..][0..len];
}

pub fn unmap(interface: *Interface) void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    interface.is_mapped = false;
    self.mapped_offset = 0;
    self.mapped_size = 0;
}

pub fn deviceAddress(self: *const Self, offset: vk.DeviceSize) VkError!u32 {
    if (offset > self.interface.size)
        return VkError.ValidationFailed;

    const addr = @as(u64, self.gpu_address) + offset;
    return std.math.cast(u32, addr) orelse VkError.ValidationFailed;
}

/// Returns a driver-internal host slice into the VRAM backing for `[offset .. offset + size]`.
pub fn hostBytes(self: *const Self, offset: vk.DeviceSize, size: vk.DeviceSize) VkError![]u8 {
    if (offset > self.interface.size or size > self.interface.size - offset)
        return VkError.ValidationFailed;

    const start = std.math.cast(usize, offset) orelse return VkError.ValidationFailed;
    const len = std.math.cast(usize, size) orelse return VkError.ValidationFailed;

    if (start > self.backing.len or len > self.backing.len - start)
        return VkError.ValidationFailed;

    return self.backing[start..][0..len];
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
