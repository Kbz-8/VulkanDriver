const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");
const base = @import("base");
const lib = @import("lib.zig");

const SoftDevice = @import("SoftDevice.zig");

const VkError = base.VkError;
const VulkanAllocator = base.VulkanAllocator;
const SurfaceKHR = base.SurfaceKHR;

const Self = @This();
pub const Interface = base.PhysicalDevice;

fn castExtension(comptime ext: vk.ApiInfo) vk.ExtensionProperties {
    var props: vk.ExtensionProperties = .{
        .extension_name = @splat(0),
        .spec_version = @bitCast(ext.version),
    };
    @memcpy(props.extension_name[0..ext.name.len], ext.name);
    return props;
}

pub const extensions = [_]vk.ExtensionProperties{
    castExtension(vk.extensions.khr_device_group),
    castExtension(vk.extensions.khr_swapchain),
    castExtension(vk.extensions.ext_host_query_reset),
    castExtension(vk.extensions.ext_pipeline_creation_cache_control),
};

// Device name should always be the same so avoid reprocessing it multiple times
var device_name: [vk.MAX_PHYSICAL_DEVICE_NAME_SIZE]u8 = @splat(0);

interface: Interface,

pub fn create(allocator: std.mem.Allocator, instance: *base.Instance) VkError!*Self {
    const command_allocator = VulkanAllocator.from(allocator).cloneWithScope(.command).allocator();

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

        // VK_KHR_get_physical_device_properties_2
        .getSparseImageFormatProperties2 = getSparseImageFormatProperties2,

        // VK_KHR_surface
        .getSurfaceSupportKHR = getSurfaceSupportKHR,
    };

    interface.props.api_version = @bitCast(lib.vulkan_version);
    interface.props.driver_version = @bitCast(base.driver_version);
    interface.props.device_id = lib.device_id;
    interface.props.device_type = .cpu;
    interface.props.pipeline_cache_uuid = lib.pipeline_cache_uuid;
    interface.device_uuid = lib.device_uuid;
    interface.driver_uuid = lib.driver_uuid;

    interface.props.limits = .{
        .max_image_dimension_1d = 4096,
        .max_image_dimension_2d = 4096,
        .max_image_dimension_3d = 256,
        .max_image_dimension_cube = 4096,
        .max_image_array_layers = 256,
        .max_texel_buffer_elements = 65536,
        .max_uniform_buffer_range = 16384,
        .max_storage_buffer_range = 134217728,
        .max_push_constants_size = lib.push_constant_size,
        .max_memory_allocation_count = std.math.maxInt(u32),
        .max_sampler_allocation_count = 4096,
        .buffer_image_granularity = 131072,
        .sparse_address_space_size = 0,
        .max_bound_descriptor_sets = base.vulkan_max_descriptor_sets,
        .max_per_stage_descriptor_samplers = 16,
        .max_per_stage_descriptor_uniform_buffers = 12,
        .max_per_stage_descriptor_storage_buffers = 4,
        .max_per_stage_descriptor_sampled_images = 16,
        .max_per_stage_descriptor_storage_images = 4,
        .max_per_stage_descriptor_input_attachments = 4,
        .max_per_stage_resources = 128,
        .max_descriptor_set_samplers = 96,
        .max_descriptor_set_uniform_buffers = 72,
        .max_descriptor_set_uniform_buffers_dynamic = 8,
        .max_descriptor_set_storage_buffers = 24,
        .max_descriptor_set_storage_buffers_dynamic = 4,
        .max_descriptor_set_sampled_images = 96,
        .max_descriptor_set_storage_images = 24,
        .max_descriptor_set_input_attachments = 4,
        .max_vertex_input_attributes = lib.max_vertex_input_attributes,
        .max_vertex_input_bindings = lib.max_vertex_input_bindings,
        .max_vertex_input_attribute_offset = 2047,
        .max_vertex_input_binding_stride = 2048,
        .max_vertex_output_components = 64,
        .max_tessellation_generation_level = 0,
        .max_tessellation_patch_size = 0,
        .max_tessellation_control_per_vertex_input_components = 0,
        .max_tessellation_control_per_vertex_output_components = 0,
        .max_tessellation_control_per_patch_output_components = 0,
        .max_tessellation_control_total_output_components = 0,
        .max_tessellation_evaluation_input_components = 0,
        .max_tessellation_evaluation_output_components = 0,
        .max_geometry_shader_invocations = 0,
        .max_geometry_input_components = 0,
        .max_geometry_output_components = 0,
        .max_geometry_output_vertices = 0,
        .max_geometry_total_output_components = 0,
        .max_fragment_input_components = 128,
        .max_fragment_output_attachments = 4,
        .max_fragment_dual_src_attachments = 0,
        .max_fragment_combined_output_resources = 4,
        .max_compute_shared_memory_size = 16384,
        .max_compute_work_group_count = .{ 65535, 65535, 65535 },
        .max_compute_work_group_invocations = 128,
        .max_compute_work_group_size = .{ 128, 128, 64 },
        .sub_pixel_precision_bits = 4,
        .sub_texel_precision_bits = 8,
        .mipmap_precision_bits = 8,
        .max_draw_indexed_index_value = 4294967295,
        .max_draw_indirect_count = 65535,
        .max_sampler_lod_bias = @import("SoftSampler.zig").max_lod_bias,
        .max_sampler_anisotropy = 1.0,
        .max_viewports = 1,
        .max_viewport_dimensions = .{ 4096, 4096 },
        .viewport_bounds_range = .{ -8192.0, 8191.0 },
        .viewport_sub_pixel_bits = 0,
        .min_memory_map_alignment = 64,
        .min_texel_buffer_offset_alignment = 256,
        .min_uniform_buffer_offset_alignment = 256,
        .min_storage_buffer_offset_alignment = 256,
        .min_texel_offset = -8,
        .max_texel_offset = 7,
        .min_texel_gather_offset = 0,
        .max_texel_gather_offset = 0,
        .min_interpolation_offset = 0.0,
        .max_interpolation_offset = 0.0,
        .sub_pixel_interpolation_offset_bits = 0,
        .max_framebuffer_width = 4096,
        .max_framebuffer_height = 4096,
        .max_framebuffer_layers = 256,
        .framebuffer_color_sample_counts = .{ .@"1" = true, .@"4" = true },
        .framebuffer_depth_sample_counts = .{ .@"1" = true, .@"4" = true },
        .framebuffer_stencil_sample_counts = .{ .@"1" = true, .@"4" = true },
        .framebuffer_no_attachments_sample_counts = .{ .@"1" = true, .@"4" = true },
        .max_color_attachments = 4,
        .sampled_image_color_sample_counts = .{ .@"1" = true, .@"4" = true },
        .sampled_image_integer_sample_counts = .{ .@"1" = true, .@"4" = true },
        .sampled_image_depth_sample_counts = .{ .@"1" = true, .@"4" = true },
        .sampled_image_stencil_sample_counts = .{ .@"1" = true, .@"4" = true },
        .storage_image_sample_counts = .{ .@"1" = true, .@"4" = true },
        .max_sample_mask_words = 1,
        .timestamp_compute_and_graphics = .false,
        .timestamp_period = 1.0,
        .max_clip_distances = 0,
        .max_cull_distances = 0,
        .max_combined_clip_and_cull_distances = 0,
        .discrete_queue_priorities = 2,
        .point_size_range = .{ 1.0, 1.0 },
        .line_width_range = .{ 1.0, 1.0 },
        .point_size_granularity = 0.0,
        .line_width_granularity = 0.0,
        .strict_lines = .false,
        .standard_sample_locations = .true,
        .optimal_buffer_copy_offset_alignment = 1,
        .optimal_buffer_copy_row_pitch_alignment = 1,
        .non_coherent_atom_size = 256,
    };

    interface.mem_props.memory_type_count = 1;
    interface.mem_props.memory_types[0] = .{
        .heap_index = 0,
        .property_flags = .{
            .device_local = true,
            .host_visible = true,
            .host_coherent = true,
            .host_cached = true,
        },
    };
    interface.mem_props.memory_heap_count = 1;
    interface.mem_props.memory_heaps[0] = .{
        .size = std.process.totalSystemMemory() catch lib.physical_device_fallback_heap_size,
        .flags = .{ .device_local = true },
    };

    interface.max_per_set_descriptors = std.math.maxInt(u32);
    interface.max_memory_allocation_size = @min(interface.mem_props.memory_heaps[0].size, std.math.maxInt(usize));

    interface.host_query_reset = true;
    interface.features = .{
        .robust_buffer_access = .true,
        .shader_float_64 = .true,
        .shader_int_64 = .true,
        .shader_int_16 = .true,
        .texture_compression_bc = .true,
    };

    var queue_family_props = [_]vk.QueueFamilyProperties{
        .{
            .queue_flags = .{ .graphics = true, .compute = true, .transfer = true },
            .queue_count = 1,
            .timestamp_valid_bits = 0,
            .min_image_transfer_granularity = .{ .width = 1, .height = 1, .depth = 1 },
        },
    };
    interface.queue_family_props.appendSlice(allocator, queue_family_props[0..]) catch return VkError.OutOfHostMemory;

    if (device_name[0] == 0) {
        const name = blk: {
            // If arch is x86 we try to get precise CPU name through CPUID
            // and fallback to vendor name if not available
            if (comptime builtin.cpu.arch.isX86()) {
                const max_extended_leaf = cpuid(0x80000000, 0).eax;

                if (max_extended_leaf >= 0x80000004) {
                    var brand: [49]u8 = @splat(0);

                    for (0..3) |i| {
                        const regs = cpuid(0x80000002 + @as(u32, @intCast(i)), 0);
                        const offset = i * 16;

                        writeU32Le(brand[0..], offset + 0, regs.eax);
                        writeU32Le(brand[0..], offset + 4, regs.ebx);
                        writeU32Le(brand[0..], offset + 8, regs.ecx);
                        writeU32Le(brand[0..], offset + 12, regs.edx);
                    }

                    const brand_str = std.mem.trim(u8, brand[0..48], " \x00");
                    break :blk command_allocator.dupe(u8, brand_str) catch return VkError.OutOfHostMemory;
                } else {
                    var vendor: [13]u8 = @splat(0);

                    const leaf0 = cpuid(0, 0);

                    writeU32Le(vendor[0..], 0, leaf0.ebx);
                    writeU32Le(vendor[0..], 4, leaf0.edx);
                    writeU32Le(vendor[0..], 8, leaf0.ecx);

                    const vendor_str = std.mem.trim(u8, vendor[0..12], " \x00");
                    break :blk command_allocator.dupe(u8, vendor_str) catch return VkError.OutOfHostMemory;
                }
            }

            var cpu_name_buffer: [8192]u8 = undefined;
            const cpu_name = cpuName(instance.io(), &cpu_name_buffer) orelse lib.physical_device_default_name;
            break :blk command_allocator.dupe(u8, cpu_name) catch return VkError.OutOfHostMemory;
        };
        defer command_allocator.free(name);

        var writer = std.Io.Writer.fixed(device_name[0 .. vk.MAX_PHYSICAL_DEVICE_NAME_SIZE - 1]);
        writer.print("{s} [" ++ lib.driver_name ++ " ApeDriver]", .{name}) catch return VkError.InitializationFailed;
    }

    @memcpy(&interface.props.device_name, &device_name);

    self.* = .{
        .interface = interface,
    };

    return self;
}

pub fn destroy(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    allocator.destroy(self);
}

pub fn createDevice(interface: *Interface, allocator: std.mem.Allocator, infos: *const vk.DeviceCreateInfo) VkError!*base.Device {
    const device = try SoftDevice.create(interface.instance, interface, allocator, infos);
    return &device.interface;
}

pub fn enumerateLayerProperties(_: *const Interface, count: *u32, p_properties: ?[*]vk.LayerProperties) VkError!void {
    count.* = 0;
    _ = p_properties;
}

pub fn enumerateExtensionProperties(_: *const Interface, layer_name: ?[]const u8, count: *u32, p_properties: ?[*]vk.ExtensionProperties) VkError!void {
    if (layer_name) |_| {
        return VkError.LayerNotPresent;
    }

    const available = extensions.len;
    if (p_properties) |properties| {
        const write_count = @min(count.*, available);
        for (extensions[0..write_count], properties[0..write_count]) |ext, *prop| {
            prop.* = ext;
        }
        count.* = @intCast(write_count);
        if (write_count < available) return VkError.Incomplete;
    } else {
        count.* = @intCast(available);
    }
}

pub fn getFormatProperties(interface: *Interface, format: vk.Format) VkError!vk.FormatProperties {
    _ = interface;
    var properties: vk.FormatProperties = .{};

    switch (format) {
        // Formats which can be sampled *and* filtered
        .r4g4b4a4_unorm_pack16,
        .b4g4r4a4_unorm_pack16,
        .a4r4g4b4_unorm_pack16,
        .a4b4g4r4_unorm_pack16,
        .r5g6b5_unorm_pack16,
        .b5g6r5_unorm_pack16,
        .r5g5b5a1_unorm_pack16,
        .b5g5r5a1_unorm_pack16,
        .a1r5g5b5_unorm_pack16,
        .r8_unorm,
        .r8_srgb,
        .r8_snorm,
        .r8g8_unorm,
        .r8g8_srgb,
        .r8g8_snorm,
        .r8g8b8a8_unorm,
        .r8g8b8a8_snorm,
        .r8g8b8a8_srgb,
        .b8g8r8a8_unorm,
        .b8g8r8a8_srgb,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_snorm_pack32,
        .a8b8g8r8_srgb_pack32,
        .a2b10g10r10_unorm_pack32,
        .a2r10g10b10_unorm_pack32,
        .r16_unorm,
        .r16_snorm,
        .r16_sfloat,
        .r16g16_unorm,
        .r16g16_snorm,
        .r16g16_sfloat,
        .r16g16b16a16_unorm,
        .r16g16b16a16_snorm,
        .r16g16b16a16_sfloat,
        .r32_sfloat,
        .r32g32_sfloat,
        .r32g32b32a32_sfloat,
        .b10g11r11_ufloat_pack32,
        .e5b9g9r9_ufloat_pack32,
        .bc1_rgb_unorm_block,
        .bc1_rgb_srgb_block,
        .bc1_rgba_unorm_block,
        .bc1_rgba_srgb_block,
        .bc2_unorm_block,
        .bc2_srgb_block,
        .bc3_unorm_block,
        .bc3_srgb_block,
        .bc4_unorm_block,
        .bc4_snorm_block,
        .bc5_unorm_block,
        .bc5_snorm_block,
        .bc6h_ufloat_block,
        .bc6h_sfloat_block,
        .bc7_unorm_block,
        .bc7_srgb_block,
        //.etc2_r8g8b8_unorm_block,
        //.etc2_r8g8b8_srgb_block,
        //.etc2_r8g8b8a1_unorm_block,
        //.etc2_r8g8b8a1_srgb_block,
        //.etc2_r8g8b8a8_unorm_block,
        //.etc2_r8g8b8a8_srgb_block,
        //.eac_r11_unorm_block,
        //.eac_r11_snorm_block,
        //.eac_r11g11_unorm_block,
        //.eac_r11g11_snorm_block,
        //.astc_4x_4_unorm_block,
        //.astc_5x_4_unorm_block,
        //.astc_5x_5_unorm_block,
        //.astc_6x_5_unorm_block,
        //.astc_6x_6_unorm_block,
        //.astc_8x_5_unorm_block,
        //.astc_8x_6_unorm_block,
        //.astc_8x_8_unorm_block,
        //.astc_1_0x_5_unorm_block,
        //.astc_1_0x_6_unorm_block,
        //.astc_1_0x_8_unorm_block,
        //.astc_1_0x_10_unorm_block,
        //.astc_1_2x_10_unorm_block,
        //.astc_1_2x_12_unorm_block,
        //.astc_4x_4_srgb_block,
        //.astc_5x_4_srgb_block,
        //.astc_5x_5_srgb_block,
        //.astc_6x_5_srgb_block,
        //.astc_6x_6_srgb_block,
        //.astc_8x_5_srgb_block,
        //.astc_8x_6_srgb_block,
        //.astc_8x_8_srgb_block,
        //.astc_1_0x_5_srgb_block,
        //.astc_1_0x_6_srgb_block,
        //.astc_1_0x_8_srgb_block,
        //.astc_1_0x_10_srgb_block,
        //.astc_1_2x_10_srgb_block,
        //.astc_1_2x_12_srgb_block,
        .d16_unorm,
        .d32_sfloat,
        .d32_sfloat_s8_uint,
        => {
            properties.optimal_tiling_features.blit_src = true;
            properties.optimal_tiling_features.sampled_image = true;
            properties.optimal_tiling_features.transfer_dst = true;
            properties.optimal_tiling_features.transfer_src = true;
            properties.optimal_tiling_features.sampled_image_filter_linear = true;
        },

        // Formats which can be sampled, but don't support filtering
        .r8_uint,
        .r8_sint,
        .r8g8_uint,
        .r8g8_sint,
        .r8g8b8a8_uint,
        .r8g8b8a8_sint,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_sint_pack32,
        .a2b10g10r10_uint_pack32,
        .a2r10g10b10_uint_pack32,
        .r16_uint,
        .r16_sint,
        .r16g16_uint,
        .r16g16_sint,
        .r16g16b16a16_uint,
        .r16g16b16a16_sint,
        .r32_uint,
        .r32_sint,
        .r32g32_uint,
        .r32g32_sint,
        .r32g32b32a32_uint,
        .r32g32b32a32_sint,
        .s8_uint,
        => {
            properties.optimal_tiling_features.blit_src = true;
            properties.optimal_tiling_features.sampled_image = true;
            properties.optimal_tiling_features.transfer_dst = true;
            properties.optimal_tiling_features.transfer_src = true;
        },

        // YCbCr formats
        .g8_b8_r8_3plane_420_unorm,
        .g8_b8r8_2plane_420_unorm,
        .g10x6_b10x6r10x6_2plane_420_unorm_3pack16,
        => {
            properties.optimal_tiling_features.sampled_image = true;
            properties.optimal_tiling_features.sampled_image_filter_linear = true;
            properties.optimal_tiling_features.sampled_image_ycbcr_conversion_linear_filter = true;
            properties.optimal_tiling_features.transfer_src = true;
            properties.optimal_tiling_features.transfer_dst = true;
            properties.optimal_tiling_features.cosited_chroma_samples = true;
        },
        else => {},
    }

    switch (format) {
        .bc1_rgb_unorm_block,
        .bc1_rgb_srgb_block,
        .bc1_rgba_unorm_block,
        .bc1_rgba_srgb_block,
        .bc2_unorm_block,
        .bc2_srgb_block,
        .bc3_unorm_block,
        .bc3_srgb_block,
        .bc4_unorm_block,
        .bc4_snorm_block,
        .bc5_unorm_block,
        .bc5_snorm_block,
        .bc6h_ufloat_block,
        .bc6h_sfloat_block,
        .bc7_unorm_block,
        .bc7_srgb_block,
        => {
            properties.optimal_tiling_features.blit_src = true;
            properties.optimal_tiling_features.sampled_image = true;
            properties.optimal_tiling_features.sampled_image_filter_linear = true;
            properties.optimal_tiling_features.transfer_dst = true;
            properties.optimal_tiling_features.transfer_src = true;
        },
        else => {},
    }

    switch (format) {
        // Vulkan 1.0 mandatory storage image formats supporting atomic operations
        .r32_uint,
        .r32_sint,
        => {
            properties.buffer_features.storage_texel_buffer = true;
            properties.buffer_features.storage_texel_buffer_atomic = true;
            properties.optimal_tiling_features.storage_image = true;
            properties.optimal_tiling_features.storage_image_atomic = true;
        },
        // vulkan 1.0 mandatory storage image formats
        .r8g8b8a8_unorm,
        .r8g8b8a8_snorm,
        .r8g8b8a8_uint,
        .r8g8b8a8_sint,
        .r16g16b16a16_uint,
        .r16g16b16a16_sint,
        .r16g16b16a16_sfloat,
        .r32_sfloat,
        .r32g32_uint,
        .r32g32_sint,
        .r32g32_sfloat,
        .r32g32b32a32_uint,
        .r32g32b32a32_sint,
        .r32g32b32a32_sfloat,
        .a2b10g10r10_unorm_pack32,
        .a2b10g10r10_uint_pack32,
        // vulkan 1.0 shaderstorageimageextendedformats
        .r16g16_sfloat,
        .b10g11r11_ufloat_pack32,
        .r16_sfloat,
        .r16g16b16a16_unorm,
        .r16g16_unorm,
        .r8g8_unorm,
        .r16_unorm,
        .r8_unorm,
        .r16g16b16a16_snorm,
        .r16g16_snorm,
        .r8g8_snorm,
        .r16_snorm,
        .r8_snorm,
        .r16g16_sint,
        .r8g8_sint,
        .r16_sint,
        .r8_sint,
        .r16g16_uint,
        .r8g8_uint,
        .r16_uint,
        .r8_uint,
        // additional formats not listed under "formats without shader storage format"
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_snorm_pack32,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_sint_pack32,
        .b8g8r8a8_unorm,
        .b8g8r8a8_srgb,
        => {
            properties.optimal_tiling_features.storage_image = true;
            properties.buffer_features.storage_texel_buffer = true;
        },

        else => {},
    }

    switch (format) {
        .r5g6b5_unorm_pack16,
        .a1r5g5b5_unorm_pack16,
        .r4g4b4a4_unorm_pack16,
        .b4g4r4a4_unorm_pack16,
        .a4r4g4b4_unorm_pack16,
        .a4b4g4r4_unorm_pack16,
        .b5g6r5_unorm_pack16,
        .r5g5b5a1_unorm_pack16,
        .b5g5r5a1_unorm_pack16,
        .r8_unorm,
        .r8g8_unorm,
        .r8g8b8a8_unorm,
        .r8g8b8a8_srgb,
        .b8g8r8a8_unorm,
        .b8g8r8a8_srgb,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_srgb_pack32,
        .a2b10g10r10_unorm_pack32,
        .a2r10g10b10_unorm_pack32,
        .r16_sfloat,
        .r16g16_sfloat,
        .r16g16b16a16_sfloat,
        .r32_sfloat,
        .r32g32_sfloat,
        .r32g32b32a32_sfloat,
        .b10g11r11_ufloat_pack32,
        .r8_uint,
        .r8_sint,
        .r8g8_uint,
        .r8g8_sint,
        .r8g8b8a8_uint,
        .r8g8b8a8_sint,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_sint_pack32,
        .a2b10g10r10_uint_pack32,
        .a2r10g10b10_uint_pack32,
        .r16_unorm,
        .r16_uint,
        .r16_sint,
        .r16g16_unorm,
        .r16g16_uint,
        .r16g16_sint,
        .r16g16b16a16_unorm,
        .r16g16b16a16_uint,
        .r16g16b16a16_sint,
        .r32_uint,
        .r32_sint,
        .r32g32_uint,
        .r32g32_sint,
        .r32g32b32a32_uint,
        .r32g32b32a32_sint,
        => {
            properties.optimal_tiling_features.color_attachment = true;
            properties.optimal_tiling_features.blit_dst = true;
        },
        .s8_uint,
        .d16_unorm,
        .d32_sfloat, // note: either vk_format_d32_sfloat or vk_format_x8_d24_unorm_pack32 must be supported
        .d32_sfloat_s8_uint,
        => { // note: either vk_format_d24_unorm_s8_uint or vk_format_d32_sfloat_s8_uint must be supported
            properties.optimal_tiling_features.depth_stencil_attachment = true;
        },

        else => {},
    }

    if (base.format.supportsColorAttachemendBlend(format)) {
        properties.optimal_tiling_features.color_attachment_blend = true;
    }

    switch (format) {
        .r8_unorm,
        .r8_snorm,
        .r8_uscaled,
        .r8_sscaled,
        .r8_uint,
        .r8_sint,
        .r8g8_unorm,
        .r8g8_snorm,
        .r8g8_uscaled,
        .r8g8_sscaled,
        .r8g8_uint,
        .r8g8_sint,
        .r8g8b8a8_unorm,
        .r8g8b8a8_snorm,
        .r8g8b8a8_uscaled,
        .r8g8b8a8_sscaled,
        .r8g8b8a8_uint,
        .r8g8b8a8_sint,
        .b8g8r8a8_unorm,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_snorm_pack32,
        .a8b8g8r8_uscaled_pack32,
        .a8b8g8r8_sscaled_pack32,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_sint_pack32,
        .a2r10g10b10_unorm_pack32,
        .a2r10g10b10_snorm_pack32,
        .a2r10g10b10_uint_pack32,
        .a2r10g10b10_sint_pack32,
        .a2b10g10r10_unorm_pack32,
        .a2b10g10r10_snorm_pack32,
        .a2b10g10r10_uint_pack32,
        .a2b10g10r10_sint_pack32,
        .r16_unorm,
        .r16_snorm,
        .r16_uscaled,
        .r16_sscaled,
        .r16_uint,
        .r16_sint,
        .r16_sfloat,
        .r16g16_unorm,
        .r16g16_snorm,
        .r16g16_uscaled,
        .r16g16_sscaled,
        .r16g16_uint,
        .r16g16_sint,
        .r16g16_sfloat,
        .r16g16b16a16_unorm,
        .r16g16b16a16_snorm,
        .r16g16b16a16_uscaled,
        .r16g16b16a16_sscaled,
        .r16g16b16a16_uint,
        .r16g16b16a16_sint,
        .r16g16b16a16_sfloat,
        .r32_uint,
        .r32_sint,
        .r32_sfloat,
        .r32g32_uint,
        .r32g32_sint,
        .r32g32_sfloat,
        .r32g32b32_uint,
        .r32g32b32_sint,
        .r32g32b32_sfloat,
        .r32g32b32a32_uint,
        .r32g32b32a32_sint,
        .r32g32b32a32_sfloat,
        => properties.buffer_features.vertex_buffer = true,
        else => {},
    }

    switch (format) {
        // Vulkan 1.1 mandatory
        .r8_unorm,
        .r8_snorm,
        .r8_uint,
        .r8_sint,
        .r8g8_unorm,
        .r8g8_snorm,
        .r8g8_uint,
        .r8g8_sint,
        .r8g8b8a8_unorm,
        .r8g8b8a8_snorm,
        .r8g8b8a8_uint,
        .r8g8b8a8_sint,
        .b8g8r8a8_unorm,
        .a8b8g8r8_unorm_pack32,
        .a8b8g8r8_snorm_pack32,
        .a8b8g8r8_uint_pack32,
        .a8b8g8r8_sint_pack32,
        .a2b10g10r10_unorm_pack32,
        .a2b10g10r10_uint_pack32,
        .r16_uint,
        .r16_sint,
        .r16_sfloat,
        .r16g16_uint,
        .r16g16_sint,
        .r16g16_sfloat,
        .r16g16b16a16_uint,
        .r16g16b16a16_sint,
        .r16g16b16a16_sfloat,
        .r32_uint,
        .r32_sint,
        .r32_sfloat,
        .r32g32_uint,
        .r32g32_sint,
        .r32g32_sfloat,
        .r32g32b32a32_uint,
        .r32g32b32a32_sint,
        .r32g32b32a32_sfloat,
        .b10g11r11_ufloat_pack32,
        // optional
        .a2r10g10b10_unorm_pack32,
        .a2r10g10b10_uint_pack32,
        => properties.buffer_features.uniform_texel_buffer = true,
        else => {},
    }

    if (properties.optimal_tiling_features.toInt() != 0) {
        // "Formats that are required to support VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT must also support
        //  VK_FORMAT_FEATURE_TRANSFER_SRC_BIT and VK_FORMAT_FEATURE_TRANSFER_DST_BIT."

        properties.linear_tiling_features.transfer_src = true;
        properties.linear_tiling_features.transfer_dst = true;
    }

    return properties;
}

pub fn getImageFormatProperties(
    interface: *Interface,
    format: vk.Format,
    image_type: vk.ImageType,
    tiling: vk.ImageTiling,
    usage: vk.ImageUsageFlags,
    flags: vk.ImageCreateFlags,
) VkError!vk.ImageFormatProperties {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    if (!try self.isFormatSupported(format, image_type, tiling, usage))
        return VkError.FormatNotSupported;

    var properties: vk.ImageFormatProperties = .{
        .max_extent = .{ .width = 0, .height = 0, .depth = 1 },
        .max_mip_levels = 1,
        .max_array_layers = lib.max_image_array_layers,
        .sample_counts = .{ .@"1" = true },
        .max_resource_size = std.math.maxInt(u32),
    };

    switch (image_type) {
        .@"1d" => {
            properties.max_mip_levels = lib.max_image_levels_1d;
            properties.max_extent.width = 1 << (lib.max_image_levels_1d - 1);
            properties.max_extent.height = 1;
        },
        .@"2d" => {
            if (flags.cube_compatible) {
                properties.max_mip_levels = lib.max_image_levels_cube;
                properties.max_extent.width = 1 << (lib.max_image_levels_cube - 1);
                properties.max_extent.height = 1 << (lib.max_image_levels_cube - 1);
            } else {
                properties.max_mip_levels = lib.max_image_levels_2d;
                properties.max_extent.width = 1 << (lib.max_image_levels_2d - 1);
                properties.max_extent.height = 1 << (lib.max_image_levels_2d - 1);

                const format_properties = try interface.getFormatProperties(format);
                const format_features = if (tiling == .linear) format_properties.linear_tiling_features else format_properties.optimal_tiling_features;
                if (format_features.color_attachment or format_features.depth_stencil_attachment) {
                    properties.sample_counts = .{ .@"1" = true, .@"4" = true };
                }
            }
        },
        .@"3d" => {
            properties.max_mip_levels = lib.max_image_levels_3d;
            properties.max_extent.width = 1 << (lib.max_image_levels_3d - 1);
            properties.max_extent.height = 1 << (lib.max_image_levels_3d - 1);
            properties.max_extent.depth = 1 << (lib.max_image_levels_3d - 1);
            properties.max_array_layers = 1;
        },
        else => return VkError.FormatNotSupported,
    }

    if (tiling == .linear) {
        properties.max_mip_levels = 1;
        properties.max_array_layers = 1;
        properties.sample_counts = .{ .@"1" = true };
    }

    return properties;
}

/// Soft does not support sparse images.
pub fn getSparseImageFormatProperties(
    interface: *Interface,
    format: vk.Format,
    image_type: vk.ImageType,
    samples: vk.SampleCountFlags,
    tiling: vk.ImageTiling,
    usage: vk.ImageUsageFlags,
    properties: ?[*]vk.SparseImageFormatProperties,
) VkError!u32 {
    _ = interface;
    _ = format;
    _ = image_type;
    _ = samples;
    _ = tiling;
    _ = usage;
    _ = properties;
    return 0;
}

/// Soft does not support sparse images.
pub fn getSparseImageFormatProperties2(
    interface: *Interface,
    format: vk.Format,
    image_type: vk.ImageType,
    samples: vk.SampleCountFlags,
    tiling: vk.ImageTiling,
    usage: vk.ImageUsageFlags,
    properties: ?[*]vk.SparseImageFormatProperties2,
) VkError!u32 {
    _ = interface;
    _ = format;
    _ = image_type;
    _ = samples;
    _ = tiling;
    _ = usage;
    _ = properties;
    return 0;
}

fn isFormatSupported(
    self: *Self,
    format: vk.Format,
    image_type: vk.ImageType,
    tiling: vk.ImageTiling,
    usage: vk.ImageUsageFlags,
) VkError!bool {
    const format_properties = try self.interface.getFormatProperties(format);
    const format_features = switch (tiling) {
        .linear => format_properties.linear_tiling_features,
        .optimal => format_properties.optimal_tiling_features,
        else => return false,
    };

    if (!checkFormatUsage(usage, format_features))
        return false;

    const all_recognized_usages: vk.ImageUsageFlags = .{
        .sampled = true,
        .storage = true,
        .color_attachment = true,
        .depth_stencil_attachment = true,
        .input_attachment = true,
        .transfer_src = true,
        .transfer_dst = true,
        .transient_attachment = true,
    };

    if (usage.subtract(all_recognized_usages).toInt() != 0)
        return false;

    if (usage.sampled) {
        if (tiling != .linear and !format_features.sampled_image)
            return false;
    }

    if (tiling == .linear) {
        if (image_type != .@"2d")
            return false;
        if (base.format.isDepth(format) or base.format.isStencil(format))
            return false;
    }

    return true;
}

fn checkFormatUsage(usage: vk.ImageUsageFlags, features: vk.FormatFeatureFlags) bool {
    if (usage.sampled and !features.sampled_image)
        return false;
    if (usage.storage and !features.storage_image)
        return false;
    if (usage.color_attachment and !features.color_attachment)
        return false;
    if (usage.depth_stencil_attachment and !features.depth_stencil_attachment)
        return false;
    if (usage.input_attachment and !(features.color_attachment or features.depth_stencil_attachment))
        return false;
    if (usage.transfer_src and !features.transfer_src)
        return false;
    if (usage.transfer_dst and !features.transfer_dst)
        return false;
    return true;
}

pub fn getSurfaceSupportKHR(_: *Interface, _: u32, _: *SurfaceKHR) VkError!bool {
    return true;
}

fn cpuName(io: std.Io, buffer: []u8) ?[]const u8 {
    switch (builtin.os.tag) {
        .macos, .ios, .freebsd => {
            var len = buffer.len;
            const key = if (builtin.os.tag == .freebsd) "hw.model" else "machdep.cpu.brand_string";
            if (std.c.sysctlbyname(key, buffer.ptr, &len, null, 0) == 0) {
                const name = std.mem.trim(u8, buffer[0..len], " \t\r\n\x00");
                if (name.len != 0)
                    return name;
            }
        },
        .linux => {
            const info = std.Io.Dir.cwd().readFile(io, "/proc/cpuinfo", buffer) catch return null;
            var lines = std.mem.splitScalar(u8, info, '\n');
            while (lines.next()) |line| {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const key = std.mem.trim(u8, line[0..colon], " \t");
                if (std.mem.eql(u8, key, "model name") or std.mem.eql(u8, key, "Hardware") or std.mem.eql(u8, key, "cpu model")) {
                    const name = std.mem.trim(u8, line[colon + 1 ..], " \t\r");

                    if (name.len != 0)
                        return name;
                }
            }
        },
        else => {},
    }
    return null;
}

const CpuidRegs = packed struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
};

fn cpuid(leaf_id: u32, subleaf_id: u32) CpuidRegs {
    comptime {
        switch (builtin.cpu.arch) {
            .x86, .x86_64 => {},
            else => @compileError("cpuid is only available on x86/x86_64"),
        }
    }

    var eax: u32 = 0;
    var ebx: u32 = 0;
    var ecx: u32 = 0;
    var edx: u32 = 0;

    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf_id),
          [_] "{ecx}" (subleaf_id),
    );

    return .{
        .eax = eax,
        .ebx = ebx,
        .ecx = ecx,
        .edx = edx,
    };
}

fn writeU32Le(dst: []u8, offset: usize, value: u32) void {
    dst[offset + 0] = @truncate(value);
    dst[offset + 1] = @truncate(value >> 8);
    dst[offset + 2] = @truncate(value >> 16);
    dst[offset + 3] = @truncate(value >> 24);
}
