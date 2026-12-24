const std = @import("std");
const base = @import("base");
const shader_ir = @import("shader_ir");
const vk = @import("vulkan");

const SoftBufferView = @import("../SoftBufferView.zig");
const SoftImageView = @import("../SoftImageView.zig");
const SoftPipeline = @import("../SoftPipeline.zig");
const SoftSampler = @import("../SoftSampler.zig");
const ExecutionDevice = @import("Device.zig");
const Renderer = @import("Renderer.zig");
const blitter = @import("blitter/blitter.zig");
const Program = @import("runtime/Program.zig");
const RegisterFile = @import("runtime/RegisterFile.zig");
const simd = @import("runtime/simd.zig");

const VkError = base.VkError;
const ir = shader_ir.ir;

pub const batch_width = simd.lane_count;

pub const RunData = struct {
    allocator: std.mem.Allocator,
    pipeline: *SoftPipeline,
    batch_id: usize,
    batch_size: usize,
    vertex_count: usize,
    invocation_indices: ?[]const usize = null,
    first_vertex: usize,
    first_instance: usize,
    indices: ?[]const u32,
    primitive_restart: ?[]const bool,
    instance_index: usize,
    draw_call: *Renderer.DrawCall,
};

pub fn runWrapper(data: RunData) void {
    @call(.always_inline, runInline, .{data}) catch |err| {
        std.log.scoped(.VertexDispatcher).err("Shader runtime caught a '{s}'", .{@errorName(err)});
        if (comptime base.config.logs == .verbose) {
            if (@errorReturnTrace()) |trace| {
                std.debug.dumpErrorReturnTrace(trace);
            }
        }
    };
}

pub fn runInline(data: RunData) VkError!void {
    const allocator = data.allocator;
    const pipeline = data.pipeline;
    const shader = pipeline.stages.getPtrAssertContains(.vertex);
    const batch_id = data.batch_id;
    const batch_size = data.batch_size;
    const vertex_count = data.vertex_count;
    const invocation_indices = data.invocation_indices;
    const invocation_count = if (invocation_indices) |items| items.len else vertex_count;
    const first_vertex = data.first_vertex;
    const first_instance = data.first_instance;
    const indices = data.indices;
    const primitive_restart = data.primitive_restart;
    const instance_index = data.instance_index;
    const draw_call = data.draw_call;
    if (batch_id >= shader.runtimes.len or batch_size == 0)
        return VkError.InvalidPipelineDrv;

    const slot = &shader.runtimes[batch_id];
    const io = draw_call.renderer.device.interface.io();
    slot.mutex.lock(io) catch return VkError.DeviceLost;
    defer slot.mutex.unlock(io);

    var input_ns: u64 = 0;
    var shader_ns: u64 = 0;
    var output_ns: u64 = 0;
    var invocations: u64 = 0;
    var instructions: u64 = 0;
    var fast_path_instructions: u64 = 0;
    var waves: u64 = 0;
    var full_waves: u64 = 0;
    defer if (comptime base.config.soft_profile) {
        Renderer.DrawProfile.add(&draw_call.profile.vertex_input_ns, input_ns);
        Renderer.DrawProfile.add(&draw_call.profile.vertex_shader_ns, shader_ns);
        Renderer.DrawProfile.add(&draw_call.profile.vertex_output_ns, output_ns);
        Renderer.DrawProfile.add(&draw_call.profile.vertex_invocations, invocations);
        Renderer.DrawProfile.add(&draw_call.profile.vertex_instructions, instructions);
        Renderer.DrawProfile.add(&draw_call.profile.vertex_fast_path_instructions, fast_path_instructions);
        Renderer.DrawProfile.add(&draw_call.profile.vertex_waves, waves);
        Renderer.DrawProfile.add(&draw_call.profile.vertex_full_waves, full_waves);
    };

    const resource_buffers = allocator.alloc(?[]u8, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    defer allocator.free(resource_buffers);
    @memset(resource_buffers, null);

    for (shader.program.resources, resource_buffers) |optional_resource, *buffer| {
        const resource = optional_resource orelse continue;
        if (resource.kind == .storage_buffer or resource.kind == .uniform_buffer)
            buffer.* = try ExecutionDevice.mapBuffer(draw_call.renderer.state, resource.set, resource.binding, resource.array_element);
    }

    const resource_texel_buffers = allocator.alloc(?*SoftBufferView, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    defer allocator.free(resource_texel_buffers);
    @memset(resource_texel_buffers, null);

    for (shader.program.resources, resource_texel_buffers) |optional_resource, *buffer_view| {
        const resource = optional_resource orelse continue;
        if (resource.kind == .uniform_texel_buffer or resource.kind == .storage_texel_buffer)
            buffer_view.* = try ExecutionDevice.mapTexelBuffer(draw_call.renderer.state, resource.set, resource.binding, resource.array_element);
    }

    const resource_images = allocator.alloc(?*SoftImageView, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    defer allocator.free(resource_images);
    @memset(resource_images, null);

    for (shader.program.resources, resource_images) |optional_resource, *image| {
        const resource = optional_resource orelse continue;
        image.* = switch (resource.kind) {
            .sampled_image => try ExecutionDevice.mapSampledImage(draw_call.renderer.state, resource.set, resource.binding, resource.array_element),
            .storage_image => try ExecutionDevice.mapStorageImage(draw_call.renderer.state, resource.set, resource.binding, resource.array_element),
            else => null,
        };
    }

    const resource_samplers = allocator.alloc(?*SoftSampler, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    defer allocator.free(resource_samplers);
    @memset(resource_samplers, null);

    for (shader.program.resources, resource_samplers) |optional_resource, *sampler| {
        const resource = optional_resource orelse continue;
        if (resource.kind == .sampler)
            sampler.* = try ExecutionDevice.mapSampler(draw_call.renderer.state, resource.set, resource.binding, resource.array_element);
    }

    const invocations_per_wave: usize = if (shader.program.uses_atomics) 1 else simd.lane_count;
    const wave_stride = std.math.mul(usize, batch_size, invocations_per_wave) catch return VkError.ValidationFailed;
    var wave_base = std.math.mul(usize, batch_id, invocations_per_wave) catch return VkError.ValidationFailed;

    while (wave_base < invocation_count) : (wave_base += wave_stride) {
        var mask: simd.LaneMask = 0;
        for (0..invocations_per_wave) |lane| {
            const work_index = wave_base + lane;
            if (work_index >= invocation_count)
                continue;
            const invocation_index = if (invocation_indices) |items| items[work_index] else work_index;

            const output = &draw_call.vertices[(instance_index * vertex_count) + invocation_index];
            if (primitive_restart) |restart| {
                if (restart[invocation_index]) {
                    output.primitive_restart = true;
                    continue;
                }
            }
            mask |= @as(simd.LaneMask, 1) << @intCast(lane);
        }
        if (mask == 0)
            continue;

        slot.runtime.resetWave(&shader.program, mask, mask);
        const input_timer = if (comptime base.config.soft_profile) std.Io.Timestamp.now(io, .real) else undefined;
        for (0..simd.lane_count) |lane| {
            const bit = @as(simd.LaneMask, 1) << @intCast(lane);
            if ((mask & bit) == 0)
                continue;
            const work_index = wave_base + lane;
            const invocation_index = if (invocation_indices) |items| items[work_index] else work_index;
            const vertex_index: u32 = if (indices) |draw_indices| draw_indices[invocation_index] else @intCast(first_vertex + invocation_index);
            try populateInputsLane(
                &slot.runtime.register_file,
                &shader.program,
                lane,
                pipeline,
                draw_call,
                vertex_index,
                @intCast(first_instance + instance_index),
            );
        }
        if (comptime base.config.soft_profile)
            input_ns += Renderer.profileElapsedNs(input_timer, io);

        const shader_timer = if (comptime base.config.soft_profile) std.Io.Timestamp.now(io, .real) else undefined;
        const outcome = slot.runWave(&shader.program, .{
            .resource_buffers = resource_buffers,
            .resource_texel_buffers = resource_texel_buffers,
            .resource_images = resource_images,
            .resource_samplers = resource_samplers,
            .push_constants = draw_call.renderer.state.push_constant_blob[0..],
            .robust_buffer_access = pipeline.interface.owner.enabled_robust_buffer_access,
        }) catch return VkError.Unknown;
        if (outcome.barrier_mask != 0)
            return VkError.Unknown;

        if (comptime base.config.soft_profile) {
            shader_ns += Renderer.profileElapsedNs(shader_timer, io);
            invocations += @popCount(mask);
            instructions += slot.runtime.executedSteps();
            fast_path_instructions += slot.runtime.fastPathExecutedSteps();
            waves += 1;
            if (mask == simd.full_lane_mask)
                full_waves += 1;
        }

        const output_timer = if (comptime base.config.soft_profile) std.Io.Timestamp.now(io, .real) else undefined;
        for (0..simd.lane_count) |lane| {
            const bit = @as(simd.LaneMask, 1) << @intCast(lane);
            if ((outcome.returned_mask & bit) == 0)
                continue;
            const work_index = wave_base + lane;
            const invocation_index = if (invocation_indices) |items| items[work_index] else work_index;
            const output = &draw_call.vertices[(instance_index * vertex_count) + invocation_index];
            try collectOutputsLane(&slot.runtime.register_file, &shader.program, lane, pipeline, output);
        }
        if (comptime base.config.soft_profile)
            output_ns += Renderer.profileElapsedNs(output_timer, io);
    }
}

fn populateInputsLane(registers: *RegisterFile, program: *const Program, lane: usize, pipeline: *SoftPipeline, draw_call: *Renderer.DrawCall, vertex_index: u32, instance_index: u32) VkError!void {
    for (program.interfaces, 0..) |optional_binding, index| {
        const binding = optional_binding orelse continue;
        if (binding.direction != .input)
            continue;

        const variable = ir.id.InterfaceVariableId.fromIndex(index);
        var values: [255]u32 = @splat(0);
        switch (binding.semantic) {
            .builtin => |builtin| values[0] = switch (builtin) {
                .vertex_index => vertex_index,
                .instance_index => instance_index,
                else => return VkError.InvalidPipelineDrv,
            },
            .location => {
                if (!binding.validLocation()) return VkError.ValidationFailed;
                var cached_location: ?u32 = null;
                var attribute_words: [4]u32 = @splat(0);
                for (binding.words, 0..) |word, word_index| {
                    if (cached_location == null or cached_location.? != word.location) {
                        cached_location = word.location;
                        attribute_words = @splat(0);
                        const attribute = findAttribute(
                            pipeline.interface.mode.graphics.input_assembly.attribute_description orelse &.{},
                            word.location,
                        ) orelse continue;

                        const binding_description = findBinding(
                            pipeline.interface.mode.graphics.input_assembly.binding_description orelse return VkError.ValidationFailed,
                            attribute.binding,
                        ) orelse return VkError.ValidationFailed;

                        const vertex_buffer = draw_call.renderer.state.data.graphics.vertex_buffers[attribute.binding];
                        const buffer = vertex_buffer.buffer;
                        const memory = buffer.interface.memory orelse return VkError.InvalidDeviceMemoryDrv;
                        const input_index = switch (binding_description.input_rate) {
                            .vertex => @as(usize, vertex_index),
                            .instance => @as(usize, instance_index),
                            else => return VkError.ValidationFailed,
                        };

                        const offset = buffer.interface.offset + vertex_buffer.offset + binding_description.stride * input_index + attribute.offset;
                        const input_size = base.format.texelSize(attribute.format);
                        var robust_bytes: [64]u8 = @splat(0);
                        if (input_size > robust_bytes.len)
                            return VkError.Unknown;

                        if (offset < memory.size) {
                            const available = @min(input_size, @as(usize, @intCast(memory.size - offset)));
                            const mapped = memory.map(offset, available) catch &.{};
                            @memcpy(robust_bytes[0..mapped.len], mapped);
                        }

                        attribute_words = if (base.format.isUnnormalizedInteger(attribute.format))
                            blitter.readInt4(robust_bytes[0..input_size], attribute.format)
                        else
                            @bitCast(blitter.readFloat4(robust_bytes[0..input_size], attribute.format));
                    }
                    values[word_index] = attribute_words[word.component];
                }
            },
        }
        registers.writeInputLane(program, lane, variable, values[0..binding.span.components]) catch return VkError.Unknown;
    }
}

fn collectOutputsLane(registers: *const RegisterFile, program: *const Program, lane: usize, pipeline: *const SoftPipeline, output: *Renderer.Vertex) VkError!void {
    for (program.interfaces, 0..) |optional_binding, index| {
        const binding = optional_binding orelse continue;

        if (binding.direction != .output)
            continue;
        if (binding.span.kind == .mixed and binding.semantic != .location)
            return VkError.InvalidPipelineDrv;

        const variable = ir.id.InterfaceVariableId.fromIndex(index);
        var values: [255]u32 = @splat(0);
        registers.readOutputLane(program, lane, variable, values[0..binding.span.components]) catch return VkError.Unknown;
        switch (binding.semantic) {
            .builtin => |builtin| switch (builtin) {
                .position => {
                    if (binding.span.components != 4) return VkError.ValidationFailed;
                    @memcpy(std.mem.asBytes(&output.position), std.mem.sliceAsBytes(values[0..4]));
                },
                .point_size => output.point_size = @bitCast(values[0]),
                else => return VkError.InvalidPipelineDrv,
            },
            .location => {
                if (!binding.validLocation()) return VkError.ValidationFailed;

                for (values[0..binding.span.components], binding.words) |value, word| {
                    const interpolation = pipeline.fragment_interpolation[word.location][word.component];
                    output.packed_outputs[word.location][word.component] = .{
                        .word = value,
                        .interpolation_type = switch (binding.span.kind) {
                            .signed_integer, .unsigned_integer, .boolean, .mixed => .flat,
                            .floating => interpolation.interpolation_type,
                        },
                        .centroid = interpolation.centroid,
                    };
                }
            },
        }
    }
}

fn findAttribute(attributes: []const vk.VertexInputAttributeDescription, location: u32) ?vk.VertexInputAttributeDescription {
    for (attributes) |attribute| {
        if (attribute.location == location)
            return attribute;
    }
    return null;
}

fn findBinding(bindings: []const vk.VertexInputBindingDescription, binding: u32) ?vk.VertexInputBindingDescription {
    for (bindings) |description| {
        if (description.binding == binding)
            return description;
    }
    return null;
}
