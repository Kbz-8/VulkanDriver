const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");

const RocketDevice = @import("RocketDevice.zig");
const RocketDeviceMemory = @import("RocketDeviceMemory.zig");
const lib = @import("lib.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const VkError = base.VkError;

const Self = @This();
pub const Interface = base.PhysicalDevice;
pub const extensions = [_]vk.ExtensionProperties{};

pub const memory_type_device_local: u32 = 0;
pub const memory_type_host_visible: u32 = 1;
pub const all_memory_type_bits: u32 = (1 << memory_type_device_local) | (1 << memory_type_host_visible);

const FreeBlock = struct {
    offset: u64,
    size: u64,
};

pub const VramAllocation = struct {
    gpu_address: u32,
    allocated_size: u64,
    backing: []u8,
};

interface: Interface,
connection: transport.Connection,
session_id: u64,
max_vram_size: u64,
metadata_allocator: std.mem.Allocator,
rpc_mutex: base.SpinMutex = .{},
next_sequence: u64 = 2,
vram_mutex: base.SpinMutex = .{},
vram_region: ?transport.MappedRegion = null,
vram_users: usize = 0,
free_blocks: std.ArrayList(FreeBlock) = .empty,
active_allocations: usize = 0,

pub fn create(
    allocator: std.mem.Allocator,
    instance: *base.Instance,
    connection: transport.Connection,
    session_id: u64,
    max_vram_size: u64,
    wave_width: u32,
) VkError!*Self {
    if (max_vram_size == 0 or max_vram_size > protocol.max_vram_size)
        return VkError.InitializationFailed;

    const self = allocator.create(Self) catch return VkError.OutOfHostMemory;
    errdefer allocator.destroy(self);

    var interface = try Interface.init(allocator, instance);

    interface.dispatch_table = &.{
        .createDevice = createDevice,
        .getFormatProperties = getFormatProperties,
        .getImageFormatProperties = getImageFormatProperties,
        .getSparseImageFormatProperties = getSparseImageFormatProperties,
        .enumerateLayerProperties = enumerateLayerProperties,
        .enumerateExtensionProperties = enumerateExtensionProperties,
        .release = destroy,
        .getSparseImageFormatProperties2 = getSparseImageFormatProperties2,
        .getSurfaceSupportKHR = getSurfaceSupportKHR,
    };
    interface.props.api_version = @bitCast(lib.vulkan_version);
    interface.props.device_type = .discrete_gpu;

    const name = "ArianeGPU - Mercure"; // Hardcoded until proper RTL and PCIe implementation of ArianeGPU
    @memcpy(interface.props.device_name[0..name.len], name);

    interface.props.limits.max_uniform_buffer_range = 65536;
    interface.props.limits.max_storage_buffer_range = @intCast(@min(max_vram_size, std.math.maxInt(u32)));
    interface.props.limits.max_memory_allocation_count = 4096;
    interface.props.limits.buffer_image_granularity = RocketDeviceMemory.allocation_alignment;
    interface.props.limits.min_memory_map_alignment = 64;
    interface.props.limits.min_texel_buffer_offset_alignment = 256;
    interface.props.limits.min_uniform_buffer_offset_alignment = 256;
    interface.props.limits.min_storage_buffer_offset_alignment = 256;
    interface.props.limits.non_coherent_atom_size = 256;
    interface.max_memory_allocation_size = max_vram_size;
    interface.subgroup_props.subgroup_size = if (wave_width != 0) wave_width else 8;

    interface.mem_props.memory_type_count = 2;
    interface.mem_props.memory_types[memory_type_device_local] = .{
        .heap_index = 0,
        .property_flags = .{
            .device_local = true,
        },
    };
    interface.mem_props.memory_types[memory_type_host_visible] = .{
        .heap_index = 0,
        .property_flags = .{
            .device_local = true,
            .host_visible = true,
            .host_coherent = true,
        },
    };
    interface.mem_props.memory_heap_count = 1;
    interface.mem_props.memory_heaps[0] = .{
        .size = max_vram_size,
        .flags = .{ .device_local = true },
    };
    interface.queue_family_props.append(allocator, .{
        .queue_flags = .{
            .graphics = true,
            .compute = true,
            .transfer = true,
        },
        .queue_count = 1,
        .timestamp_valid_bits = 0,
        .min_image_transfer_granularity = .{ .width = 1, .height = 1, .depth = 1 },
    }) catch return VkError.OutOfHostMemory;

    self.* = .{
        .interface = interface,
        .connection = connection,
        .session_id = session_id,
        .max_vram_size = max_vram_size,
        .metadata_allocator = base.fallback_host_allocator,
    };

    return self;
}

pub fn destroy(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));

    self.vram_mutex.lock();
    self.unmapVramLocked();
    self.free_blocks.deinit(self.metadata_allocator);
    self.free_blocks = .empty;
    self.vram_users = 0;
    self.active_allocations = 0;
    self.vram_mutex.unlock();

    self.connection.close();
    allocator.destroy(self);
}

pub fn acquireVram(self: *Self) VkError!void {
    self.vram_mutex.lock();
    defer self.vram_mutex.unlock();

    if (self.vram_users == 0)
        try self.mapVramLocked();
    self.vram_users += 1;
}

pub fn releaseVram(self: *Self) void {
    self.vram_mutex.lock();
    defer self.vram_mutex.unlock();

    if (self.vram_users == 0)
        return;
    self.vram_users -= 1;

    if (self.vram_users == 0) {
        if (self.active_allocations != 0)
            std.log.scoped(.RocketPhysicalDevice).warn("Releasing VRAM with {d} active device memory allocation(s) still alive", .{self.active_allocations});
        self.unmapVramLocked();
        self.free_blocks.clearRetainingCapacity();
        self.active_allocations = 0;
    }
}

pub fn allocateVram(self: *Self, size: vk.DeviceSize, alignment: u64) VkError!VramAllocation {
    self.vram_mutex.lock();
    defer self.vram_mutex.unlock();

    const region = self.vram_region orelse return VkError.DeviceLost;
    const alloc_len = std.math.cast(usize, size) orelse return VkError.OutOfDeviceMemory;
    const block = try self.allocateBlockLocked(size, alignment);
    errdefer self.freeBlockLocked(block.gpu_address, block.allocated_size);

    const start: usize = @intCast(block.gpu_address);
    if (start > region.slice.len or alloc_len > region.slice.len - start)
        return VkError.OutOfDeviceMemory;

    return .{
        .gpu_address = block.gpu_address,
        .allocated_size = block.allocated_size,
        .backing = region.slice[start..][0..alloc_len],
    };
}

pub fn freeVram(self: *Self, gpu_address: u32, allocated_size: u64) void {
    self.vram_mutex.lock();
    defer self.vram_mutex.unlock();

    self.freeBlockLocked(gpu_address, allocated_size);
}

pub fn sendRpcStatus(
    self: *Self,
    packet_type: protocol.PacketType,
    payload: []const u8,
    fd: ?std.posix.fd_t,
) VkError!protocol.Status {
    self.rpc_mutex.lock();
    defer self.rpc_mutex.unlock();

    const sequence = self.next_sequence;
    self.next_sequence += 1;

    const header = protocol.MessageHeader{
        .type = @backingInt(packet_type),
        .sequence = sequence,
        .payload_size = payload.len,
    };

    self.connection.writeAll(std.mem.asBytes(&header)) catch return VkError.DeviceLost;
    if (fd) |shared_fd| {
        self.connection.sendAllWithFd(payload, shared_fd) catch return VkError.DeviceLost;
    } else if (payload.len > 0) {
        self.connection.writeAll(payload) catch return VkError.DeviceLost;
    }

    var reply_header: protocol.MessageHeader = undefined;
    self.connection.readAll(std.mem.asBytes(&reply_header)) catch return VkError.DeviceLost;
    if (reply_header.magic != protocol.protocol_magic or
        reply_header.version != protocol.protocol_version or
        reply_header.type != header.type or
        reply_header.sequence != sequence or
        reply_header.payload_size != @sizeOf(protocol.ResultReply))
    {
        return VkError.DeviceLost;
    }

    var reply: protocol.ResultReply = undefined;
    self.connection.readAll(std.mem.asBytes(&reply)) catch return VkError.DeviceLost;
    return reply.result.status;
}

pub fn statusToVkError(status: protocol.Status) VkError {
    return switch (status) {
        .out_of_memory => VkError.OutOfDeviceMemory,
        .map_memory_failed => VkError.MemoryMapFailed,
        .invalid_argument, .bad_message => VkError.ValidationFailed,
        .unsupported_version, .unsupported_packet, .invalid_session, .missing_fd => VkError.InitializationFailed,
        else => VkError.DeviceLost,
    };
}

fn mapVramLocked(self: *Self) VkError!void {
    if (self.vram_region != null)
        return;

    if (self.max_vram_size == 0 or self.max_vram_size > protocol.max_vram_size)
        return VkError.OutOfDeviceMemory;

    const vram_len = std.math.cast(usize, self.max_vram_size) orelse return VkError.OutOfDeviceMemory;
    const fd = transport.createSharedFd(vram_len) catch return VkError.OutOfDeviceMemory;
    defer transport.closeFd(fd);

    var region = transport.MappedRegion.mapSharedFdKeepOpen(fd, vram_len) catch return VkError.MemoryMapFailed;
    errdefer region.unmap();

    self.free_blocks.clearRetainingCapacity();
    self.free_blocks.append(self.metadata_allocator, .{
        .offset = 0,
        .size = self.max_vram_size,
    }) catch return VkError.OutOfHostMemory;
    errdefer self.free_blocks.clearRetainingCapacity();

    const request = protocol.MapVramRequest{
        .vram_size = self.max_vram_size,
    };

    const status = try self.sendRpcStatus(.map_vram, std.mem.asBytes(&request), fd);
    if (status != .ok) {
        std.log.scoped(.RocketPhysicalDevice).err("MercureISS rejected map_vram: {s}", .{@tagName(status)});
        return statusToVkError(status);
    }

    self.vram_region = region;
    self.active_allocations = 0;
}

fn unmapVramLocked(self: *Self) void {
    var region = self.vram_region orelse return;
    self.vram_region = null;

    if (self.connection.fd >= 0) {
        const status = self.sendRpcStatus(.unmap_vram, &.{}, null) catch |err| {
            std.log.scoped(.RocketPhysicalDevice).warn("Failed to notify MercureISS of unmap_vram: {s}", .{@errorName(err)});
            region.unmap();
            return;
        };

        if (status != .ok)
            std.log.scoped(.RocketPhysicalDevice).warn("MercureISS unmap_vram returned {s}", .{@tagName(status)});
    }

    region.unmap();
}

fn allocateBlockLocked(self: *Self, size: u64, alignment: u64) VkError!struct { gpu_address: u32, allocated_size: u64 } {
    if (size == 0)
        return VkError.ValidationFailed;

    if (alignment == 0 or !std.math.isPowerOfTwo(alignment))
        return VkError.ValidationFailed;
    if (self.active_allocations >= self.interface.props.limits.max_memory_allocation_count)
        return VkError.TooManyObjects;

    const page_granularity = RocketDeviceMemory.allocation_alignment;
    if (size > self.max_vram_size)
        return VkError.OutOfDeviceMemory;

    if (size > std.math.maxInt(u64) - (page_granularity - 1))
        return VkError.OutOfDeviceMemory;

    const alloc_size = std.mem.alignForward(u64, size, page_granularity);
    if (alloc_size > self.max_vram_size)
        return VkError.OutOfDeviceMemory;

    // Address-ordered first-fit keeps live allocations packed near address 0 so
    // demand-paged shared memory touches the fewest physical host pages.
    for (self.free_blocks.items, 0..) |block, index| {
        if (block.offset > std.math.maxInt(u64) - (alignment - 1))
            continue;

        const aligned_offset = std.mem.alignForward(u64, block.offset, alignment);
        const padding = aligned_offset - block.offset;
        if (padding > block.size or alloc_size > block.size - padding)
            continue;

        const gpu_address = std.math.cast(u32, aligned_offset) orelse continue;
        const block_end = block.offset + block.size;
        const alloc_end = aligned_offset + alloc_size;
        const suffix_size = block_end - alloc_end;

        if (padding == 0 and suffix_size == 0) {
            _ = self.free_blocks.orderedRemove(index);
        } else if (padding == 0) {
            self.free_blocks.items[index] = .{
                .offset = alloc_end,
                .size = suffix_size,
            };
        } else if (suffix_size == 0) {
            self.free_blocks.items[index].size = padding;
        } else {
            self.free_blocks.insert(self.metadata_allocator, index + 1, .{
                .offset = alloc_end,
                .size = suffix_size,
            }) catch return VkError.OutOfHostMemory;

            self.free_blocks.items[index].size = padding;
        }

        self.active_allocations += 1;

        return .{
            .gpu_address = gpu_address,
            .allocated_size = alloc_size,
        };
    }

    return VkError.OutOfDeviceMemory;
}

fn freeBlockLocked(self: *Self, gpu_address: u32, allocated_size: u64) void {
    if (allocated_size == 0)
        return;

    const start: u64 = gpu_address;
    const end: u64 = start + allocated_size;

    var index: usize = 0;
    while (index < self.free_blocks.items.len and self.free_blocks.items[index].offset < start) : (index += 1) {}

    const merge_prev = index > 0 and self.free_blocks.items[index - 1].offset + self.free_blocks.items[index - 1].size == start;
    const merge_next = index < self.free_blocks.items.len and end == self.free_blocks.items[index].offset;

    if (merge_prev and merge_next) {
        self.free_blocks.items[index - 1].size += allocated_size + self.free_blocks.items[index].size;
        _ = self.free_blocks.orderedRemove(index);
    } else if (merge_prev) {
        self.free_blocks.items[index - 1].size += allocated_size;
    } else if (merge_next) {
        self.free_blocks.items[index].offset = start;
        self.free_blocks.items[index].size += allocated_size;
    } else {
        self.free_blocks.insert(self.metadata_allocator, index, .{
            .offset = start,
            .size = allocated_size,
        }) catch |err| {
            std.log.scoped(.RocketPhysicalDevice).err("Failed to record freed VRAM block [0x{X}..0x{X}): {s}", .{ start, end, @errorName(err) });
        };
    }

    if (self.active_allocations > 0)
        self.active_allocations -= 1;
}

pub fn createDevice(interface: *Interface, allocator: std.mem.Allocator, info: *const vk.DeviceCreateInfo) VkError!*base.Device {
    return &(try RocketDevice.create(interface.instance, interface, allocator, info)).interface;
}

pub fn enumerateLayerProperties(_: *const Interface, count: *u32, _: ?[*]vk.LayerProperties) VkError!void {
    count.* = 0;
}

pub fn enumerateExtensionProperties(_: *const Interface, layer_name: ?[]const u8, count: *u32, _: ?[*]vk.ExtensionProperties) VkError!void {
    if (layer_name != null) return VkError.LayerNotPresent;
    count.* = 0;
}

pub fn getFormatProperties(_: *Interface, _: vk.Format) VkError!vk.FormatProperties {
    return .{};
}

pub fn getImageFormatProperties(_: *Interface, _: vk.Format, _: vk.ImageType, _: vk.ImageTiling, _: vk.ImageUsageFlags, _: vk.ImageCreateFlags) VkError!vk.ImageFormatProperties {
    return VkError.FormatNotSupported;
}

pub fn getSparseImageFormatProperties(_: *Interface, _: vk.Format, _: vk.ImageType, _: vk.SampleCountFlags, _: vk.ImageTiling, _: vk.ImageUsageFlags, _: ?[*]vk.SparseImageFormatProperties) VkError!u32 {
    return 0;
}

pub fn getSparseImageFormatProperties2(_: *Interface, _: vk.Format, _: vk.ImageType, _: vk.SampleCountFlags, _: vk.ImageTiling, _: vk.ImageUsageFlags, _: ?[*]vk.SparseImageFormatProperties2) VkError!u32 {
    return 0;
}

pub fn getSurfaceSupportKHR(_: *Interface, _: u32, _: *base.SurfaceKHR) VkError!bool {
    return false;
}
