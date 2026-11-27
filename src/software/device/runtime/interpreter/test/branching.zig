const std = @import("std");
const shader_ir = @import("shader_ir");

const Program = @import("../../Program.zig");
const Runtime = @import("../Runtime.zig");

const ir = shader_ir.ir;

fn i32Bits(value: i32) u32 {
    return @bitCast(value);
}

test "[interpreter] branches with block parameters" {
    var module = try ir.parser.parseString(std.testing.allocator,
        \\ shader vertex @main
        \\ {
        \\     @input: i32 = input[location(0), component(0), index(0)]
        \\     @output: i32 = output[location(0), component(0), index(0)]
        \\
        \\     %one: constant i32 = 1
        \\     %ten: constant i32 = 10
        \\
        \\     fn @main() -> void
        \\     {
        \\         .entry():
        \\             %value: i32 = load_interface @input
        \\             %condition: bool = cmp_signed_less %value, %ten
        \\             conditional_branch %condition, .less(), .greater_equal()
        \\
        \\         .less():
        \\             %incremented: i32 = integer_add %value, %one
        \\             branch .merge(%incremented)
        \\
        \\         .greater_equal():
        \\             %decremented: i32 = integer_subtract %value, %one
        \\             branch .merge(%decremented)
        \\
        \\         .merge(%merged: i32):
        \\             store_interface @output, %merged
        \\             return
        \\     }
        \\ }
    );

    const input = ir.id.InterfaceVariableId.fromIndex(0);
    const output = ir.id.InterfaceVariableId.fromIndex(1);

    var program = try Program.compile(std.testing.allocator, &module);
    defer program.deinit();
    module.deinit();

    // A code generator can find block labels and branch targets without the IR.
    try std.testing.expectEqual(@as(usize, 4), program.block_starts.len);
    const entry, const less, const greater_equal, const merge = program.block_starts[0..4].*;
    try std.testing.expectEqual(program.entry_pc, entry);
    try std.testing.expect(entry < less and less < greater_equal and greater_equal < merge);
    const conditional = program.code[less - 1];
    try std.testing.expectEqual(.branch, conditional.opcode);
    const branch = program.branches[conditional.immediate];
    try std.testing.expectEqual(less, program.resolveEdge(branch.true_edge).?.target_pc);
    try std.testing.expectEqual(greater_equal, program.resolveEdge(branch.false_edge).?.target_pc);
    for ([_]u32{ greater_equal - 1, merge - 1 }) |pc| {
        const jump = program.code[pc];
        try std.testing.expectEqual(.jump_edge, jump.opcode);
        try std.testing.expectEqual(merge, program.resolveEdge(jump.immediate).?.target_pc);
    }
    try std.testing.expectEqual(null, program.resolveEdge(@intCast(program.edges.len)));

    var runtime = try Runtime.init(std.testing.allocator, &program);
    defer runtime.deinit();

    try runtime.writeInput(&program, input, &.{i32Bits(5)});
    try std.testing.expectEqual(Runtime.Outcome.returned, try runtime.run(&program, .{}));
    var result: [1]u32 = undefined;
    try runtime.readOutput(&program, output, &result);
    try std.testing.expectEqual(@as(i32, 6), @as(i32, @bitCast(result[0])));

    try runtime.writeInput(&program, input, &.{i32Bits(20)});
    try std.testing.expectEqual(Runtime.Outcome.returned, try runtime.run(&program, .{}));
    try runtime.readOutput(&program, output, &result);
    try std.testing.expectEqual(@as(i32, 19), @as(i32, @bitCast(result[0])));
}
