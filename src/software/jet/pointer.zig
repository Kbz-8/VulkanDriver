const std = @import("std");
const asmjit = @import("asmjit");
const Builder = @import("Builder.zig");
const value = @import("value.zig");

pub fn Ptr(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Child = T;

        b: *Builder,
        base: asmjit.Gp,
        disp: i32 = 0,

        pub fn field(self: Self, comptime name: std.meta.FieldEnum(T)) Ptr(@FieldType(T, @tagName(name))) {
            const offset: i64 = @intCast(@offsetOf(T, @tagName(name)));
            return self.byteOffset(@FieldType(T, @tagName(name)), offset);
        }

        pub fn cast(self: Self, comptime U: type) Ptr(U) {
            return .{ .b = self.b, .base = self.base, .disp = self.disp };
        }

        pub fn byteOffset(self: Self, comptime Target: type, offset: i64) Ptr(Target) {
            const total = @as(i64, self.disp) + offset;
            if (total >= std.math.minInt(i32) and total <= std.math.maxInt(i32)) {
                return .{ .b = self.b, .base = self.base, .disp = @intCast(total) };
            }
            const next_base = self.b.addGpOffset(self.base, total);
            return .{ .b = self.b, .base = next_base, .disp = 0 };
        }

        pub fn index(self: Self, idx: anytype) Self {
            const stride: usize = @sizeOf(T);
            if (stride == 0)
                return self;

            const idx_wide = widenIndex(self.b, idx);
            switch (idx_wide) {
                .imm => |c| return self.byteOffset(T, c * @as(i64, @intCast(stride))),
                .reg => |idx_reg| {
                    const scaled = scaleByStride(self.b, idx_reg, stride);
                    const next_base = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(usize));
                    self.b.emit(self.b.compiler.binary(.add, next_base, self.base, scaled));
                    return .{ .b = self.b, .base = next_base, .disp = self.disp };
                },
            }
        }

        pub fn addBytes(self: Self, bytes: anytype) Self {
            const off = widenIndex(self.b, bytes);
            switch (off) {
                .imm => |c| return self.byteOffset(T, c),
                .reg => |r| {
                    const next_base = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(usize));
                    self.b.emit(self.b.compiler.binary(.add, next_base, self.base, r));
                    return .{ .b = self.b, .base = next_base, .disp = self.disp };
                },
            }
        }

        pub fn address(self: Self) asmjit.Gp {
            if (self.disp == 0)
                return self.base;
            return self.b.addGpOffset(self.base, self.disp);
        }

        pub fn mem(self: Self) asmjit.Mem {
            return self.base.mem(self.disp);
        }

        pub fn toVar(self: Self) PtrVar(T) {
            const reg = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(*T));
            if (self.disp == 0) {
                self.b.emit(self.b.compiler.mov(reg, self.base));
            } else {
                const addr = self.b.addGpOffset(self.base, self.disp);
                self.b.emit(self.b.compiler.mov(reg, addr));
            }
            return .{ .b = self.b, .reg = reg };
        }

        pub fn load(self: Self) value.Val(T) {
            return loadFromMem(T, self.b, self.mem(), @alignOf(T));
        }

        pub fn loadUnaligned(self: Self) value.Val(T) {
            return loadFromMem(T, self.b, self.mem(), 1);
        }

        pub fn loadAligned(self: Self, comptime alignment: u32) value.Val(T) {
            return loadFromMem(T, self.b, self.mem(), alignment);
        }

        pub fn store(self: Self, val_in: anytype) void {
            storeToMem(T, self.b, self.mem(), val_in, @alignOf(T));
        }

        pub fn storeUnaligned(self: Self, val_in: anytype) void {
            storeToMem(T, self.b, self.mem(), val_in, 1);
        }

        pub fn storeAligned(self: Self, val_in: anytype, comptime alignment: u32) void {
            storeToMem(T, self.b, self.mem(), val_in, alignment);
        }

        pub fn addAssign(self: Self, delta: anytype) void {
            if (comptime value.classify(T) != .gp_int)
                @compileError("Ptr.addAssign requires an integer element type");
            const reg = self.b.materialize(T, self.b.readOperand(T, delta));
            const op: asmjit.ops.UniOpMR = switch (@typeInfo(T).int.bits) {
                8 => .add_u8,
                16 => .add_u16,
                32 => .add_u32,
                64 => .add_u64,
                else => unreachable,
            };
            self.b.emit(self.b.compiler.storeOp(op, self.mem(), reg));
        }
    };
}

pub fn PtrVar(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Child = T;

        b: *Builder,
        reg: asmjit.Gp,

        pub fn ptr(self: Self) Ptr(T) {
            const copy = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(*T));
            self.b.emit(self.b.compiler.mov(copy, self.reg));
            return .{ .b = self.b, .base = copy, .disp = 0 };
        }

        pub fn set(self: Self, other: anytype) void {
            const O = @TypeOf(other);
            if (O == Ptr(T)) {
                const addr = other.address();
                self.b.emit(self.b.compiler.mov(self.reg, addr));
            } else if (O == PtrVar(T)) {
                self.b.emit(self.b.compiler.mov(self.reg, other.reg));
            } else {
                @compileError("PtrVar.set expects Ptr(" ++ @typeName(T) ++ ") or PtrVar");
            }
        }

        pub fn advance(self: Self, count: anytype) void {
            const stride: usize = @sizeOf(T);
            if (stride == 0)
                return;
            const c = widenIndex(self.b, count);
            switch (c) {
                .imm => |n| {
                    const bytes = n * @as(i64, @intCast(stride));
                    self.advanceBytes(bytes);
                },
                .reg => |r| {
                    const scaled = scaleByStride(self.b, r, stride);
                    self.b.emit(self.b.compiler.binary(.add, self.reg, self.reg, scaled));
                },
            }
        }

        pub fn advanceBytes(self: Self, bytes: anytype) void {
            const off = widenIndex(self.b, bytes);
            switch (off) {
                .imm => |n| {
                    if (n == 0)
                        return;
                    if (n > 0 and n <= 4095) {
                        self.b.emit(self.b.compiler.binary(.add, self.reg, self.reg, @as(i32, @intCast(n))));
                    } else if (n < 0 and n >= -4095) {
                        self.b.emit(self.b.compiler.binary(.sub, self.reg, self.reg, @as(i32, @intCast(-n))));
                    } else {
                        const tmp = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(i64));
                        self.b.emit(self.b.compiler.mov(tmp, n));
                        self.b.emit(self.b.compiler.binary(.add, self.reg, self.reg, tmp));
                    }
                },
                .reg => |r| {
                    self.b.emit(self.b.compiler.binary(.add, self.reg, self.reg, r));
                },
            }
        }

        pub fn field(self: Self, comptime name: std.meta.FieldEnum(T)) Ptr(@FieldType(T, @tagName(name))) {
            const p: Ptr(T) = .{ .b = self.b, .base = self.reg, .disp = 0 };
            return p.field(name);
        }

        pub fn index(self: Self, idx: anytype) Ptr(T) {
            const p: Ptr(T) = .{ .b = self.b, .base = self.reg, .disp = 0 };
            return p.index(idx);
        }

        pub fn load(self: Self) value.Val(T) {
            return loadFromMem(T, self.b, self.reg.mem(0), @alignOf(T));
        }

        pub fn store(self: Self, val_in: anytype) void {
            storeToMem(T, self.b, self.reg.mem(0), val_in, @alignOf(T));
        }
    };
}

pub fn StackSlot(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Child = T;

        b: *Builder,
        mem: asmjit.Mem,

        pub fn field(self: Self, comptime name: std.meta.FieldEnum(T)) StackSlot(@FieldType(T, @tagName(name))) {
            const off: i32 = @intCast(@offsetOf(T, @tagName(name)));
            return .{ .b = self.b, .mem = self.mem.offset(off) };
        }

        pub fn load(self: Self) value.Val(T) {
            return loadFromMem(T, self.b, self.mem, @alignOf(T));
        }

        pub fn store(self: Self, val_in: anytype) void {
            storeToMem(T, self.b, self.mem, val_in, @alignOf(T));
        }
    };
}

fn loadFromMem(comptime T: type, b: *Builder, mem_op: asmjit.Mem, comptime alignment: u32) value.Val(T) {
    if (comptime (alignment == 0 or !std.math.isPowerOfTwo(alignment)))
        @compileError("alignment must be a non-zero power of two");

    switch (comptime value.classify(T)) {
        .gp_int => {
            const dst = b.allocReg(T);
            const info = @typeInfo(T).int;
            const load_op: asmjit.ops.UniOpRM = switch (info.bits) {
                8 => if (info.signedness == .signed) .load_i8 else .load_u8,
                16 => if (info.signedness == .signed) .load_i16 else .load_u16,
                32 => if (info.signedness == .signed) .load_i32 else .load_u32,
                64 => if (info.signedness == .signed) .load_i64 else .load_u64,
                else => unreachable,
            };
            b.emit(b.compiler.loadOp(load_op, dst, mem_op));
            return .{ .b = b, .storage = .{ .reg = dst } };
        },
        .gp_ptr => {
            const dst = b.allocReg(T);
            b.emit(b.compiler.loadOp(.load_reg, dst, mem_op));
            return .{ .b = b, .storage = .{ .reg = dst } };
        },
        .scalar_fp => {
            const dst = b.allocReg(T);
            const load_op: asmjit.ops.UniOpVM = if (T == f32) .load32_f32 else .load64_f64;
            b.emit(b.compiler.vecLoad(load_op, dst, mem_op, alignment, 0));
            return .{ .b = b, .storage = .{ .reg = dst } };
        },
        .simd_int, .simd_fp => {
            const dst = b.allocReg(T);
            b.emit(b.compiler.vecLoad(comptime value.vecLoadOp(T), dst, mem_op, alignment, 0));
            return .{ .b = b, .storage = .{ .reg = dst } };
        },
    }
}

fn storeToMem(comptime T: type, b: *Builder, mem_op: asmjit.Mem, val_in: anytype, comptime alignment: u32) void {
    if (comptime (alignment == 0 or !std.math.isPowerOfTwo(alignment)))
        @compileError("alignment must be a non-zero power of two");

    const op = b.readOperand(T, val_in);
    switch (comptime value.classify(T)) {
        .gp_int => {
            if (op == .imm and op.imm == 0) {
                const zero_op: asmjit.ops.UniOpM = switch (@typeInfo(T).int.bits) {
                    8 => .store_zero_u8,
                    16 => .store_zero_u16,
                    32 => .store_zero_u32,
                    64 => .store_zero_u64,
                    else => unreachable,
                };
                b.emit(b.compiler.memory(zero_op, mem_op));
                return;
            }
            const reg = b.materialize(T, op);
            const store_op: asmjit.ops.UniOpMR = switch (@typeInfo(T).int.bits) {
                8 => .store_u8,
                16 => .store_u16,
                32 => .store_u32,
                64 => .store_u64,
                else => unreachable,
            };
            b.emit(b.compiler.storeOp(store_op, mem_op, reg));
        },
        .gp_ptr => {
            const reg = b.materialize(T, op);
            b.emit(b.compiler.storeOp(.store_reg, mem_op, reg));
        },
        .scalar_fp => {
            const reg = b.materialize(T, op);
            const store_op: asmjit.ops.UniOpMV = if (T == f32) .store32_f32 else .store64_f64;
            b.emit(b.compiler.vecStore(store_op, mem_op, reg, alignment, 0));
        },
        .simd_int, .simd_fp => {
            const reg = b.materialize(T, op);
            b.emit(b.compiler.vecStore(comptime value.vecStoreOp(T), mem_op, reg, alignment, 0));
        },
    }
}

fn widenIndex(b: *Builder, idx: anytype) Builder.Operand(i64) {
    const I = @TypeOf(idx);
    if (I == comptime_int)
        return .{ .imm = @as(i64, idx) };
    if (@typeInfo(I) == .int)
        return .{ .imm = @intCast(idx) };
    if (@typeInfo(I) == .@"struct" and @hasDecl(I, "ValueType")) {
        const Inner = I.ValueType;
        if (comptime value.classify(Inner) != .gp_int)
            @compileError("index must be an integer value");
        if (Inner == i64 or Inner == u64) {
            return switch (b.readOperand(Inner, idx)) {
                .reg => |r| .{ .reg = r },
                .imm => |c| .{ .imm = @bitCast(c) },
            };
        }
        const widened = idx.as(i64);
        return b.readOperand(i64, widened);
    }
    @compileError("unsupported index type: " ++ @typeName(I));
}

fn scaleByStride(b: *Builder, idx_reg: asmjit.Gp, comptime stride: usize) asmjit.Gp {
    if (stride == 1)
        return idx_reg;
    const dst = b.emitVal(asmjit.Gp, b.compiler.newGp(i64));
    if (comptime std.math.isPowerOfTwo(stride)) {
        const shift: u32 = @ctz(stride);
        b.emit(b.compiler.binary(.sll, dst, idx_reg, shift));
    } else {
        const stride_reg = b.emitVal(asmjit.Gp, b.compiler.newGp(i64));
        b.emit(b.compiler.mov(stride_reg, @as(i64, @intCast(stride))));
        b.emit(b.compiler.binary(.mul, dst, idx_reg, stride_reg));
    }
    return dst;
}
