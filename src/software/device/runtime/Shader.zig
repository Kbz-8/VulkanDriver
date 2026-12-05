const std = @import("std");
const base = @import("base");
const shader_ir = @import("shader_ir");

const Program = @import("Program.zig");
const Interpreter = @import("interpreter/Runtime.zig");
const execution = @import("execution.zig");
const jit = @import("jit/jit.zig");

const VkError = base.VkError;
const ir = shader_ir.ir;

pub const RuntimeSlot = struct {
    mutex: std.Io.Mutex = .init,
    runtime: Interpreter,
    // Borrowed from the owning shader, never shared across different programs.
    native_entry: if (jit.enabled) jit.Entry else void,

    pub fn runWave(self: *RuntimeSlot, program: *const Program, options: execution.RunOptions) execution.RuntimeError!execution.WaveResult {
        if (comptime jit.enabled) {
            const mask = self.runtime.freshWaveMask() orelse return error.InvalidResume;
            if (mask == 0) return self.runtime.finishStraightLineWave(0);
            if (self.native_entry.steps > options.max_steps) return error.StepLimitExceeded;
            self.native_entry.run(&self.runtime.register_file, mask);
            return self.runtime.finishStraightLineWave(self.native_entry.steps);
        } else {
            return self.runtime.runWave(program, options);
        }
    }
};

const Self = @This();

const NativeKernel = jit.Kernel;

program: Program,
allocator: std.mem.Allocator,
runtimes: []RuntimeSlot,
native_kernel: NativeKernel,

pub fn compile(allocator: std.mem.Allocator, module: *const ir.module.Module, runtime_count: usize) VkError!Self {
    const expected_stage = module.stage;

    var program = Program.compile(allocator, module) catch |err| {
        if (err == error.OutOfMemory)
            return VkError.OutOfDeviceMemory;
        std.log.scoped(.ShaderRuntime).err("bytecode lowering failed: {s}", .{@errorName(err)});
        return VkError.ValidationFailed;
    };
    errdefer program.deinit();

    if (!program.hasCompatibleInterface()) {
        std.log.scoped(.ShaderRuntime).err("unsupported {t} stage interface", .{expected_stage});
        for (program.interfaces, 0..) |optional_binding, index| {
            const binding = optional_binding orelse continue;
            std.log.scoped(.ShaderRuntime).err("interface #{d}: {t} {any}, {t}, {d} components", .{
                index, binding.direction, binding.semantic, binding.span.kind, binding.span.components,
            });
        }
        return VkError.ValidationFailed;
    }

    var native_kernel: NativeKernel = if (jit.enabled) try compileNative(&program) else {};
    errdefer if (jit.enabled) native_kernel.deinit();

    const runtimes = allocator.alloc(RuntimeSlot, runtime_count) catch return VkError.OutOfDeviceMemory;
    var initialized: usize = 0;
    errdefer {
        for (runtimes[0..initialized]) |*slot|
            slot.runtime.deinit();
        allocator.free(runtimes);
    }

    for (runtimes) |*slot| {
        slot.* = .{
            .runtime = Interpreter.init(allocator, &program) catch return VkError.OutOfDeviceMemory,
            .native_entry = if (jit.enabled) native_kernel.entry else {},
        };
        initialized += 1;
    }

    std.log.scoped(.ShaderRuntime).debug("Compiled {s} stage to {d} bytecode instructions", .{ @tagName(expected_stage), program.code.len });

    return .{
        .program = program,
        .allocator = allocator,
        .runtimes = runtimes,
        .native_kernel = native_kernel,
    };
}

fn compileNative(program: *const Program) VkError!NativeKernel {
    const log = std.log.scoped(.SoftJit);
    const kernel = jit.Kernel.compile(program) catch |err| {
        if (err != error.UnsupportedProgram)
            log.err("JIT compilation failed for {t} shader: {s}", .{ program.stage, @errorName(err) });
        return if (err == error.OutOfMemory) VkError.OutOfHostMemory else VkError.ValidationFailed;
    };
    log.debug("using JIT for {t} shader ({d} bytecode instructions)", .{ program.stage, program.code.len });
    return kernel;
}

pub fn deinit(self: *Self) void {
    for (self.runtimes) |*slot|
        slot.runtime.deinit();
    self.allocator.free(self.runtimes);

    if (jit.enabled) self.native_kernel.deinit();
    self.program.deinit();
    self.* = undefined;
}

pub fn workerCount(self: *const Self) usize {
    return if (self.program.uses_atomics) @min(1, self.runtimes.len) else self.runtimes.len;
}

test "IR interpreter accepts scalar vertex PointSize output" {
    var module = ir.module.Module.init(std.testing.allocator, .vertex);
    defer module.deinit();
    var builder = ir.Builder.init(&module);
    const void_type = try builder.internType(.void);
    const float_type = try builder.internType(.{ .floating = .{ .bits = 32 } });
    const vec4_type = try builder.internType(.{ .vector = .{ .element_type = float_type, .length = 4 } });
    _ = try builder.addInterfaceVariable(vec4_type, .output, .{ .builtin = .position }, "position");
    _ = try builder.addInterfaceVariable(float_type, .output, .{ .builtin = .point_size }, "point_size");
    const function = try builder.addFunction(void_type, "main");
    builder.setEntryPoint(function);
    const block = try builder.addBlock(function, "entry");
    try builder.setTerminator(block, .return_void);

    var program = try Program.compile(std.testing.allocator, &module);
    defer program.deinit();
    try std.testing.expect(program.hasCompatibleInterface());
}

test "homogeneous aggregate interface locations and component guards" {
    var module = ir.module.Module.init(std.testing.allocator, .vertex);
    defer module.deinit();
    var builder = ir.Builder.init(&module);
    const void_type = try builder.internType(.void);
    const float = try builder.internType(.{ .floating = .{ .bits = 32 } });
    const vec2 = try builder.internType(.{ .vector = .{ .element_type = float, .length = 2 } });
    const vec4 = try builder.internType(.{ .vector = .{ .element_type = float, .length = 4 } });
    const rounded_rect = try builder.internType(.{ .array = .{ .element_type = vec4, .length = 3 } });
    const array2 = try builder.internType(.{ .array = .{ .element_type = vec2, .length = 2 } });
    const matrix = try builder.internType(.{ .matrix = .{ .element_type = vec2, .column_count = 3 } });
    const structure = try builder.internType(.{ .structure = .{ .members = &.{ vec2, array2, matrix } } });
    _ = try builder.addInterfaceVariable(vec4, .output, .{ .builtin = .position }, null);
    const input = try builder.addInterfaceVariable(rounded_rect, .input, .{ .location = .{ .location = 0 } }, null);
    const output = try builder.addInterfaceVariable(rounded_rect, .output, .{ .location = .{ .location = 2 } }, null);
    const aggregate_input = try builder.addInterfaceVariable(structure, .input, .{ .location = .{ .location = 5, .component = 2 } }, null);
    const function = try builder.addFunction(void_type, "main");
    builder.setEntryPoint(function);
    const block = try builder.addBlock(function, "entry");
    try builder.setTerminator(block, .return_void);
    var program = try Program.compile(std.testing.allocator, &module);
    defer program.deinit();
    try std.testing.expect(program.hasCompatibleInterface());
    for ([_]ir.id.InterfaceVariableId{ input, output }, [_]u32{ 0, 2 }) |variable, first| {
        const binding = program.interfaceBinding(variable).?;
        try std.testing.expectEqual(@as(u8, 12), binding.span.components);
        for (binding.words, 0..) |word, i| {
            try std.testing.expectEqual(first + @as(u32, @intCast(i / 4)), word.location);
            try std.testing.expectEqual(@as(u8, @intCast(i % 4)), word.component);
        }
    }
    for (program.interfaceBinding(aggregate_input).?.words, 0..) |word, i| {
        try std.testing.expectEqual(@as(u32, 5) + @as(u32, @intCast(i / 2)), word.location);
        try std.testing.expectEqual(@as(u8, 2) + @as(u8, @intCast(i % 2)), word.component);
    }
    var binding = program.interfaceBinding(input).?;
    binding.semantic.location.index = 1;
    try std.testing.expect(!binding.validLocation());
    binding = program.interfaceBinding(input).?;
    binding.span.kind = .mixed;
    try std.testing.expect(!binding.validLocation());
    binding = program.interfaceBinding(input).?;
    binding.words = &.{.{ .location = @import("../../shader_types.zig").max_output_locations, .component = 0 }};
    binding.span.components = 1;
    try std.testing.expect(!binding.validLocation());

    _ = try builder.addInterfaceVariable(rounded_rect, .input, .{ .location = .{
        .location = @import("../../shader_types.zig").max_output_locations - 1,
    } }, null);
    var overflowing = try Program.compile(std.testing.allocator, &module);
    defer overflowing.deinit();
    try std.testing.expect(!overflowing.hasCompatibleInterface());

    _ = try builder.addInterfaceVariable(vec4, .input, .{ .location = .{ .location = 0, .component = 1 } }, null);
    try std.testing.expectError(error.InvalidInterface, Program.compile(std.testing.allocator, &module));
}
