//! Shared software shader bytecode and execution primitives.

pub const bytecode = @import("bytecode.zig");
pub const Program = @import("Program.zig");
pub const RegisterFile = @import("RegisterFile.zig");
pub const execution = @import("execution.zig");
pub const simd = @import("simd.zig");

pub const interpreter = @import("interpreter/interpreter.zig");
pub const jit = @import("jit/jit.zig");
