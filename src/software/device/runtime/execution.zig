//! Types and scalar slot conventions shared by shader execution backends.

const bc = @import("bytecode.zig");
const simd = @import("simd.zig");
const SoftImageView = @import("../../SoftImageView.zig");
const SoftBufferView = @import("../../SoftBufferView.zig");
const SoftSampler = @import("../../SoftSampler.zig");

const LaneMask = simd.LaneMask;

pub const RuntimeError = error{
    BarrierDivergence,
    DerivativeUnavailable,
    BufferOutOfBounds,
    DivisionByZero,
    IntegerOverflow,
    InvalidBytecode,
    InvalidInterface,
    InvalidLane,
    InvalidResource,
    InvalidResume,
    ResourceNotBound,
    ShiftOutOfRange,
    StepLimitExceeded,
    UnreachableExecuted,
    WrongInterfaceDirection,
    WrongInterfaceType,
    WorkgroupMemoryUnavailable,
};

pub const WaveResult = struct {
    returned_mask: LaneMask,
    discarded_mask: LaneMask,
    barrier_mask: LaneMask,
};

pub const Outcome = enum {
    returned,
    discarded,
    barrier,
};

pub const RunOptions = struct {
    max_steps: usize = 1_000_000,
    push_constants: []const u8 = &.{},
    resource_buffers: []const ?[]u8 = &.{},
    resource_images: []const ?*SoftImageView = &.{},
    resource_texel_buffers: []const ?*SoftBufferView = &.{},
    resource_samplers: []const ?*SoftSampler = &.{},
    workgroup_memory: ?[]u8 = null,
    robust_buffer_access: bool = false,
};

pub const Slot = bc.Slot;

pub inline fn low32(value: Slot) u32 {
    return @truncate(value);
}

pub inline fn readF32(value: Slot) f32 {
    return @bitCast(low32(value));
}

pub inline fn writeF32(value: f32) Slot {
    return @as(Slot, @as(u32, @bitCast(value)));
}

// Uses f32 intermediates then round to the declared width
pub fn ArithmeticFloat(comptime Float: type) type {
    return if (Float == f16) f32 else Float;
}

pub inline fn readFloat(comptime Float: type, value: Slot) ArithmeticFloat(Float) {
    const Bits = @Int(.unsigned, @bitSizeOf(Float));
    return @floatCast(@as(Float, @bitCast(@as(Bits, @truncate(value)))));
}

pub inline fn writeFloat(comptime Float: type, value: ArithmeticFloat(Float)) Slot {
    const Bits = @Int(.unsigned, @bitSizeOf(Float));
    return @as(Bits, @bitCast(@as(Float, @floatCast(value))));
}

pub inline fn readI32(value: Slot) i32 {
    return @bitCast(low32(value));
}

pub inline fn writeI32(value: i32) Slot {
    return @as(Slot, @as(u32, @bitCast(value)));
}
