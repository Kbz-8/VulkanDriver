const std = @import("std");
const asmjit = @import("asmjit");
const bc = @import("../bytecode.zig");
const simd = @import("../simd.zig");
const Program = @import("../Program.zig");
const Entry = @import("jit.zig").Entry;

const Self = @This();
const max_work = 4096;

runtime: asmjit.Runtime,
entry: Entry,

pub const CompileError = asmjit.Error || error{ UnsupportedProgram, InvalidBytecode };

/// Compile a whole shader or decline it; generated code does not retain the Program pointer.
pub fn compile(program: *const Program) CompileError!Self {
    try validate(program);

    var compiler = try asmjit.Compiler.init(.{});
    defer compiler.deinit();
    try compiler.beginFunction(Entry.Function);
    const base = try compiler.newGp([*]bc.Slot);
    try compiler.setArg(0, base);
    const lhs = try compiler.newGp(bc.Slot);
    const rhs = try compiler.newGp(bc.Slot);

    for (program.code[0 .. program.code.len - 1]) |instruction| {
        const operation = binaryOperation(instruction.opcode);
        for (0..instruction.components) |component| {
            const dst = address(base, instruction.a, component);
            try compiler.load(bc.Slot, lhs, address(base, instruction.b, component));
            if (operation) |op| {
                try compiler.load(bc.Slot, rhs, address(base, instruction.c, component));
                try compiler.binary(op, lhs, lhs, rhs);
                // All these operations preserve the low bits at either width. Store a full,
                // zero-extended slot for 32-bit results just like the interpreter does.
                if (instruction.scalar_bits == 32)
                    try compiler.binary(.@"and", lhs, lhs, std.math.maxInt(u32));
            }
            try compiler.store(bc.Slot, dst, lhs);
        }
    }

    try compiler.ret({});
    try compiler.endFunction();
    try compiler.finalize();

    var runtime = try asmjit.Runtime.init();
    errdefer runtime.deinit();
    const function = try runtime.add(Entry.Function, &compiler);
    return .{
        .runtime = runtime,
        .entry = .{ .function = function, .steps = program.code.len, .register_count = program.register_count },
    };
}

/// No worker may still be executing or retain a usable entry when this is called.
pub fn deinit(self: *Self) void {
    self.runtime.deinit();
    self.* = undefined;
}

fn validate(program: *const Program) CompileError!void {
    if (program.entry_pc >= program.code.len or program.register_count > @backingInt(bc.Register.invalid_register))
        return error.InvalidBytecode;
    if (program.entry_pc != 0)
        return unsupported(program, "entry PC {d} is not zero", .{program.entry_pc});
    if (program.uses_atomics)
        return unsupported(program, "atomics are not supported", .{});
    if (program.uses_control_barriers)
        return unsupported(program, "control barriers are not supported", .{});
    if (program.uses_derivatives)
        return unsupported(program, "derivatives are not supported", .{});
    if (program.code.len > max_work)
        return unsupported(program, "native compilation work limit ({d}) exceeded", .{max_work});
    const last_opcode = program.code[program.code.len - 1].opcode;
    if (last_opcode != .return_void)
        return unsupported(program, "expected final return_void, found {t}", .{last_opcode});

    var work = program.code.len;
    for (program.code[0 .. program.code.len - 1], 0..) |instruction, pc| {
        if (instruction.opcode == .copy) {
            if (instruction.components == 0) continue;
        } else if (binaryOperation(instruction.opcode) != null) {
            if (instruction.scalar_bits != 32 and instruction.scalar_bits != 64)
                return unsupported(program, "{t} at PC {d} uses an unsupported {d}-bit width", .{ instruction.opcode, pc, instruction.scalar_bits });
            if (instruction.components == 0 or instruction.d != .invalid_register)
                return error.InvalidBytecode;
            try validateSpan(program, instruction.c, instruction.components);
        } else return unsupported(program, "unsupported opcode {t} at PC {d}", .{ instruction.opcode, pc });

        try validateSpan(program, instruction.a, instruction.components);
        try validateSpan(program, instruction.b, instruction.components);
        work += instruction.components;
        if (work > max_work)
            return unsupported(program, "native compilation work limit ({d}) exceeded", .{max_work});
    }
}

fn unsupported(program: *const Program, comptime reason: []const u8, args: anytype) CompileError {
    std.log.scoped(.SoftJit).err("JIT rejected {t} shader: " ++ reason, .{program.stage} ++ args);
    return error.UnsupportedProgram;
}

fn validateSpan(program: *const Program, register: bc.Register, components: u8) CompileError!void {
    const start: usize = @backingInt(register);
    if (start + components > program.register_count) return error.InvalidBytecode;
}

fn address(base: asmjit.Gp, register: bc.Register, component: usize) asmjit.Mem {
    const index = @as(usize, @backingInt(register)) + component;
    return base.mem(@intCast(index * simd.lane_count * @sizeOf(bc.Slot)));
}

fn binaryOperation(opcode: bc.Opcode) ?asmjit.ops.UniOpRRR {
    return switch (opcode) {
        .integer_add => .add,
        .integer_subtract => .sub,
        .integer_multiply => .mul,
        .bitwise_and => .@"and",
        .bitwise_or => .@"or",
        .bitwise_xor => .xor,
        else => null,
    };
}
