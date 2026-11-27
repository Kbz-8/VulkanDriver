const std = @import("std");
const ir = @import("shader_ir").ir;
const jit = @import("../jit.zig");
const bc = @import("../../bytecode.zig");
const simd = @import("../../simd.zig");
const Program = @import("../../Program.zig");
const Runtime = @import("../../interpreter/Runtime.zig");
const Shader = @import("../../interpreter/Shader.zig");

const integer_shader =
    \\ shader fragment @main
    \\ {
    \\     @input: u32 = input[location(0), component(0), index(0)]
    \\     @wide_input: u64 = input[location(1), component(0), index(0)]
    \\     @output: u32 = output[location(0), component(0), index(0)]
    \\     @wide_output: u64 = output[location(1), component(0), index(0)]
    \\     %one: constant u32 = 1
    \\     %two: constant u32 = 2
    \\     %four: constant u32 = 4
    \\     %mask: constant u32 = 255
    \\     %factor: constant u64 = 3
    \\     fn @main() -> void
    \\     {
    \\         .entry():
    \\             %a: u32 = load_interface @input
    \\             %b: u64 = load_interface @wide_input
    \\             %sum: u32 = integer_add %a, %one
    \\             %xored: u32 = bitwise_xor %sum, %two
    \\             %ored: u32 = bitwise_or %xored, %four
    \\             %anded: u32 = bitwise_and %ored, %mask
    \\             %c: u32 = integer_subtract %anded, %one
    \\             %d: u64 = integer_multiply %b, %factor
    \\             store_interface @output, %c
    \\             store_interface @wide_output, %d
    \\             return
    \\     }
    \\ }
;

test "[soft-jit] native wave matches interpreted raw slots and masks" {
    if (!jit.enabled) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var module = try ir.parser.parseString(allocator, integer_shader);
    defer module.deinit();
    var shader = try Shader.compile(allocator, &module, 2);
    defer shader.deinit();
    const kernel = shader.native_kernel orelse return error.ExpectedNativeKernel;
    for (shader.runtimes) |slot|
        try std.testing.expectEqual(kernel.entry.function, slot.runtime.native_entry.?.function);

    const program = &shader.program;
    const native = &shader.runtimes[0].runtime;
    var interpreted = try Runtime.init(allocator, program);
    defer interpreted.deinit();

    const input = ir.id.InterfaceVariableId.fromIndex(0);
    const wide_input = ir.id.InterfaceVariableId.fromIndex(1);
    const output = ir.id.InterfaceVariableId.fromIndex(2);
    const wide_output = ir.id.InterfaceVariableId.fromIndex(3);
    const wide_in_register = @backingInt(program.interfaceBinding(wide_input).?.span.base);
    const out_register = @backingInt(program.interfaceBinding(output).?.span.base);
    const wide_out_register = @backingInt(program.interfaceBinding(wide_output).?.span.base);
    const active = 1 | simd.laneBit(simd.lane_count - 1);
    for ([_]*Runtime{ native, &interpreted }) |runtime| {
        // Lane 0 is a helper; lane 1 is inactive and its output must stay intact.
        runtime.resetWave(program, active, active & ~@as(simd.LaneMask, 1));
        try runtime.writeInputLane(program, 0, input, &.{std.math.maxInt(u32)});
        try runtime.writeInputLane(program, simd.lane_count - 1, input, &.{9});
        runtime.laneRegisters(0).set(wide_in_register, 0xf000_0000_0000_0001);
        runtime.laneRegisters(1).set(out_register, 99);
    }

    // The exact bytecode-length budget is sufficient even with multiple active lanes.
    const options: Runtime.RunOptions = .{ .max_steps = program.code.len };
    const interpreted_result = try interpreted.runWave(program, options);
    try std.testing.expectEqual(interpreted_result, try native.runWave(program, options));
    try std.testing.expectEqual(active, interpreted_result.returned_mask);
    try std.testing.expectEqual(interpreted.executedSteps(), native.executedSteps());
    try std.testing.expectEqual(interpreted.pcs, native.pcs);
    try std.testing.expect(interpreted.fastPathExecutedSteps() > 0);
    try std.testing.expectEqual(@as(usize, 0), native.fastPathExecutedSteps());
    try std.testing.expectEqualSlices(bc.Slot, interpreted.register_file.registers, native.register_file.registers);
    try std.testing.expectEqual(@as(bc.Slot, 5), native.laneRegisters(0).get(out_register));
    try std.testing.expectEqual(@as(bc.Slot, 99), native.laneRegisters(1).get(out_register));
    try std.testing.expectEqual(@as(bc.Slot, 11), native.laneRegisters(simd.lane_count - 1).get(out_register));
    try std.testing.expectEqual(@as(bc.Slot, 0xd000_0000_0000_0003), native.laneRegisters(0).get(wide_out_register));
    try std.testing.expectError(error.InvalidResume, native.runWave(program, options));

    for ([_]*Runtime{ native, &interpreted }) |runtime| {
        runtime.resetWave(program, active, active);
        try std.testing.expectError(error.StepLimitExceeded, runtime.runWave(program, .{ .max_steps = 1 }));
        try std.testing.expectEqual(@as(usize, @popCount(active)), runtime.executedSteps());
    }
    try std.testing.expectEqualSlices(bc.Slot, interpreted.register_file.registers, native.register_file.registers);
}

test "[soft-jit] shader creation falls back for unsupported instructions" {
    if (!jit.enabled) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var module = try ir.parser.parseString(allocator,
        \\ shader fragment @main
        \\ {
        \\     @out: f32 = output[location(0), component(0), index(0)]
        \\     %one: constant f32 = 1.0
        \\     fn @main() -> void
        \\     {
        \\         .entry():
        \\             %result: f32 = float_add %one, %one
        \\             store_interface @out, %result
        \\             return
        \\     }
        \\ }
    );
    defer module.deinit();
    var shader = try Shader.compile(allocator, &module, 1);
    defer shader.deinit();
    const runtime = &shader.runtimes[0].runtime;
    try std.testing.expect(shader.native_kernel == null);
    try std.testing.expect(runtime.native_entry == null);
    try std.testing.expectEqual(.returned, try runtime.run(&shader.program, .{}));
    var result: [1]u32 = undefined;
    try runtime.readOutput(&shader.program, ir.id.InterfaceVariableId.fromIndex(0), &result);
    try std.testing.expectEqual(@as(f32, 2), @as(f32, @bitCast(result[0])));
}

test "[soft-jit] rejects invalid register spans before code generation" {
    if (!jit.enabled) return error.SkipZigTest;
    var module = try ir.parser.parseString(std.testing.allocator, integer_shader);
    defer module.deinit();
    var program = try Program.compile(std.testing.allocator, &module);
    defer program.deinit();
    program.code = &.{
        .{ .opcode = .copy, .a = .invalid_register, .b = @fromBackingInt(0) },
        .{ .opcode = .return_void },
    };
    try std.testing.expectError(error.InvalidBytecode, jit.Kernel.compile(&program));
}
