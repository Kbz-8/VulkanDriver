const std = @import("std");
const vk = @import("vulkan");
const root = @import("lib.zig");
const utils = @import("utils.zig");

const Instance = @import("Instance.zig");
const VkError = @import("error_set.zig").VkError;
const Device = @import("Device.zig");
const SurfaceKHR = @import("wsi/SurfaceKHR.zig");

const Self = @This();
pub const ObjectType: vk.ObjectType = .physical_device;

props: vk.PhysicalDeviceProperties,
device_uuid: [vk.UUID_SIZE]u8 = @splat(0),
driver_uuid: [vk.UUID_SIZE]u8 = @splat(0),

subgroup_props: vk.PhysicalDeviceSubgroupProperties = .{
    .subgroup_size = 1,
    .supported_stages = .{},
    .supported_operations = .{},
    .quad_operations_in_all_stages = .false,
},
mem_props: vk.PhysicalDeviceMemoryProperties,
features: vk.PhysicalDeviceFeatures,
host_query_reset: bool = false,
max_per_set_descriptors: u32 = 0,
max_memory_allocation_size: vk.DeviceSize = 0,
queue_family_props: std.ArrayList(vk.QueueFamilyProperties),
instance: *Instance,
dispatch_table: *const DispatchTable,

pub const DispatchTable = struct {
    createDevice: *const fn (*Self, std.mem.Allocator, *const vk.DeviceCreateInfo) VkError!*Device,
    getFormatProperties: *const fn (*Self, vk.Format) VkError!vk.FormatProperties,
    getImageFormatProperties: *const fn (*Self, vk.Format, vk.ImageType, vk.ImageTiling, vk.ImageUsageFlags, vk.ImageCreateFlags) VkError!vk.ImageFormatProperties,
    getSparseImageFormatProperties: *const fn (*Self, vk.Format, vk.ImageType, vk.SampleCountFlags, vk.ImageTiling, vk.ImageUsageFlags, ?[*]vk.SparseImageFormatProperties) VkError!u32,
    enumerateExtensionProperties: *const fn (*const Self, ?[]const u8, *u32, ?[*]vk.ExtensionProperties) VkError!void,
    enumerateLayerProperties: *const fn (*const Self, *u32, ?[*]vk.LayerProperties) VkError!void,
    release: *const fn (*Self, std.mem.Allocator) VkError!void,

    // VK_KHR_get_physical_device_properties_2
    getSparseImageFormatProperties2: ?*const fn (*Self, vk.Format, vk.ImageType, vk.SampleCountFlags, vk.ImageTiling, vk.ImageUsageFlags, ?[*]vk.SparseImageFormatProperties2) VkError!u32,

    // VK_KHR_surface
    getSurfaceSupportKHR: ?*const fn (*Self, u32, *SurfaceKHR) VkError!bool,
};

pub fn init(allocator: std.mem.Allocator, instance: *Instance) VkError!Self {
    _ = allocator;
    return .{
        .props = .{
            .api_version = 0,
            .driver_version = @bitCast(root.driver_version),
            .vendor_id = root.vulkan_vendor_id,
            .device_id = 0,
            .device_type = .other,
            .device_name = @as([vk.MAX_PHYSICAL_DEVICE_NAME_SIZE]u8, @splat(0)),
            .pipeline_cache_uuid = @splat(0),
            .limits = std.mem.zeroInit(vk.PhysicalDeviceLimits, .{}),
            .sparse_properties = std.mem.zeroes(vk.PhysicalDeviceSparseProperties),
        },
        .mem_props = .{
            .memory_type_count = 0,
            .memory_types = @splat(.{ .heap_index = 0 }),
            .memory_heap_count = 0,
            .memory_heaps = @splat(.{ .size = 0 }),
        },
        .queue_family_props = .empty,
        .features = .{},
        .instance = instance,
        .dispatch_table = undefined,
    };
}

pub inline fn createDevice(self: *Self, allocator: std.mem.Allocator, infos: *const vk.DeviceCreateInfo) VkError!*Device {
    return try self.dispatch_table.createDevice(self, allocator, infos);
}

pub fn getFeatures2(self: *const Self, features: *vk.PhysicalDeviceFeatures2KHR) void {
    features.features = self.features;

    var next: ?*vk.BaseOutStructure = @ptrCast(@alignCast(features.p_next));
    while (next) |node| : (next = node.p_next) {
        switch (node.s_type) {
            .physical_device_16bit_storage_features => clearQueryPayload(vk.PhysicalDevice16BitStorageFeatures, node),
            .physical_device_multiview_features => clearQueryPayload(vk.PhysicalDeviceMultiviewFeatures, node),
            .physical_device_pipeline_creation_cache_control_features => clearQueryPayload(vk.PhysicalDevicePipelineCreationCacheControlFeatures, node),
            .physical_device_protected_memory_features => clearQueryPayload(vk.PhysicalDeviceProtectedMemoryFeatures, node),
            .physical_device_sampler_ycbcr_conversion_features => clearQueryPayload(vk.PhysicalDeviceSamplerYcbcrConversionFeatures, node),
            .physical_device_shader_draw_parameters_features => clearQueryPayload(vk.PhysicalDeviceShaderDrawParametersFeatures, node),
            .physical_device_variable_pointers_features => clearQueryPayload(vk.PhysicalDeviceVariablePointersFeatures, node),
            .physical_device_host_query_reset_features => {
                const host_query_reset: *vk.PhysicalDeviceHostQueryResetFeatures = @ptrCast(node);
                host_query_reset.host_query_reset = if (self.host_query_reset) .true else .false;
            },
            else => {},
        }
    }
}

fn clearQueryPayload(comptime T: type, node: *vk.BaseOutStructure) void {
    writeQueryPayload(T, node, std.mem.zeroes(T));
}

fn writeQueryPayload(comptime T: type, node: *vk.BaseOutStructure, value: T) void {
    const output: *T = @ptrCast(@alignCast(node));
    var payload = value;
    payload.s_type = output.s_type;
    payload.p_next = output.p_next;
    output.* = payload;
}

pub fn getProperties2(self: *const Self, properties: *vk.PhysicalDeviceProperties2) void {
    properties.properties = self.props;

    var next: ?*vk.BaseOutStructure = @ptrCast(@alignCast(properties.p_next));
    while (next) |node| : (next = node.p_next) {
        switch (node.s_type) {
            .physical_device_id_properties => writeQueryPayload(vk.PhysicalDeviceIDProperties, node, .{
                .device_uuid = self.device_uuid,
                .driver_uuid = self.driver_uuid,
                .device_luid = @splat(0),
                .device_node_mask = 0,
                .device_luid_valid = .false,
            }),
            .physical_device_multiview_properties => clearQueryPayload(vk.PhysicalDeviceMultiviewProperties, node),
            .physical_device_protected_memory_properties => clearQueryPayload(vk.PhysicalDeviceProtectedMemoryProperties, node),
            .physical_device_subgroup_properties => writeQueryPayload(vk.PhysicalDeviceSubgroupProperties, node, self.subgroup_props),
            .physical_device_point_clipping_properties => writeQueryPayload(vk.PhysicalDevicePointClippingProperties, node, .{
                .point_clipping_behavior = .all_clip_planes,
            }),
            .physical_device_maintenance_3_properties => {
                const maintenance: *vk.PhysicalDeviceMaintenance3Properties = @ptrCast(@alignCast(node));
                maintenance.max_per_set_descriptors = self.max_per_set_descriptors;
                maintenance.max_memory_allocation_size = self.max_memory_allocation_size;
            },
            else => {},
        }
    }
}

pub fn validateCreateInfo(self: *const Self, allocator: std.mem.Allocator, info: *const vk.DeviceCreateInfo) VkError!void {
    if (info.enabled_layer_count != 0) {
        const names = info.pp_enabled_layer_names orelse return VkError.LayerNotPresent;
        for (0..info.enabled_layer_count) |i| {
            _ = utils.boundedName(names[i], vk.MAX_EXTENSION_NAME_SIZE) orelse return VkError.LayerNotPresent;
            return VkError.LayerNotPresent;
        }
    }

    if (info.enabled_extension_count != 0) {
        const names = info.pp_enabled_extension_names orelse return VkError.ExtensionNotPresent;

        var available_count: u32 = 0;
        try self.enumerateExtensionProperties(null, &available_count, null);
        const supported_extensions = allocator.alloc(vk.ExtensionProperties, available_count) catch return VkError.OutOfHostMemory;
        defer allocator.free(supported_extensions);

        var written_count = available_count;
        try self.enumerateExtensionProperties(null, &written_count, supported_extensions.ptr);

        for (0..info.enabled_extension_count) |i| {
            const name = utils.boundedName(names[i], vk.MAX_EXTENSION_NAME_SIZE) orelse return VkError.ExtensionNotPresent;
            if (!utils.isSupportedExtension(name, supported_extensions[0..written_count])) {
                std.log.scoped(.PhysicalDevice).err("Unsupported extension {s}", .{name});
                return VkError.ExtensionNotPresent;
            }
        }
    }

    if (info.p_enabled_features) |requested_features| {
        try self.validateFeatures(requested_features);
    }

    var next: ?*const vk.BaseInStructure = @ptrCast(@alignCast(info.p_next));
    while (next) |node| : (next = node.p_next) {
        switch (node.s_type) {
            .physical_device_features_2 => {
                const requested: *const vk.PhysicalDeviceFeatures2KHR = @ptrCast(node);
                try self.validateFeatures(&requested.features);
            },
            .physical_device_host_query_reset_features => {
                const requested: *const vk.PhysicalDeviceHostQueryResetFeatures = @ptrCast(node);
                if (requested.host_query_reset == .true and !self.host_query_reset) {
                    return VkError.FeatureNotPresent;
                }
            },
            else => {},
        }
    }
}

fn validateFeatures(self: *const Self, requested_features: *const vk.PhysicalDeviceFeatures) VkError!void {
    inline for (@typeInfo(vk.PhysicalDeviceFeatures).@"struct".field_names) |field_name| {
        if (@field(requested_features, field_name) == .true and @field(self.features, field_name) == .false) {
            return VkError.FeatureNotPresent;
        }
    }
}

pub inline fn getFormatProperties(self: *Self, format: vk.Format) VkError!vk.FormatProperties {
    return try self.dispatch_table.getFormatProperties(self, format);
}

pub inline fn enumerateExtensionProperties(self: *const Self, layer_name: ?[]const u8, count: *u32, p_properties: ?[*]vk.ExtensionProperties) VkError!void {
    return try self.dispatch_table.enumerateExtensionProperties(self, layer_name, count, p_properties);
}

pub inline fn enumerateLayerProperties(self: *const Self, count: *u32, p_properties: ?[*]vk.LayerProperties) VkError!void {
    return try self.dispatch_table.enumerateLayerProperties(self, count, p_properties);
}

pub inline fn getImageFormatProperties(
    self: *Self,
    format: vk.Format,
    image_type: vk.ImageType,
    tiling: vk.ImageTiling,
    usage: vk.ImageUsageFlags,
    flags: vk.ImageCreateFlags,
) VkError!vk.ImageFormatProperties {
    return self.dispatch_table.getImageFormatProperties(self, format, image_type, tiling, usage, flags);
}

pub inline fn getSparseImageFormatProperties(
    self: *Self,
    format: vk.Format,
    image_type: vk.ImageType,
    samples: vk.SampleCountFlags,
    tiling: vk.ImageTiling,
    usage: vk.ImageUsageFlags,
    properties: ?[*]vk.SparseImageFormatProperties,
) VkError!u32 {
    return self.dispatch_table.getSparseImageFormatProperties(self, format, image_type, samples, tiling, usage, properties);
}

pub fn release(self: *Self, allocator: std.mem.Allocator) VkError!void {
    self.queue_family_props.deinit(allocator);
    self.queue_family_props = .empty;
    try self.dispatch_table.release(self, allocator);
}

pub fn getSparseImageFormatProperties2(
    self: *Self,
    format: vk.Format,
    image_type: vk.ImageType,
    samples: vk.SampleCountFlags,
    tiling: vk.ImageTiling,
    usage: vk.ImageUsageFlags,
    properties: ?[*]vk.SparseImageFormatProperties2,
) VkError!u32 {
    return if (self.dispatch_table.getSparseImageFormatProperties2) |pfn|
        pfn(self, format, image_type, samples, tiling, usage, properties)
    else
        0;
}

pub fn getSurfaceCapabilitiesKHR(_: *Self, surface: *SurfaceKHR, capabilities: *vk.SurfaceCapabilitiesKHR) VkError!void {
    capabilities.* = try surface.getCapabilities();
}

pub fn getPresentRectanglesKHR(self: *Self, surface: *SurfaceKHR, count: *u32, p_rects: ?[*]vk.Rect2D) VkError!void {
    if (p_rects) |rects| {
        if (count.* == 0)
            return VkError.Incomplete;

        var capabilities: vk.SurfaceCapabilitiesKHR = undefined;
        try self.getSurfaceCapabilitiesKHR(surface, &capabilities);
        rects[0] = .{
            .offset = .{ .x = 0, .y = 0 },
            .extent = if (capabilities.current_extent.width == std.math.maxInt(u32))
                capabilities.max_image_extent
            else
                capabilities.current_extent,
        };
    }
    count.* = 1;
}

pub fn getSurfaceFormatsKHR(_: *Self, _: *SurfaceKHR, count: *u32, p_formats: ?[*]vk.SurfaceFormatKHR) VkError!void {
    const surface_formats = SurfaceKHR.getFormats();
    if (p_formats) |formats| {
        const write_count = @min(count.*, surface_formats.len);
        for (formats[0..write_count], surface_formats[0..write_count]) |*format, surface_format| {
            format.* = surface_format;
        }
        count.* = @intCast(write_count);
        if (write_count < surface_formats.len) return VkError.Incomplete;
    } else {
        count.* = @intCast(surface_formats.len);
    }
}

pub fn getSurfacePresentModesKHR(_: *Self, _: *SurfaceKHR, count: *u32, p_modes: ?[*]vk.PresentModeKHR) VkError!void {
    const surface_modes = SurfaceKHR.getPresentModes();
    if (p_modes) |modes| {
        const write_count = @min(count.*, surface_modes.len);
        for (modes[0..write_count], surface_modes[0..write_count]) |*mode, surface_mode| {
            mode.* = surface_mode;
        }
        count.* = @intCast(write_count);
        if (write_count < surface_modes.len) return VkError.Incomplete;
    } else {
        count.* = @intCast(surface_modes.len);
    }
}

pub fn getSurfaceSupportKHR(self: *Self, queue_family_index: u32, surface: *SurfaceKHR) VkError!bool {
    return if (self.dispatch_table.getSurfaceSupportKHR) |pfn|
        pfn(self, queue_family_index, surface)
    else
        false;
}
