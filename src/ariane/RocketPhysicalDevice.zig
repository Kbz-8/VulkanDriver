const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");

const kmd = @import("kmd.zig");
const lib = @import("lib.zig");

const RocketDevice = @import("RocketDevice.zig");
const RocketDeviceMemory = @import("RocketDeviceMemory.zig");

const VkError = base.VkError;

const Self = @This();
pub const Interface = base.PhysicalDevice;
pub const extensions = [_]vk.ExtensionProperties{};

pub const memory_type_device_local: u32 = 0;
pub const memory_type_host_visible: u32 = 1;
pub const all_memory_type_bits: u32 = (1 << memory_type_device_local) | (1 << memory_type_host_visible);

interface: Interface,
device_info: kmd.DeviceInfo,
node_path: [base.drm.max_node_name:0]u8,

pub fn create(
    allocator: std.mem.Allocator,
    instance: *base.Instance,
    drm_device: *const base.drm.Device,
    device_desc: []const u8,
    device_info: kmd.DeviceInfo,
) VkError!*Self {
    if (device_info.vram_size == 0 or device_info.vram_size > kmd.max_vram_size)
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
    interface.props.driver_version = @bitCast(base.driver_version);
    interface.props.vendor_id = drm_device.device_info.pci.vendor_id;
    interface.props.device_id = drm_device.device_info.pci.device_id;
    interface.props.device_type = .discrete_gpu;

    const name = if (device_desc.len != 0) device_desc else kmd.default_device_name;
    const name_len = @min(name.len, vk.MAX_PHYSICAL_DEVICE_NAME_SIZE - 1);
    @memcpy(interface.props.device_name[0..name_len], name[0..name_len]);

    interface.props.limits.max_uniform_buffer_range = 65536;
    interface.props.limits.max_storage_buffer_range = @intCast(@min(device_info.vram_size, std.math.maxInt(u32)));
    interface.props.limits.max_memory_allocation_count = 4096;
    interface.props.limits.buffer_image_granularity = RocketDeviceMemory.allocation_alignment;
    interface.props.limits.min_memory_map_alignment = 64;
    interface.props.limits.min_texel_buffer_offset_alignment = 256;
    interface.props.limits.min_uniform_buffer_offset_alignment = 256;
    interface.props.limits.min_storage_buffer_offset_alignment = 256;
    interface.props.limits.non_coherent_atom_size = 256;
    interface.max_memory_allocation_size = device_info.vram_size;
    interface.subgroup_props.subgroup_size = device_info.wave_width;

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
        .size = device_info.vram_size,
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
        .device_info = device_info,
        .node_path = @splat(0),
    };
    const node_path = drm_device.nodePath();
    @memcpy(self.node_path[0..node_path.len], node_path);

    return self;
}

pub fn getNodePath(self: *const Self) [:0]const u8 {
    return std.mem.sliceTo(&self.node_path, 0);
}

pub fn destroy(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    allocator.destroy(self);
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
