//! Optional native execution for Soft bytecode.

const std = @import("std");
const bc = @import("../bytecode.zig");
const simd = @import("../simd.zig");
const RegisterFile = @import("../RegisterFile.zig");

pub const enabled = @import("base").config.soft_jit;
pub const Kernel = if (enabled) @import("Kernel.zig") else void;

/// Borrowed entry point. Valid only while the owning Kernel is alive.
pub const Entry = struct {
    /// Receives the first slot of one lane in register-major storage.
    pub const Function = fn ([*]bc.Slot) callconv(.c) void;

    function: *const Function,
    steps: usize,
    register_count: usize,

    pub fn run(self: Entry, registers: *RegisterFile, execution_mask: simd.LaneMask) void {
        std.debug.assert(registers.registerCount() == self.register_count);
        var pending = execution_mask;
        while (pending != 0) {
            const lane: simd.Lane = @intCast(@ctz(pending));
            pending &= ~simd.laneBit(lane);
            const offset: usize = if (self.register_count == 0) 0 else lane;
            self.function(registers.registers.ptr + offset);
        }
    }
};

comptime {
    if (enabled and @import("builtin").is_test) _ = @import("test/test.zig");
}
