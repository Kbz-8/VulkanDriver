const std = @import("std");
const vk = @import("vulkan");
const base = @import("base");
const shader_types = @import("../../shader_types.zig");
const shader_ir = @import("shader_ir");

const ExecutionDevice = @import("../Device.zig");
const Renderer = @import("../Renderer.zig");
const Program = @import("../runtime/Program.zig");
const Runtime = @import("../runtime/interpreter/Runtime.zig");
const Shader = @import("../runtime/interpreter/Shader.zig");
const SoftBufferView = @import("../../SoftBufferView.zig");
const SoftImageView = @import("../../SoftImageView.zig");
const SoftSampler = @import("../../SoftSampler.zig");
const common = @import("dispatcher.zig");
const rasterizer_common = @import("../rasterizer/common.zig");
const VkError = base.VkError;
const RuntimeError = common.RuntimeError;
const InterfaceVariableId = shader_ir.ir.id.InterfaceVariableId;

pub fn prepareDraw(allocator: std.mem.Allocator, draw_call: *Renderer.DrawCall) VkError!void {
    const state = draw_call.renderer.state;
    const pipeline = state.pipeline orelse return VkError.InvalidPipelineDrv;
    const shader = pipeline.stages.getPtr(.fragment) orelse return;
    const program = &shader.program;
    if (program.stage != .fragment or program.uses_control_barriers or program.workgroup_memory_size != 0)
        return VkError.ValidationFailed;

    const buffers = allocator.alloc(?[]u8, program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(buffers);
    @memset(buffers, null);

    const images = allocator.alloc(?*SoftImageView, program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(images);
    @memset(images, null);

    const samplers = allocator.alloc(?*SoftSampler, program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(samplers);
    @memset(samplers, null);

    for (program.resources, buffers, images, samplers) |optional_resource, *buffer, *image, *sampler| {
        const resource = optional_resource orelse continue;
        switch (resource.kind) {
            .uniform_buffer, .storage_buffer => buffer.* = try ExecutionDevice.mapBuffer(state, resource.set, resource.binding, resource.array_element),
            .sampled_image => image.* = try ExecutionDevice.mapSampledImage(state, resource.set, resource.binding, resource.array_element),
            .storage_image => image.* = try ExecutionDevice.mapStorageImage(state, resource.set, resource.binding, resource.array_element),
            // Texel-buffer bindings have a per-worker lifetime, separate from image views
            .uniform_texel_buffer, .storage_texel_buffer => {},
            .sampler => sampler.* = try ExecutionDevice.mapSampler(state, resource.set, resource.binding, resource.array_element),
        }
    }

    draw_call.fragment_resources = .{
        .buffers = buffers,
        .images = images,
        .samplers = samplers,
    };
}

pub fn finishDraw(allocator: std.mem.Allocator, draw_call: *Renderer.DrawCall) void {
    const resources = &draw_call.fragment_resources;
    if (resources.buffers.len != 0)
        allocator.free(resources.buffers);
    if (resources.images.len != 0)
        allocator.free(resources.images);
    if (resources.samplers.len != 0)
        allocator.free(resources.samplers);
    resources.* = .{};
}

pub const Worker = struct {
    draw_call: *Renderer.DrawCall,
    program: *const Program,
    slot: *Shader.RuntimeSlot,
    io: std.Io,
    resource_texel_buffers: []?*SoftBufferView = &.{},
    input_ns: u64 = 0,
    shader_ns: u64 = 0,
    output_ns: u64 = 0,
    coverage_ns: u64 = 0,
    depth_ns: u64 = 0,
    interpolation_ns: u64 = 0,
    target_output_ns: u64 = 0,
    invocations: u64 = 0,
    instructions: u64 = 0,
    fast_path_instructions: u64 = 0,
    waves: u64 = 0,
    full_waves: u64 = 0,

    pub fn release(self: *Worker) void {
        if (comptime base.config.soft_profile) {
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_input_ns, self.input_ns);
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_shader_ns, self.shader_ns);
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_output_ns, self.output_ns);
            Renderer.DrawProfile.add(&self.draw_call.profile.raster_coverage_ns, self.coverage_ns);
            Renderer.DrawProfile.add(&self.draw_call.profile.raster_depth_ns, self.depth_ns);
            Renderer.DrawProfile.add(&self.draw_call.profile.raster_interpolation_ns, self.interpolation_ns);
            Renderer.DrawProfile.add(&self.draw_call.profile.raster_target_output_ns, self.target_output_ns);
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_invocations, self.invocations);
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_instructions, self.instructions);
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_fast_path_instructions, self.fast_path_instructions);
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_waves, self.waves);
            Renderer.DrawProfile.add(&self.draw_call.profile.fragment_full_waves, self.full_waves);
        }
        if (self.resource_texel_buffers.len != 0)
            self.draw_call.renderer.device.interface.device_allocator.allocator().free(self.resource_texel_buffers);
        self.resource_texel_buffers = &.{};
        self.slot.mutex.unlock(self.io);
    }
};

pub fn acquireWorker(draw_call: *Renderer.DrawCall, batch_id: usize) VkError!Worker {
    const pipeline = draw_call.renderer.state.pipeline orelse return VkError.InvalidPipelineDrv;
    const shader = pipeline.stages.getPtr(.fragment) orelse return VkError.InvalidPipelineDrv;
    if (batch_id >= shader.runtimes.len)
        return VkError.InvalidPipelineDrv;

    const allocator = draw_call.renderer.device.interface.device_allocator.allocator();
    const resource_texel_buffers = allocator.alloc(?*SoftBufferView, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(resource_texel_buffers);
    @memset(resource_texel_buffers, null);

    for (shader.program.resources, resource_texel_buffers) |optional_resource, *buffer_view| {
        const resource = optional_resource orelse continue;
        if (resource.kind == .uniform_texel_buffer or resource.kind == .storage_texel_buffer)
            buffer_view.* = try ExecutionDevice.mapTexelBuffer(draw_call.renderer.state, resource.set, resource.binding, resource.array_element);
    }

    const io = draw_call.renderer.device.interface.io();
    const slot = &shader.runtimes[batch_id];
    slot.mutex.lock(io) catch return VkError.DeviceLost;
    return .{
        .draw_call = draw_call,
        .program = &shader.program,
        .slot = slot,
        .io = io,
        .resource_texel_buffers = resource_texel_buffers,
    };
}

pub const WaveInvocation = struct {
    position: base.zm.F32x4,
    inputs: common.FragmentInputs,
    sample_id: u32 = 0,
    sample_mask: vk.SampleMask = 1,
    front_face: bool = true,
    point_coord: @Vector(2, f32) = @splat(0.0),
};

pub const WaveResult = struct {
    outputs: rasterizer_common.FragmentWaveOutputs,
    output_components: [shader_types.max_output_locations]u4,
    depths: @Vector(Runtime.lane_count, f32),
    depth_mask: Runtime.LaneMask,
    sample_masks: @Vector(Runtime.lane_count, u32),
    sample_mask_written: bool,
    returned_mask: Runtime.LaneMask,
    discarded_mask: Runtime.LaneMask,

    pub fn laneResult(self: *const WaveResult, lane: usize) common.InvocationResult {
        var result = emptyInvocationResult();
        for (0..shader_types.max_output_locations) |location| {
            for (0..4) |component| {
                const component_bit = @as(u4, 1) << @intCast(component);
                if ((self.output_components[location] & component_bit) == 0)
                    continue;
                const component_lanes: [Runtime.lane_count]u32 = @bitCast(self.outputs[location][component]);
                const word = component_lanes[lane];
                const offset = component * @sizeOf(u32);
                @memcpy(result.outputs[location][offset..][0..@sizeOf(u32)], std.mem.asBytes(&word));
            }
        }
        const bit = @as(Runtime.LaneMask, 1) << @intCast(lane);
        if ((self.depth_mask & bit) != 0) {
            const depth_lanes: [Runtime.lane_count]f32 = @bitCast(self.depths);
            result.depth = depth_lanes[lane];
        }
        if (self.sample_mask_written) {
            const sample_masks: [Runtime.lane_count]u32 = @bitCast(self.sample_masks);
            result.sample_mask = sample_masks[lane];
        }
        return result;
    }
};

pub fn shaderWave(worker: *Worker, invocations: *const [Runtime.lane_count]WaveInvocation, mask: Runtime.LaneMask) RuntimeError!WaveResult {
    return shaderWaveMasked(worker, invocations, mask, mask);
}

pub fn shaderWaveMasked(worker: *Worker, invocations: *const [Runtime.lane_count]WaveInvocation, execution_mask: Runtime.LaneMask, mask: Runtime.LaneMask) RuntimeError!WaveResult {
    const draw_call = worker.draw_call;
    const state = draw_call.renderer.state;
    const program = worker.program;
    if (program.uses_atomics and @popCount(mask) > 1) {
        var result = std.mem.zeroes(WaveResult);
        for (0..Runtime.lane_count) |lane| {
            const bit = @as(Runtime.LaneMask, 1) << @intCast(lane);
            if ((mask & bit) == 0)
                continue;

            // Helpers still execute for derivatives but only this lane may store
            const lane_execution_mask = if (program.uses_derivatives) execution_mask else bit;
            const single = try shaderWaveMasked(worker, invocations, lane_execution_mask, bit);
            const output_timer = if (comptime base.config.soft_profile) std.Io.Timestamp.now(worker.io, .real) else undefined;

            for (0..shader_types.max_output_locations) |location| {
                for (0..4) |component| {
                    const component_bit = @as(u4, 1) << @intCast(component);
                    if ((single.output_components[location] & component_bit) == 0)
                        continue;

                    var component_lanes: [Runtime.lane_count]u32 = @bitCast(result.outputs[location][component]);
                    const single_lanes: [Runtime.lane_count]u32 = @bitCast(single.outputs[location][component]);

                    component_lanes[lane] = single_lanes[lane];
                    result.outputs[location][component] = @bitCast(component_lanes);
                }
                result.output_components[location] |= single.output_components[location];
            }

            if ((single.depth_mask & bit) != 0) {
                var depth_lanes: [Runtime.lane_count]f32 = @bitCast(result.depths);
                const single_depths: [Runtime.lane_count]f32 = @bitCast(single.depths);
                depth_lanes[lane] = single_depths[lane];
                result.depths = @bitCast(depth_lanes);
            }

            if (single.sample_mask_written) {
                var sample_masks: [Runtime.lane_count]u32 = @bitCast(result.sample_masks);
                const single_sample_masks: [Runtime.lane_count]u32 = @bitCast(single.sample_masks);
                sample_masks[lane] = single_sample_masks[lane];
                result.sample_masks = @bitCast(sample_masks);
                result.sample_mask_written = true;
            }

            result.depth_mask |= single.depth_mask;
            result.returned_mask |= single.returned_mask;
            result.discarded_mask |= single.discarded_mask;

            if (comptime base.config.soft_profile)
                worker.output_ns += Renderer.profileElapsedNs(output_timer, worker.io);
        }

        return result;
    }

    const runtime = &worker.slot.runtime;
    runtime.resetWave(program, execution_mask, mask);

    const resources = draw_call.fragment_resources;
    if (resources.buffers.len != program.resources.len or
        worker.resource_texel_buffers.len != program.resources.len or
        resources.images.len != program.resources.len or
        resources.samplers.len != program.resources.len)
        return RuntimeError.InvalidShader;

    const input_timer = if (comptime base.config.soft_profile) std.Io.Timestamp.now(worker.io, .real) else undefined;
    const pipeline_mask = if (state.pipeline.?.interface.mode.graphics.multisample.sample_mask) |words|
        words[0]
    else
        std.math.maxInt(vk.SampleMask);
    for (0..Runtime.lane_count) |lane| {
        const bit = @as(Runtime.LaneMask, 1) << @intCast(lane);
        if ((execution_mask & bit) != 0)
            try writeInputsLane(program, runtime, lane, invocations[lane].position, invocations[lane].inputs, invocations[lane].sample_id, invocations[lane].sample_mask & pipeline_mask, invocations[lane].front_face, invocations[lane].point_coord);
    }
    if (comptime base.config.soft_profile)
        worker.input_ns += Renderer.profileElapsedNs(input_timer, worker.io);

    const shader_timer = if (comptime base.config.soft_profile) std.Io.Timestamp.now(worker.io, .real) else undefined;
    const outcome = runtime.runWave(program, .{
        .resource_buffers = resources.buffers,
        .resource_texel_buffers = worker.resource_texel_buffers,
        .resource_images = resources.images,
        .resource_samplers = resources.samplers,
        .push_constants = state.push_constant_blob[0..],
        .robust_buffer_access = state.pipeline.?.interface.owner.enabled_robust_buffer_access,
    }) catch |err| return mapError(err);

    if (comptime base.config.soft_profile) {
        worker.shader_ns += Renderer.profileElapsedNs(shader_timer, worker.io);
        worker.invocations += @popCount(mask);
        worker.instructions += runtime.executedSteps();
        worker.fast_path_instructions += runtime.fastPathExecutedSteps();
        worker.waves += 1;
        if (mask == Runtime.full_lane_mask)
            worker.full_waves += 1;
    }
    if (outcome.barrier_mask != 0)
        return RuntimeError.InvalidShader;

    const output_timer = if (comptime base.config.soft_profile) std.Io.Timestamp.now(worker.io, .real) else undefined;
    const results = try readOutputsWave(program, runtime);
    if (comptime base.config.soft_profile)
        worker.output_ns += Renderer.profileElapsedNs(output_timer, worker.io);

    return .{
        .outputs = results.outputs,
        .output_components = results.output_components,
        .depths = results.depths,
        .depth_mask = results.depth_mask & mask,
        .sample_masks = results.sample_masks,
        .sample_mask_written = results.sample_mask_written,
        .returned_mask = outcome.returned_mask & mask,
        .discarded_mask = outcome.discarded_mask & mask,
    };
}

pub fn shaderInvocation(
    worker: *Worker,
    position: base.zm.F32x4,
    point_coord: ?@Vector(2, f32),
    sample_id: ?u32,
    coverage_mask: vk.SampleMask,
    front_face: bool,
    inputs: common.FragmentInputs,
    derivative_inputs: ?common.DerivativeInputs,
) RuntimeError!common.InvocationResult {
    var invocations: [Runtime.lane_count]WaveInvocation = undefined;
    var lane: u2 = 0;
    var execution_mask: Runtime.LaneMask = 1;

    if (worker.program.uses_derivatives) {
        const helpers = derivative_inputs orelse return RuntimeError.InvalidShader;
        const quad_inputs = helpers.quad_inputs orelse return RuntimeError.InvalidShader;
        const quad_positions = helpers.quad_positions orelse return RuntimeError.InvalidShader;
        if (point_coord != null and helpers.quad_point_coords == null)
            return RuntimeError.InvalidShader;

        lane = helpers.quad_lane;

        for (invocations[0..4], quad_inputs, quad_positions, 0..) |*invocation, helper_inputs, helper_position, helper_lane|
            invocation.* = .{
                .position = helper_position,
                .inputs = helper_inputs,
                .sample_id = sample_id orelse 0,
                .sample_mask = 0,
                .front_face = front_face,
                .point_coord = if (helpers.quad_point_coords) |coords| coords[helper_lane] else @splat(0.0),
            };

        execution_mask = 0b1111;
    }

    invocations[lane] = .{
        .position = position,
        .inputs = inputs,
        .sample_id = sample_id orelse 0,
        .sample_mask = coverage_mask,
        .front_face = front_face,
        .point_coord = point_coord orelse @splat(0.0),
    };

    const observable_mask = @as(Runtime.LaneMask, 1) << lane;
    const result = try shaderWaveMasked(worker, &invocations, execution_mask, observable_mask);

    if ((result.discarded_mask & observable_mask) != 0)
        return RuntimeError.Killed;

    if ((result.returned_mask & observable_mask) == 0)
        return RuntimeError.InvalidShader;

    return result.laneResult(lane);
}

fn writeInputsLane(
    program: *const Program,
    runtime: *Runtime,
    lane: usize,
    position: base.zm.F32x4,
    inputs: common.FragmentInputs,
    sample_id: u32,
    sample_mask: vk.SampleMask,
    front_face: bool,
    point_coord: @Vector(2, f32),
) RuntimeError!void {
    for (program.interfaces, 0..) |optional_binding, index| {
        const binding = optional_binding orelse continue;
        if (binding.direction != .input)
            continue;
        var words: [255]u32 = @splat(0);
        if (binding.span.components == 0 or binding.span.components > words.len)
            return RuntimeError.InvalidShader;
        const values = words[0..binding.span.components];
        switch (binding.semantic) {
            .location => {
                try validateLocation(binding);
                for (values, binding.words) |*value, word|
                    value.* = inputs.word(word.location, word.component);
            },
            .builtin => |builtin| switch (builtin) {
                .frag_coord => {
                    if (binding.span.kind != .floating or values.len != 4)
                        return RuntimeError.InvalidShader;

                    inline for (0..4) |component|
                        values[component] = @bitCast(position[component]);
                },
                .front_facing => {
                    if (binding.span.kind != .boolean or values.len != 1)
                        return RuntimeError.InvalidShader;
                    values[0] = @intFromBool(front_face);
                },
                .point_coord => {
                    if (binding.span.kind != .floating or values.len != 2)
                        return RuntimeError.InvalidShader;
                    inline for (0..2) |component|
                        values[component] = @bitCast(point_coord[component]);
                },
                .sample_id => {
                    if ((binding.span.kind != .signed_integer and binding.span.kind != .unsigned_integer) or values.len != 1)
                        return RuntimeError.InvalidShader;
                    values[0] = sample_id;
                },
                .sample_mask => {
                    if ((binding.span.kind != .signed_integer and binding.span.kind != .unsigned_integer) or values.len != 1)
                        return RuntimeError.InvalidShader;
                    values[0] = sample_mask;
                },
                else => return RuntimeError.InvalidShader,
            },
        }
        runtime.writeInputLane(program, lane, InterfaceVariableId.fromIndex(index), values) catch |err| return mapError(err);
    }
}

const WaveOutputs = struct {
    outputs: rasterizer_common.FragmentWaveOutputs,
    output_components: [shader_types.max_output_locations]u4 = @splat(0),
    depths: @Vector(Runtime.lane_count, f32) = @splat(0.0),
    depth_mask: Runtime.LaneMask = 0,
    sample_masks: @Vector(Runtime.lane_count, u32) = @splat(0),
    sample_mask_written: bool = false,
};

fn readOutputsWave(program: *const Program, runtime: *const Runtime) RuntimeError!WaveOutputs {
    var result: WaveOutputs = .{ .outputs = undefined };
    for (program.interfaces, 0..) |optional_binding, index| {
        const binding = optional_binding orelse continue;
        if (binding.direction != .output)
            continue;
        if (binding.span.components == 0)
            return RuntimeError.InvalidShader;
        const variable = InterfaceVariableId.fromIndex(index);
        switch (binding.semantic) {
            .location => {
                try validateLocation(binding);
                for (binding.words, 0..) |word, component| {
                    result.outputs[word.location][word.component] =
                        runtime.readOutputVector(program, variable, component) catch |err| return mapError(err);
                    result.output_components[word.location] |= @as(u4, 1) << @intCast(word.component);
                }
            },
            .builtin => |builtin| switch (builtin) {
                .frag_depth => {
                    if (binding.span.kind != .floating or binding.span.components != 1)
                        return RuntimeError.InvalidShader;
                    result.depths = @bitCast(runtime.readOutputVector(program, variable, 0) catch |err| return mapError(err));
                    result.depth_mask = Runtime.full_lane_mask;
                },
                .sample_mask => {
                    if ((binding.span.kind != .signed_integer and binding.span.kind != .unsigned_integer) or binding.span.components != 1)
                        return RuntimeError.InvalidShader;
                    result.sample_masks = runtime.readOutputVector(program, variable, 0) catch |err| return mapError(err);
                    result.sample_mask_written = true;
                },
                else => return RuntimeError.InvalidShader,
            },
        }
    }
    return result;
}

fn emptyInvocationResult() common.InvocationResult {
    return .{
        .outputs = std.mem.zeroes(@FieldType(common.InvocationResult, "outputs")),
        .depth = null,
        .sample_mask = null,
    };
}

fn validateLocation(binding: Program.InterfaceBinding) RuntimeError!void {
    if (!binding.validLocation())
        return RuntimeError.InvalidShader;
}

fn mapError(err: anyerror) RuntimeError {
    return switch (err) {
        error.OutOfMemory, error.OutOfDeviceMemory, error.OutOfHostMemory => RuntimeError.OutOfMemory,
        error.BufferOutOfBounds => RuntimeError.OutOfBounds,
        error.DeviceLost => RuntimeError.Unknown,
        else => RuntimeError.InvalidShader,
    };
}
