const std = @import("std");
const base = @import("base");
const shader_ir = @import("shader_ir");

const ExecutionDevice = @import("../Device.zig");
const PipelineState = ExecutionDevice.PipelineState;
const Batch = @import("Dispatcher.zig").Batch;
const Shader = @import("../runtime/interpreter/Shader.zig");
const Program = @import("../runtime/Program.zig");
const Runtime = @import("../runtime/interpreter/Runtime.zig");
const SoftBufferView = @import("../../SoftBufferView.zig");
const SoftImageView = @import("../../SoftImageView.zig");
const SoftSampler = @import("../../SoftSampler.zig");

const VkError = base.VkError;
const ir = shader_ir.ir;

pub const Context = struct {
    shader: *Shader,
    allocator: std.mem.Allocator,
    io: std.Io,
    local_size: [3]u32,
    local_xy: usize,
    local_count: usize,
    global_id: ?ir.id.InterfaceVariableId,
    local_id: ?ir.id.InterfaceVariableId,
    local_index: ?ir.id.InterfaceVariableId,
    workgroup_id: ?ir.id.InterfaceVariableId,
    num_workgroups: ?ir.id.InterfaceVariableId,
    workgroup_size: ?ir.id.InterfaceVariableId,
    resource_buffers: []?[]u8,
    resource_texel_buffers: []?*SoftBufferView,
    resource_images: []?*SoftImageView,
    resource_samplers: []?*SoftSampler,
    push_constants: []const u8,
    robust_buffer_access: bool,

    pub fn deinit(self: *Context, allocator: std.mem.Allocator) void {
        allocator.free(self.resource_buffers);
        allocator.free(self.resource_texel_buffers);
        allocator.free(self.resource_images);
        allocator.free(self.resource_samplers);
        self.* = undefined;
    }
};

pub fn prepare(allocator: std.mem.Allocator, shader: *Shader, state: *const PipelineState, io: std.Io) VkError!Context {
    const local_size = shader.program.execution_modes.workgroup_size orelse return VkError.ValidationFailed;
    const local_xy = std.math.mul(usize, local_size[0], local_size[1]) catch return VkError.ValidationFailed;
    const local_count = std.math.mul(usize, local_xy, local_size[2]) catch return VkError.ValidationFailed;

    if (shader.runtimes.len == 0)
        return VkError.InvalidPipelineDrv;

    const resource_buffers = allocator.alloc(?[]u8, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(resource_buffers);
    @memset(resource_buffers, null);

    for (shader.program.resources, resource_buffers) |optional_resource, *buffer| {
        const resource = optional_resource orelse continue;
        if (resource.kind == .storage_buffer or resource.kind == .uniform_buffer)
            buffer.* = try ExecutionDevice.mapBuffer(state, resource.set, resource.binding, resource.array_element);
    }

    const resource_texel_buffers = allocator.alloc(?*SoftBufferView, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(resource_texel_buffers);
    @memset(resource_texel_buffers, null);

    for (shader.program.resources, resource_texel_buffers) |optional_resource, *buffer_view| {
        const resource = optional_resource orelse continue;
        if (resource.kind == .uniform_texel_buffer or resource.kind == .storage_texel_buffer)
            buffer_view.* = try ExecutionDevice.mapTexelBuffer(state, resource.set, resource.binding, resource.array_element);
    }

    const resource_images = allocator.alloc(?*SoftImageView, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(resource_images);
    @memset(resource_images, null);

    for (shader.program.resources, resource_images) |optional_resource, *image| {
        const resource = optional_resource orelse continue;
        image.* = switch (resource.kind) {
            .sampled_image => try ExecutionDevice.mapSampledImage(state, resource.set, resource.binding, resource.array_element),
            .storage_image => try ExecutionDevice.mapStorageImage(state, resource.set, resource.binding, resource.array_element),
            else => null,
        };
    }

    const resource_samplers = allocator.alloc(?*SoftSampler, shader.program.resources.len) catch return VkError.OutOfDeviceMemory;
    errdefer allocator.free(resource_samplers);
    @memset(resource_samplers, null);

    for (shader.program.resources, resource_samplers) |optional_resource, *sampler| {
        const resource = optional_resource orelse continue;
        if (resource.kind == .sampler)
            sampler.* = try ExecutionDevice.mapSampler(state, resource.set, resource.binding, resource.array_element);
    }

    return .{
        .shader = shader,
        .allocator = allocator,
        .io = io,
        .local_size = local_size,
        .local_xy = local_xy,
        .local_count = local_count,
        .global_id = findInputBuiltin(&shader.program, .global_invocation_id),
        .local_id = findInputBuiltin(&shader.program, .local_invocation_id),
        .local_index = findInputBuiltin(&shader.program, .local_invocation_index),
        .workgroup_id = findInputBuiltin(&shader.program, .workgroup_id),
        .num_workgroups = findInputBuiltin(&shader.program, .num_workgroups),
        .workgroup_size = findInputBuiltin(&shader.program, .workgroup_size),
        .resource_buffers = resource_buffers,
        .resource_texel_buffers = resource_texel_buffers,
        .resource_images = resource_images,
        .resource_samplers = resource_samplers,
        .push_constants = state.push_constant_blob[0..],
        .robust_buffer_access = state.pipeline.?.interface.owner.enabled_robust_buffer_access,
    };
}

pub fn runBatch(context: Context, batch: Batch) !void {
    const shader = context.shader;

    if (batch.worker_index >= shader.runtimes.len)
        return VkError.InvalidPipelineDrv;

    const slot = &shader.runtimes[batch.worker_index];
    slot.mutex.lock(context.io) catch return VkError.DeviceLost;
    defer slot.mutex.unlock(context.io);

    var barrier_runtimes: []Runtime = &.{};
    var statuses: []Runtime.WaveResult = &.{};
    var initialized: usize = 0;

    defer {
        for (barrier_runtimes[0..initialized]) |*runtime|
            runtime.deinit();
        context.allocator.free(barrier_runtimes);
        context.allocator.free(statuses);
    }

    if (shader.program.uses_control_barriers) {
        const wave_count = std.math.divCeil(usize, context.local_count, invocationsPerWave(&shader.program)) catch return VkError.ValidationFailed;
        barrier_runtimes = try context.allocator.alloc(Runtime, wave_count);
        statuses = try context.allocator.alloc(Runtime.WaveResult, wave_count);
        for (barrier_runtimes) |*runtime| {
            runtime.* = try Runtime.init(context.allocator, &shader.program);
            initialized += 1;
        }
    }

    var group_index = batch.worker_index;
    while (group_index < batch.total_groups) : (group_index += batch.worker_count) {
        const group_id_raw = batch.groupId(group_index);
        const group_id = [3]u32{
            std.math.cast(u32, group_id_raw[0]) orelse return VkError.ValidationFailed,
            std.math.cast(u32, group_id_raw[1]) orelse return VkError.ValidationFailed,
            std.math.cast(u32, group_id_raw[2]) orelse return VkError.ValidationFailed,
        };
        if (shader.program.uses_control_barriers)
            try runBarrierWorkgroup(context, batch, barrier_runtimes, statuses, group_id)
        else
            try runSimpleWorkgroup(context, batch, &slot.runtime, group_id);
    }
}

fn runSimpleWorkgroup(context: Context, batch: Batch, runtime: *Runtime, group_id: [3]u32) !void {
    const program = &context.shader.program;
    const memory = try context.allocator.alloc(u8, program.workgroup_memory_size);
    defer context.allocator.free(memory);
    @memset(memory, 0);

    const wave_width = invocationsPerWave(program);
    const wave_count = std.math.divCeil(usize, context.local_count, wave_width) catch return VkError.ValidationFailed;
    for (0..wave_count) |wave_index| {
        const mask = waveMask(context.local_count, wave_index, wave_width);
        runtime.resetWave(program, mask, mask);
        try setupWaveInputs(context, batch, runtime, group_id, wave_index, wave_width, mask);
        const outcome = try runtime.runWave(program, runOptions(context, memory));
        if (outcome.returned_mask != mask or outcome.discarded_mask != 0 or outcome.barrier_mask != 0)
            return Runtime.RuntimeError.BarrierDivergence;
    }
}

fn runBarrierWorkgroup(context: Context, batch: Batch, runtimes: []Runtime, statuses: []Runtime.WaveResult, group_id: [3]u32) !void {
    const program = &context.shader.program;
    const memory = try context.allocator.alloc(u8, program.workgroup_memory_size);
    defer context.allocator.free(memory);
    @memset(memory, 0);

    const wave_width = invocationsPerWave(program);
    for (runtimes, statuses, 0..) |*runtime, *status, wave_index| {
        const mask = waveMask(context.local_count, wave_index, wave_width);
        runtime.resetWave(program, mask, mask);
        try setupWaveInputs(context, batch, runtime, group_id, wave_index, wave_width, mask);
        status.* = try runtime.runWave(program, runOptions(context, memory));
    }

    while (true) {
        var all_returned = true;
        var all_barrier = true;
        for (statuses, 0..) |status, wave_index| {
            const mask = waveMask(context.local_count, wave_index, wave_width);
            const returned = status.returned_mask == mask and status.discarded_mask == 0 and status.barrier_mask == 0;
            const barrier = status.returned_mask == 0 and status.discarded_mask == 0 and status.barrier_mask == mask;
            all_returned = all_returned and returned;
            all_barrier = all_barrier and barrier;
        }
        if (all_returned)
            return;
        if (!all_barrier)
            return Runtime.RuntimeError.BarrierDivergence;

        for (runtimes, statuses) |*runtime, *status|
            status.* = try runtime.runWave(program, runOptions(context, memory));
    }
}

fn runOptions(context: Context, memory: []u8) Runtime.RunOptions {
    return .{
        .resource_buffers = context.resource_buffers,
        .resource_texel_buffers = context.resource_texel_buffers,
        .resource_images = context.resource_images,
        .resource_samplers = context.resource_samplers,
        .push_constants = context.push_constants,
        .workgroup_memory = memory,
        .robust_buffer_access = context.robust_buffer_access,
    };
}

fn invocationsPerWave(program: *const Program) usize {
    return if (program.uses_atomics) 1 else Runtime.lane_count;
}

fn waveMask(local_count: usize, wave_index: usize, wave_width: usize) Runtime.LaneMask {
    const first = wave_index * wave_width;
    const remaining = @min(local_count - first, wave_width);
    return if (remaining == Runtime.lane_count)
        Runtime.full_lane_mask
    else
        (@as(Runtime.LaneMask, 1) << @intCast(remaining)) - 1;
}

fn setupWaveInputs(context: Context, batch: Batch, runtime: *Runtime, group_id: [3]u32, wave_index: usize, wave_width: usize, mask: Runtime.LaneMask) !void {
    for (0..Runtime.lane_count) |lane| {
        const bit = @as(Runtime.LaneMask, 1) << @intCast(lane);
        if ((mask & bit) == 0)
            continue;
        try setupInputsLane(context, batch, runtime, lane, group_id, wave_index * wave_width + lane);
    }
}

fn setupInputsLane(context: Context, batch: Batch, runtime: *Runtime, lane: usize, group_id: [3]u32, local_index: usize) !void {
    const program = &context.shader.program;

    if (context.num_workgroups) |variable|
        try runtime.writeInputLane(program, lane, variable, &.{ @intCast(batch.group_count[0]), @intCast(batch.group_count[1]), @intCast(batch.group_count[2]) });

    if (context.workgroup_size) |variable|
        try runtime.writeInputLane(program, lane, variable, &context.local_size);

    if (context.workgroup_id) |variable|
        try runtime.writeInputLane(program, lane, variable, &group_id);

    const local_z = local_index / context.local_xy;
    const local_remainder = local_index - local_z * context.local_xy;
    const local_y = local_remainder / context.local_size[0];
    const local_x = local_remainder - local_y * context.local_size[0];
    const local_id = [3]u32{ @intCast(local_x), @intCast(local_y), @intCast(local_z) };

    if (context.global_id) |variable|
        try runtime.writeInputLane(program, lane, variable, &.{
            group_id[0] * context.local_size[0] + local_id[0],
            group_id[1] * context.local_size[1] + local_id[1],
            group_id[2] * context.local_size[2] + local_id[2],
        });

    if (context.local_id) |variable|
        try runtime.writeInputLane(program, lane, variable, &local_id);

    if (context.local_index) |variable|
        try runtime.writeInputLane(program, lane, variable, &.{@intCast(local_index)});
}

fn findInputBuiltin(program: *const Program, builtin: ir.module.Builtin) ?ir.id.InterfaceVariableId {
    for (program.interfaces, 0..) |optional_binding, index| {
        const binding = optional_binding orelse continue;
        if (binding.direction == .input and binding.semantic == .builtin and binding.semantic.builtin == builtin)
            return ir.id.InterfaceVariableId.fromIndex(index);
    }
    return null;
}
