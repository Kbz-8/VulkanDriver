const std = @import("std");
const asmjit = @import("asmjit");
const bc = @import("../bytecode.zig");
const simd = @import("../simd.zig");
const Program = @import("../Program.zig");

const Self = @This();
const max_work = 4096;

pub const Error = asmjit.Error || error{ UnsupportedProgram, InvalidBytecode };

const SlotSpan = struct {
    first: usize,
    len: u8,
};

const Width = enum {
    bits32,
    bits64,
};

const BinaryOperands = struct {
    dst: SlotSpan,
    lhs: SlotSpan,
    rhs: SlotSpan,
    width: Width,
};

compiler: *asmjit.Compiler,
program: *const Program,
slots_base: asmjit.Gp,
remaining_work: usize,

pub fn lower(compiler: *asmjit.Compiler, program: *const Program) Error!void {
    const slots_base = try compiler.newGp([*]bc.Slot);
    try compiler.setArg(0, slots_base);

    var self: Self = .{
        .compiler = compiler,
        .program = program,
        .slots_base = slots_base,
        .remaining_work = max_work - program.code.len,
    };
    for (program.code, 0..) |instruction, pc|
        try self.compileInstruction(instruction, pc);
}

fn compileInstruction(self: *Self, instruction: bc.Instruction, pc: usize) Error!void {
    switch (instruction.opcode) {
        .bitwise_and => try self.lowerBinary(instruction, pc, .@"and"),
        .bitwise_or => try self.lowerBinary(instruction, pc, .@"or"),
        .bitwise_xor => try self.lowerBinary(instruction, pc, .xor),
        .copy => try self.lowerCopy(instruction),
        .float_add, .integer_add => try self.lowerBinary(instruction, pc, .add),
        .float_multiply, .integer_multiply => try self.lowerBinary(instruction, pc, .mul),
        .float_subtract, .integer_subtract => try self.lowerBinary(instruction, pc, .sub),
        .return_void => {
            if (pc != self.program.code.len - 1)
                return unsupported("early return_void at PC {d}", .{pc});
            try self.compiler.ret({});
        },
        else => return unsupported("unsupported opcode {t} at PC {d}", .{ instruction.opcode, pc }),
    }
}

fn lowerCopy(self: *Self, instruction: bc.Instruction) Error!void {
    if (instruction.components == 0)
        return;

    const dst = try self.checkedSpan(instruction.a, instruction.components);
    const src = try self.checkedSpan(instruction.b, instruction.components);
    try self.consumeWork(dst.len);
    try self.emitCopy(dst, src);
}

fn lowerBinary(self: *Self, instruction: bc.Instruction, pc: usize, op: asmjit.ops.UniOpRRR) Error!void {
    const width: Width = switch (instruction.scalar_bits) {
        32 => .bits32,
        64 => .bits64,
        else => return unsupported("{t} at PC {d} uses an unsupported {d}-bit width", .{ instruction.opcode, pc, instruction.scalar_bits }),
    };

    if (instruction.components == 0 or instruction.d != .invalid_register)
        return error.InvalidBytecode;

    const operands: BinaryOperands = .{
        .dst = try self.checkedSpan(instruction.a, instruction.components),
        .lhs = try self.checkedSpan(instruction.b, instruction.components),
        .rhs = try self.checkedSpan(instruction.c, instruction.components),
        .width = width,
    };

    try self.consumeWork(operands.dst.len);
    try self.emitBinary(op, operands);
}

fn emitCopy(self: *const Self, dst: SlotSpan, src: SlotSpan) asmjit.Error!void {
    const value = try self.compiler.newGp(bc.Slot);
    for (0..dst.len) |component| {
        try self.loadSlot(value, src, component);
        try self.storeSlot(dst, component, value);
    }
}

fn emitBinary(self: *const Self, op: asmjit.ops.UniOpRRR, operands: BinaryOperands) asmjit.Error!void {
    const lhs = try self.compiler.newGp(bc.Slot);
    const rhs = try self.compiler.newGp(bc.Slot);

    for (0..operands.dst.len) |component| {
        try self.loadSlot(lhs, operands.lhs, component);
        try self.loadSlot(rhs, operands.rhs, component);
        try self.compiler.binary(op, lhs, lhs, rhs);
        try self.store(operands.dst, component, lhs, operands.width);
    }
}

fn checkedSpan(self: *const Self, register: bc.Register, len: u8) error{InvalidBytecode}!SlotSpan {
    const first: usize = @backingInt(register);
    if (first + len > self.program.register_count)
        return error.InvalidBytecode;
    return .{
        .first = first,
        .len = len,
    };
}

fn consumeWork(self: *Self, components: u8) Error!void {
    if (components > self.remaining_work)
        return unsupported("native compilation work limit ({d}) exceeded", .{max_work});
    self.remaining_work -= components;
}

fn slotAddress(self: *const Self, span: SlotSpan, component: usize) asmjit.Mem {
    std.debug.assert(component < span.len);
    const stride = simd.lane_count * @sizeOf(bc.Slot);
    return self.slots_base.mem(@intCast((span.first + component) * stride));
}

fn loadSlot(self: *const Self, value: asmjit.Gp, span: SlotSpan, component: usize) asmjit.Error!void {
    try self.compiler.load(bc.Slot, value, self.slotAddress(span, component));
}

fn storeSlot(self: *const Self, span: SlotSpan, component: usize, value: asmjit.Gp) asmjit.Error!void {
    try self.compiler.store(bc.Slot, self.slotAddress(span, component), value);
}

fn store(self: *const Self, span: SlotSpan, component: usize, value: asmjit.Gp, width: Width) asmjit.Error!void {
    // Narrow results must clear the upper bits of their full-width slot
    if (width == .bits32)
        try self.compiler.binary(.@"and", value, value, std.math.maxInt(u32));
    try self.storeSlot(span, component, value);
}

fn unsupported(comptime reason: []const u8, args: anytype) Error {
    std.log.scoped(.JIT).err(reason, args);
    return error.UnsupportedProgram;
}
