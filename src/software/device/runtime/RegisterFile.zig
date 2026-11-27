//! Per-wave storage. Slots are register-major: register N starts at N * lane_count.
//! Each scratch slot has the same layout and holds one word per lane for parallel copies.

const std = @import("std");
const ids = @import("shader_ir").ir.id;
const Program = @import("Program.zig");
const execution = @import("execution.zig");
const simd = @import("simd.zig");

const Self = @This();
const Slot = execution.Slot;
const RuntimeError = execution.RuntimeError;
const low32 = execution.low32;
const lane_count = simd.lane_count;

allocator: std.mem.Allocator,
registers: []Slot,
scratch: []Slot,

pub const LaneView = struct {
    storage: []Slot,
    lane: usize,
    len: usize,

    pub inline fn at(self: LaneView, index: usize) *Slot {
        std.debug.assert(index < self.len);
        return &self.storage[index * lane_count + self.lane];
    }

    pub inline fn get(self: LaneView, index: usize) Slot {
        return self.at(index).*;
    }

    pub inline fn set(self: LaneView, index: usize, value: Slot) void {
        self.at(index).* = value;
    }

    pub fn slice(self: LaneView, start: usize, end: usize) LaneView {
        std.debug.assert(start <= end and end <= self.len);
        return .{ .storage = self.storage[start * lane_count .. end * lane_count], .lane = self.lane, .len = end - start };
    }

    pub fn fill(self: LaneView, value: Slot) void {
        for (0..self.len) |index| self.at(index).* = value;
    }
};

/// The same program layout must be used for all invocations sharing this storage.
pub fn init(allocator: std.mem.Allocator, program: *const Program) !Self {
    const register_words = try std.math.mul(usize, program.register_count, lane_count);
    const scratch_words = try std.math.mul(usize, program.scratch_count, lane_count);
    const registers = try allocator.alloc(Slot, register_words);
    errdefer allocator.free(registers);
    const scratch = try allocator.alloc(Slot, scratch_words);

    @memset(registers, 0);
    @memset(scratch, 0);

    const self: Self = .{ .allocator = allocator, .registers = registers, .scratch = scratch };
    for (program.initializers) |initializer|
        @memset(self.registerLanes(@backingInt(initializer.register)), initializer.value);
    return self;
}

pub fn deinit(self: *Self) void {
    self.allocator.free(self.registers);
    self.allocator.free(self.scratch);
    self.* = undefined;
}

/// Clear interface slots between invocations without touching constant or temporary slots.
pub fn resetInterfaces(self: *const Self, program: *const Program) void {
    std.debug.assert(program.register_count == self.registerCount());
    std.debug.assert(program.scratch_count == self.scratchCount());
    for (program.interfaces) |optional_binding| {
        const binding = optional_binding orelse continue;
        if (binding.span.components == 0) continue;
        const start = @as(usize, @backingInt(binding.span.base)) * lane_count;
        @memset(self.registers[start..][0 .. @as(usize, binding.span.components) * lane_count], 0);
    }
}

pub inline fn registerCount(self: *const Self) usize {
    return self.registers.len / lane_count;
}

pub inline fn scratchCount(self: *const Self) usize {
    return self.scratch.len / lane_count;
}

pub inline fn registerLanes(self: *const Self, index: usize) *[lane_count]Slot {
    return self.registers[index * lane_count ..][0..lane_count];
}

pub inline fn scratchLanes(self: *const Self, index: usize) *[lane_count]Slot {
    return self.scratch[index * lane_count ..][0..lane_count];
}

pub fn laneRegisters(self: *const Self, lane: usize) LaneView {
    std.debug.assert(lane < lane_count);
    return .{ .storage = self.registers, .lane = lane, .len = self.registerCount() };
}

pub fn laneScratch(self: *const Self, lane: usize) LaneView {
    std.debug.assert(lane < lane_count);
    return .{ .storage = self.scratch, .lane = lane, .len = self.scratchCount() };
}

pub fn writeInputLane(self: *Self, program: *const Program, lane: usize, variable: ids.InterfaceVariableId, values: []const u32) RuntimeError!void {
    if (lane >= lane_count)
        return RuntimeError.InvalidLane;
    const binding = program.interfaceBinding(variable) orelse return RuntimeError.InvalidInterface;
    if (binding.direction != .input)
        return RuntimeError.WrongInterfaceDirection;
    if (binding.span.components != values.len)
        return RuntimeError.WrongInterfaceType;

    const lane_registers = self.laneRegisters(lane);
    for (values, 0..) |value, component|
        lane_registers.at(@as(usize, @backingInt(binding.span.base)) + component).* = value;
}

pub fn readOutputLane(self: *const Self, program: *const Program, lane: usize, variable: ids.InterfaceVariableId, values: []u32) RuntimeError!void {
    if (lane >= lane_count)
        return RuntimeError.InvalidLane;
    const binding = program.interfaceBinding(variable) orelse return RuntimeError.InvalidInterface;
    if (binding.direction != .output)
        return RuntimeError.WrongInterfaceDirection;
    if (binding.span.components != values.len)
        return RuntimeError.WrongInterfaceType;

    const lane_registers = self.laneRegisters(lane);
    for (values, 0..) |*value, component|
        value.* = low32(lane_registers.get(@as(usize, @backingInt(binding.span.base)) + component));
}

pub fn readOutputVector(self: *const Self, program: *const Program, variable: ids.InterfaceVariableId, component: usize) RuntimeError!@Vector(lane_count, u32) {
    const binding = program.interfaceBinding(variable) orelse return RuntimeError.InvalidInterface;
    if (binding.direction != .output)
        return RuntimeError.WrongInterfaceDirection;
    if (component >= binding.span.components)
        return RuntimeError.WrongInterfaceType;
    const register_index = std.math.add(usize, @backingInt(binding.span.base), component) catch return RuntimeError.InvalidBytecode;
    if (register_index >= self.registerCount())
        return RuntimeError.InvalidBytecode;
    return @truncate(@as(@Vector(lane_count, Slot), self.registerLanes(register_index).*));
}

test "shared register file initializes raw slots and resets only interfaces" {
    var module = try @import("shader_ir").ir.parser.parseString(std.testing.allocator,
        \\ shader vertex @main
        \\ {
        \\     @output: u64 = output[location(0), component(0), index(0)]
        \\     %word: constant u64 = 81985529216486895
        \\     fn @main() -> void
        \\     {
        \\         .entry():
        \\             store_interface @output, %word
        \\             return
        \\     }
        \\ }
    );
    defer module.deinit();
    var program = try Program.compile(std.testing.allocator, &module);
    defer program.deinit();
    var file = try init(std.testing.allocator, &program);
    defer file.deinit();

    const output = ids.InterfaceVariableId.fromIndex(0);
    const output_register = @backingInt(program.interfaceBinding(output).?.span.base);
    const initializer = program.initializers[0];
    const constant_register = @backingInt(initializer.register);
    const word: Slot = 0x0123_4567_89ab_cdef;
    const constant_lanes: [lane_count]Slot = @splat(word);
    try std.testing.expectEqual(constant_lanes, file.registerLanes(constant_register).*);

    file.laneRegisters(lane_count - 1).set(output_register, word);
    var expected: [lane_count]u32 = @splat(0);
    expected[lane_count - 1] = 0x89ab_cdef;
    try std.testing.expectEqual(@as(@Vector(lane_count, u32), expected), try file.readOutputVector(&program, output, 0));

    file.resetInterfaces(&program);
    try std.testing.expectEqual(@as(@Vector(lane_count, u32), @splat(0)), try file.readOutputVector(&program, output, 0));
    try std.testing.expectEqual(constant_lanes, file.registerLanes(constant_register).*);
}
