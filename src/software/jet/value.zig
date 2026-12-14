const std = @import("std");
const asmjit = @import("asmjit");
const Builder = @import("Builder.zig");

pub const Kind = enum {
    gp_int,
    gp_ptr,
    scalar_fp,
    simd_int,
    simd_fp,
};

pub fn classify(comptime T: type) Kind {
    return switch (@typeInfo(T)) {
        .int => |info| switch (info.bits) {
            8, 16, 32, 64 => .gp_int,
            else => @compileError("unsupported integer width for Jet value: " ++ @typeName(T)),
        },
        .pointer => .gp_ptr,
        .float => |info| switch (info.bits) {
            32, 64 => .scalar_fp,
            else => @compileError("unsupported float width for Jet value: " ++ @typeName(T)),
        },
        .vector => |v| blk: {
            _ = vecWidthFor(T);
            break :blk switch (@typeInfo(v.child)) {
                .int => |info| switch (info.bits) {
                    8, 16, 32, 64 => .simd_int,
                    else => @compileError("unsupported vector integer element width: " ++ @typeName(T)),
                },
                .float => |info| switch (info.bits) {
                    32, 64 => .simd_fp,
                    else => @compileError("unsupported vector float element width: " ++ @typeName(T)),
                },
                else => @compileError("unsupported vector element type: " ++ @typeName(T)),
            };
        },
        else => @compileError("unsupported Jet value type: " ++ @typeName(T)),
    };
}

pub fn RegFor(comptime T: type) type {
    return switch (classify(T)) {
        .gp_int, .gp_ptr => asmjit.Gp,
        .scalar_fp, .simd_int, .simd_fp => asmjit.Vec,
    };
}

pub fn vecWidthFor(comptime T: type) asmjit.VecWidth {
    const info = @typeInfo(T);
    if (info != .vector)
        @compileError("expected a @Vector type");
    const total_bits = info.vector.len * @bitSizeOf(info.vector.child);
    return switch (total_bits) {
        128 => .b128,
        256 => .b256,
        512 => .b512,
        else => @compileError("SIMD vector must be 128, 256, or 512 bits wide: " ++ @typeName(T)),
    };
}

pub fn vecLoadOp(comptime T: type) asmjit.ops.UniOpVM {
    const info = @typeInfo(T).vector;
    const width = vecWidthFor(T);
    const child = info.child;
    return switch (width) {
        .b128 => if (child == f32) .load128_f32 else if (child == f64) .load128_f64 else if (@bitSizeOf(child) == 64) .load128_u64 else .load128_u32,
        .b256 => if (child == f32) .load256_f32 else if (child == f64) .load256_f64 else if (@bitSizeOf(child) == 64) .load256_u64 else .load256_u32,
        .b512 => if (child == f32) .load512_f32 else if (child == f64) .load512_f64 else if (@bitSizeOf(child) == 64) .load512_u64 else .load512_u32,
    };
}

pub fn vecStoreOp(comptime T: type) asmjit.ops.UniOpMV {
    const info = @typeInfo(T).vector;
    const width = vecWidthFor(T);
    const child = info.child;
    return switch (width) {
        .b128 => if (child == f32) .store128_f32 else if (child == f64) .store128_f64 else if (@bitSizeOf(child) == 64) .store128_u64 else .store128_u32,
        .b256 => if (child == f32) .store256_f32 else if (child == f64) .store256_f64 else if (@bitSizeOf(child) == 64) .store256_u64 else .store256_u32,
        .b512 => if (child == f32) .store512_f32 else if (child == f64) .store512_f64 else if (@bitSizeOf(child) == 64) .store512_u64 else .store512_u32,
    };
}

pub const Cond = struct {
    b: *Builder,
    raw: asmjit.Condition,

    pub fn invert(self: Cond) Cond {
        var copy = self;
        copy.raw.comparison = switch (self.raw.comparison) {
            .eq => .ne,
            .ne => .eq,
            .signed_lt => .signed_ge,
            .signed_le => .signed_gt,
            .signed_gt => .signed_le,
            .signed_ge => .signed_lt,
            .unsigned_lt => .unsigned_ge,
            .unsigned_le => .unsigned_gt,
            .unsigned_gt => .unsigned_le,
            .unsigned_ge => .unsigned_lt,
        };
        return copy;
    }
};

pub fn Mask(comptime lanes: comptime_int, comptime elem_bits: comptime_int) type {
    const total_bits = lanes * elem_bits;
    const width: asmjit.VecWidth = switch (total_bits) {
        128 => .b128,
        256 => .b256,
        512 => .b512,
        else => @compileError("Mask total width must be 128, 256, or 512 bits"),
    };

    return struct {
        const Self = @This();

        b: *Builder,
        reg: asmjit.Vec,

        pub fn bitAnd(self: Self, rhs: Self) Self {
            const dst = self.b.emitVal(asmjit.Vec, self.b.compiler.newVec(width));
            self.b.emit(self.b.compiler.vecBinary(.and_u32, dst, self.reg, rhs.reg));
            return .{ .b = self.b, .reg = dst };
        }

        pub fn bitOr(self: Self, rhs: Self) Self {
            const dst = self.b.emitVal(asmjit.Vec, self.b.compiler.newVec(width));
            self.b.emit(self.b.compiler.vecBinary(.or_u32, dst, self.reg, rhs.reg));
            return .{ .b = self.b, .reg = dst };
        }

        pub fn bitXor(self: Self, rhs: Self) Self {
            const dst = self.b.emitVal(asmjit.Vec, self.b.compiler.newVec(width));
            self.b.emit(self.b.compiler.vecBinary(.xor_u32, dst, self.reg, rhs.reg));
            return .{ .b = self.b, .reg = dst };
        }

        pub fn bitNot(self: Self) Self {
            const dst = self.b.emitVal(asmjit.Vec, self.b.compiler.newVec(width));
            self.b.emit(self.b.compiler.vecUnary(.not_u32, dst, self.reg));
            return .{ .b = self.b, .reg = dst };
        }

        pub fn any(self: Self) Cond {
            if (comptime width != .b128)
                @compileError("Mask.any currently supports 128-bit masks");
            const lo = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(u64));
            const hi = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(u64));
            self.b.emit(self.b.compiler.vecScalar(.extract_u64, lo, self.reg, 0));
            self.b.emit(self.b.compiler.vecScalar(.extract_u64, hi, self.reg, 1));
            self.b.emit(self.b.compiler.binary(.@"or", lo, lo, hi));
            return .{ .b = self.b, .raw = asmjit.compare(.ne, lo, 0) };
        }

        pub fn none(self: Self) Cond {
            return self.any().invert();
        }

        pub fn all(self: Self) Cond {
            if (comptime width != .b128)
                @compileError("Mask.all currently supports 128-bit masks");
            const lo = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(u64));
            const hi = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(u64));
            const all_ones = self.b.emitVal(asmjit.Gp, self.b.compiler.newGp(u64));
            self.b.emit(self.b.compiler.vecScalar(.extract_u64, lo, self.reg, 0));
            self.b.emit(self.b.compiler.vecScalar(.extract_u64, hi, self.reg, 1));
            self.b.emit(self.b.compiler.binary(.@"and", lo, lo, hi));
            self.b.emit(self.b.compiler.mov(all_ones, std.math.maxInt(u64)));
            return .{ .b = self.b, .raw = asmjit.compare(.eq, lo, all_ones) };
        }
    };
}

pub fn CmpResult(comptime T: type) type {
    return switch (classify(T)) {
        .gp_int, .gp_ptr, .scalar_fp => Cond,
        .simd_int, .simd_fp => blk: {
            const v = @typeInfo(T).vector;
            break :blk Mask(v.len, @bitSizeOf(v.child));
        },
    };
}

pub fn Val(comptime T: type) type {
    _ = classify(T);

    return struct {
        const Self = @This();
        pub const ValueType = T;

        pub const Storage = union(enum) {
            reg: RegFor(T),
            imm: T,
        };

        b: *Builder,
        storage: Storage,

        pub fn toVar(self: Self) Var(T) {
            return self.b.local(T, self);
        }

        pub fn materialize(self: Self) RegFor(T) {
            return self.b.materialize(T, self.b.readOperand(T, self));
        }

        pub fn add(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .add, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn sub(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .sub, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn mul(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .mul, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn div(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .div, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn rem(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .rem, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn min(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .min, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn max(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .max, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn bitAnd(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .bit_and, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn bitOr(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .bit_or, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn bitXor(self: Self, rhs: anytype) Self {
            return emitBinaryOp(T, self.b, .bit_xor, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn shl(self: Self, amount: anytype) Self {
            return emitShiftOp(T, self.b, .shl, self.b.readOperand(T, self), amount);
        }
        pub fn shr(self: Self, amount: anytype) Self {
            return emitShiftOp(T, self.b, .shr, self.b.readOperand(T, self), amount);
        }

        pub fn neg(self: Self) Self {
            return emitUnaryOp(T, self.b, .neg, self.b.readOperand(T, self));
        }
        pub fn abs(self: Self) Self {
            return emitUnaryOp(T, self.b, .abs, self.b.readOperand(T, self));
        }
        pub fn bitNot(self: Self) Self {
            return emitUnaryOp(T, self.b, .bit_not, self.b.readOperand(T, self));
        }
        pub fn sqrt(self: Self) Self {
            return emitUnaryOp(T, self.b, .sqrt, self.b.readOperand(T, self));
        }
        pub fn floor(self: Self) Self {
            return emitUnaryOp(T, self.b, .floor, self.b.readOperand(T, self));
        }
        pub fn ceil(self: Self) Self {
            return emitUnaryOp(T, self.b, .ceil, self.b.readOperand(T, self));
        }
        pub fn trunc(self: Self) Self {
            return emitUnaryOp(T, self.b, .trunc, self.b.readOperand(T, self));
        }
        pub fn round(self: Self) Self {
            return emitUnaryOp(T, self.b, .round, self.b.readOperand(T, self));
        }

        pub fn fma(self: Self, mul_rhs: anytype, add_rhs: anytype) Self {
            return emitFmaOp(T, self.b, .m_add, self.b.readOperand(T, self), self.b.readOperand(T, mul_rhs), self.b.readOperand(T, add_rhs));
        }
        pub fn fms(self: Self, mul_rhs: anytype, sub_rhs: anytype) Self {
            return emitFmaOp(T, self.b, .m_sub, self.b.readOperand(T, self), self.b.readOperand(T, mul_rhs), self.b.readOperand(T, sub_rhs));
        }

        pub fn eq(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .eq, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn ne(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .ne, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn lt(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .lt, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn le(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .le, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn gt(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .gt, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }
        pub fn ge(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .ge, self.b.readOperand(T, self), self.b.readOperand(T, rhs));
        }

        pub fn testBits(self: Self, mask: anytype) Cond {
            if (comptime classify(T) != .gp_int)
                @compileError("testBits requires an integer type");
            return self.bitAnd(mask).ne(0);
        }

        pub fn as(self: Self, comptime U: type) Val(U) {
            return emitCastOp(T, U, self.b, self.b.readOperand(T, self));
        }

        pub fn bitCast(self: Self, comptime U: type) Val(U) {
            return emitBitCastOp(T, U, self.b, self.b.readOperand(T, self));
        }

        pub fn roundToInt(self: Self, comptime IntT: type) Val(IntT) {
            return emitRoundToIntOp(T, IntT, self.b, self.b.readOperand(T, self));
        }

        pub fn swizzle(self: Self, comptime order: [4]u2) Self {
            return emitSwizzleOp(T, self.b, self.b.readOperand(T, self), order);
        }

        pub fn extract(self: Self, comptime lane: u32) Val(@typeInfo(T).vector.child) {
            return emitExtractOp(T, self.b, self.b.readOperand(T, self), lane);
        }

        pub fn insert(self: Self, comptime lane: u32, scalar: anytype) Self {
            const Elem = @typeInfo(T).vector.child;
            return emitInsertOp(T, self.b, self.b.readOperand(T, self), lane, self.b.readOperand(Elem, scalar));
        }
    };
}

pub fn Var(comptime T: type) type {
    _ = classify(T);

    return struct {
        const Self = @This();
        pub const ValueType = T;

        b: *Builder,
        reg: RegFor(T),

        pub fn set(self: Self, rhs: anytype) void {
            self.b.copyInto(T, self.reg, self.b.readOperand(T, rhs));
        }

        pub fn snapshot(self: Self) Val(T) {
            const dst = self.b.allocReg(T);
            self.b.copyInto(T, dst, .{ .reg = self.reg });
            return .{ .b = self.b, .storage = .{ .reg = dst } };
        }

        pub fn addAssign(self: Self, rhs: anytype) void {
            emitBinaryInto(T, self.b, self.reg, .add, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn subAssign(self: Self, rhs: anytype) void {
            emitBinaryInto(T, self.b, self.reg, .sub, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn mulAssign(self: Self, rhs: anytype) void {
            emitBinaryInto(T, self.b, self.reg, .mul, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn andAssign(self: Self, rhs: anytype) void {
            emitBinaryInto(T, self.b, self.reg, .bit_and, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn orAssign(self: Self, rhs: anytype) void {
            emitBinaryInto(T, self.b, self.reg, .bit_or, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn xorAssign(self: Self, rhs: anytype) void {
            emitBinaryInto(T, self.b, self.reg, .bit_xor, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn shlAssign(self: Self, amount: anytype) void {
            emitShiftInto(T, self.b, self.reg, .shl, .{ .reg = self.reg }, amount);
        }
        pub fn shrAssign(self: Self, amount: anytype) void {
            emitShiftInto(T, self.b, self.reg, .shr, .{ .reg = self.reg }, amount);
        }
        pub fn inc(self: Self) void {
            self.addAssign(1);
        }
        pub fn dec(self: Self) void {
            self.subAssign(1);
        }

        pub fn add(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .add, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn sub(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .sub, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn mul(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .mul, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn div(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .div, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn rem(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .rem, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn min(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .min, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn max(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .max, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn bitAnd(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .bit_and, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn bitOr(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .bit_or, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn bitXor(self: Self, rhs: anytype) Val(T) {
            return emitBinaryOp(T, self.b, .bit_xor, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn shl(self: Self, amount: anytype) Val(T) {
            return emitShiftOp(T, self.b, .shl, .{ .reg = self.reg }, amount);
        }
        pub fn shr(self: Self, amount: anytype) Val(T) {
            return emitShiftOp(T, self.b, .shr, .{ .reg = self.reg }, amount);
        }

        pub fn neg(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .neg, .{ .reg = self.reg });
        }
        pub fn abs(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .abs, .{ .reg = self.reg });
        }
        pub fn bitNot(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .bit_not, .{ .reg = self.reg });
        }
        pub fn sqrt(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .sqrt, .{ .reg = self.reg });
        }
        pub fn floor(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .floor, .{ .reg = self.reg });
        }
        pub fn ceil(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .ceil, .{ .reg = self.reg });
        }
        pub fn trunc(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .trunc, .{ .reg = self.reg });
        }
        pub fn round(self: Self) Val(T) {
            return emitUnaryOp(T, self.b, .round, .{ .reg = self.reg });
        }

        pub fn fma(self: Self, mul_rhs: anytype, add_rhs: anytype) Val(T) {
            return emitFmaOp(T, self.b, .m_add, .{ .reg = self.reg }, self.b.readOperand(T, mul_rhs), self.b.readOperand(T, add_rhs));
        }
        pub fn fms(self: Self, mul_rhs: anytype, sub_rhs: anytype) Val(T) {
            return emitFmaOp(T, self.b, .m_sub, .{ .reg = self.reg }, self.b.readOperand(T, mul_rhs), self.b.readOperand(T, sub_rhs));
        }

        pub fn eq(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .eq, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn ne(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .ne, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn lt(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .lt, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn le(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .le, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn gt(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .gt, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }
        pub fn ge(self: Self, rhs: anytype) CmpResult(T) {
            return emitCmpOp(T, self.b, .ge, .{ .reg = self.reg }, self.b.readOperand(T, rhs));
        }

        pub fn testBits(self: Self, mask: anytype) Cond {
            if (comptime classify(T) != .gp_int)
                @compileError("testBits requires an integer type");
            return self.bitAnd(mask).ne(0);
        }

        pub fn as(self: Self, comptime U: type) Val(U) {
            return emitCastOp(T, U, self.b, .{ .reg = self.reg });
        }

        pub fn bitCast(self: Self, comptime U: type) Val(U) {
            return self.snapshot().bitCast(U);
        }

        pub fn roundToInt(self: Self, comptime IntT: type) Val(IntT) {
            return emitRoundToIntOp(T, IntT, self.b, .{ .reg = self.reg });
        }

        pub fn swizzle(self: Self, comptime order: [4]u2) Val(T) {
            return emitSwizzleOp(T, self.b, .{ .reg = self.reg }, order);
        }

        pub fn extract(self: Self, comptime lane: u32) Val(@typeInfo(T).vector.child) {
            return emitExtractOp(T, self.b, .{ .reg = self.reg }, lane);
        }

        pub fn insert(self: Self, comptime lane: u32, scalar: anytype) Val(T) {
            const Elem = @typeInfo(T).vector.child;
            return emitInsertOp(T, self.b, .{ .reg = self.reg }, lane, self.b.readOperand(Elem, scalar));
        }

        pub fn setLane(self: Self, comptime lane: u32, scalar: anytype) void {
            const Elem = @typeInfo(T).vector.child;
            emitInsertInto(T, self.b, self.reg, lane, self.b.readOperand(Elem, scalar));
        }
    };
}

const BinaryOp = enum { add, sub, mul, div, rem, min, max, bit_and, bit_or, bit_xor };
const ShiftOp = enum { shl, shr };
const UnaryOp = enum { neg, abs, bit_not, sqrt, floor, ceil, trunc, round };
const FmaOp = enum { m_add, m_sub };
const CmpOp = enum { eq, ne, lt, le, gt, ge };

fn emitBinaryOp(comptime T: type, b: *Builder, comptime op: BinaryOp, lhs: Builder.Operand(T), rhs: Builder.Operand(T)) Val(T) {
    if (comptime classify(T) == .gp_int) {
        if (lhs == .imm and rhs == .imm) {
            if (foldGpInt(T, op, lhs.imm, rhs.imm)) |folded| {
                return .{ .b = b, .storage = .{ .imm = folded } };
            }
        }
    }
    const dst = b.allocReg(T);
    emitBinaryInto(T, b, dst, op, lhs, rhs);

    return .{
        .b = b,
        .storage = .{
            .reg = dst,
        },
    };
}

fn foldGpInt(comptime T: type, comptime op: BinaryOp, a: T, b_val: T) ?T {
    return switch (op) {
        .add => a +% b_val,
        .sub => a -% b_val,
        .mul => a *% b_val,
        .div => if (b_val == 0 or (@typeInfo(T).int.signedness == .signed and a == std.math.minInt(T) and b_val == -1)) null else @divTrunc(a, b_val),
        .rem => if (b_val == 0 or (@typeInfo(T).int.signedness == .signed and a == std.math.minInt(T) and b_val == -1)) null else @rem(a, b_val),
        .min => @min(a, b_val),
        .max => @max(a, b_val),
        .bit_and => a & b_val,
        .bit_or => a | b_val,
        .bit_xor => a ^ b_val,
    };
}

fn emitBinaryInto(comptime T: type, b: *Builder, dst: RegFor(T), comptime op: BinaryOp, lhs_in: Builder.Operand(T), rhs_in: Builder.Operand(T)) void {
    switch (comptime classify(T)) {
        .gp_int => {
            const info = @typeInfo(T).int;
            const is_signed = info.signedness == .signed;

            var lhs = lhs_in;
            var rhs = rhs_in;
            if (comptime (op == .add or op == .mul or op == .bit_and or op == .bit_or or op == .bit_xor or op == .min or op == .max)) {
                if (lhs == .imm and rhs == .reg) {
                    const tmp = lhs;
                    lhs = rhs;
                    rhs = tmp;
                }
            }

            if (comptime (op == .div or op == .rem)) {
                emitGpDivRem(T, b, dst, op, lhs, rhs);
                return;
            }

            const lhs_reg = b.materialize(T, lhs);
            const ujit_op: asmjit.ops.UniOpRRR = switch (op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
                .min => if (is_signed) .s_min else .u_min,
                .max => if (is_signed) .s_max else .u_max,
                .bit_and => .@"and",
                .bit_or => .@"or",
                .bit_xor => .xor,
                .div, .rem => unreachable,
            };

            const allow_imm = comptime (op == .add or op == .sub or op == .bit_and or op == .bit_or or op == .bit_xor);
            if (allow_imm and rhs == .imm and fitsSmallSignedImm(T, rhs.imm)) {
                b.emit(b.compiler.binary(ujit_op, dst, lhs_reg, Builder.widenGpImm(T, rhs.imm)));
            } else {
                const rhs_reg = b.materialize(T, rhs);
                b.emit(b.compiler.binary(ujit_op, dst, lhs_reg, rhs_reg));
            }
            if (comptime (op == .add or op == .sub or op == .mul)) {
                b.normalizeNarrow(T, dst);
            }
        },
        .scalar_fp => {
            const lhs_reg = b.materialize(T, lhs_in);
            const rhs_reg = b.materialize(T, rhs_in);
            const ujit_op: asmjit.ops.UniOpVVV = switch (op) {
                .add => if (T == f32) .add_f32_s else .add_f64_s,
                .sub => if (T == f32) .sub_f32_s else .sub_f64_s,
                .mul => if (T == f32) .mul_f32_s else .mul_f64_s,
                .div => if (T == f32) .div_f32_s else .div_f64_s,
                .min => if (T == f32) .min_f32_s else .min_f64_s,
                .max => if (T == f32) .max_f32_s else .max_f64_s,
                else => @compileError("unsupported scalar float operation: " ++ @tagName(op)),
            };
            b.emit(b.compiler.vecBinary(ujit_op, dst, lhs_reg, rhs_reg));
        },
        .simd_fp => {
            const child = @typeInfo(T).vector.child;
            const lhs_reg = b.materialize(T, lhs_in);
            const rhs_reg = b.materialize(T, rhs_in);
            const ujit_op: asmjit.ops.UniOpVVV = switch (op) {
                .add => if (child == f32) .add_f32 else .add_f64,
                .sub => if (child == f32) .sub_f32 else .sub_f64,
                .mul => if (child == f32) .mul_f32 else .mul_f64,
                .div => if (child == f32) .div_f32 else .div_f64,
                .min => if (child == f32) .min_f32 else .min_f64,
                .max => if (child == f32) .max_f32 else .max_f64,
                .bit_and => if (child == f32) .and_f32 else .and_f64,
                .bit_or => if (child == f32) .or_f32 else .or_f64,
                .bit_xor => if (child == f32) .xor_f32 else .xor_f64,
                else => @compileError("unsupported SIMD float operation: " ++ @tagName(op)),
            };
            b.emit(b.compiler.vecBinary(ujit_op, dst, lhs_reg, rhs_reg));
        },
        .simd_int => {
            const child = @typeInfo(T).vector.child;
            const info = @typeInfo(child).int;
            const lhs_reg = b.materialize(T, lhs_in);
            const rhs_reg = b.materialize(T, rhs_in);
            const ujit_op: asmjit.ops.UniOpVVV = switch (op) {
                .add => switch (info.bits) {
                    8 => .add_u8,
                    16 => .add_u16,
                    32 => .add_u32,
                    64 => .add_u64,
                    else => unreachable,
                },
                .sub => switch (info.bits) {
                    8 => .sub_u8,
                    16 => .sub_u16,
                    32 => .sub_u32,
                    64 => .sub_u64,
                    else => unreachable,
                },
                .mul => switch (info.bits) {
                    16 => .mul_u16,
                    32 => .mul_u32,
                    64 => .mul_u64,
                    else => @compileError("SIMD integer multiply requires 16/32/64-bit lanes"),
                },
                .min => switch (info.bits) {
                    8 => if (info.signedness == .signed) .min_i8 else .min_u8,
                    16 => if (info.signedness == .signed) .min_i16 else .min_u16,
                    32 => if (info.signedness == .signed) .min_i32 else .min_u32,
                    64 => if (info.signedness == .signed) .min_i64 else .min_u64,
                    else => unreachable,
                },
                .max => switch (info.bits) {
                    8 => if (info.signedness == .signed) .max_i8 else .max_u8,
                    16 => if (info.signedness == .signed) .max_i16 else .max_u16,
                    32 => if (info.signedness == .signed) .max_i32 else .max_u32,
                    64 => if (info.signedness == .signed) .max_i64 else .max_u64,
                    else => unreachable,
                },
                .bit_and => if (info.bits == 64) .and_u64 else .and_u32,
                .bit_or => if (info.bits == 64) .or_u64 else .or_u32,
                .bit_xor => if (info.bits == 64) .xor_u64 else .xor_u32,
                else => @compileError("unsupported SIMD integer operation: " ++ @tagName(op)),
            };
            b.emit(b.compiler.vecBinary(ujit_op, dst, lhs_reg, rhs_reg));
        },
        .gp_ptr => @compileError("use Ptr methods for pointer arithmetic"),
    }
}

fn emitGpDivRem(comptime T: type, b: *Builder, dst: asmjit.Gp, comptime op: BinaryOp, lhs_in: Builder.Operand(T), rhs_in: Builder.Operand(T)) void {
    const info = @typeInfo(T).int;
    const lhs_reg = b.materialize(T, lhs_in);
    const rhs_reg = b.materialize(T, rhs_in);

    if (info.signedness == .unsigned) {
        const ujit_op: asmjit.ops.UniOpRRR = if (op == .div) .u_div else .u_mod;
        b.emit(b.compiler.binary(ujit_op, dst, lhs_reg, rhs_reg));
        b.normalizeNarrow(T, dst);
        return;
    }

    const abs_lhs = b.allocReg(T);
    const abs_rhs = b.allocReg(T);
    b.emit(b.compiler.unary(.abs, abs_lhs, lhs_reg));
    b.emit(b.compiler.unary(.abs, abs_rhs, rhs_reg));

    const q = b.allocReg(T);
    const ujit_op: asmjit.ops.UniOpRRR = if (op == .div) .u_div else .u_mod;
    b.emit(b.compiler.binary(ujit_op, q, abs_lhs, abs_rhs));

    const neg_q = b.allocReg(T);
    b.emit(b.compiler.unary(.neg, neg_q, q));

    if (op == .div) {
        const sign = b.allocReg(T);
        b.emit(b.compiler.binary(.xor, sign, lhs_reg, rhs_reg));
        b.emit(b.compiler.select(dst, neg_q, q, asmjit.compare(.signed_lt, sign, 0)));
    } else {
        b.emit(b.compiler.select(dst, neg_q, q, asmjit.compare(.signed_lt, lhs_reg, 0)));
    }

    b.normalizeNarrow(T, dst);
}

fn fitsSmallSignedImm(comptime T: type, value_imm: T) bool {
    const info = @typeInfo(T).int;
    if (info.bits < 32)
        return true;
    if (info.bits == 32) {
        if (info.signedness == .signed)
            return value_imm >= 0 and value_imm <= 4095;
        return value_imm <= 4095;
    }

    if (info.signedness == .signed)
        return value_imm >= 0 and value_imm <= 4095;
    return value_imm <= 4095;
}

fn emitShiftOp(comptime T: type, b: *Builder, comptime op: ShiftOp, lhs: Builder.Operand(T), amount: anytype) Val(T) {
    if (comptime classify(T) == .gp_int) {
        const ShiftT = std.math.Log2Int(T);
        const amt_op = b.readOperand(u32, amount);
        if (lhs == .imm and amt_op == .imm) {
            const s: ShiftT = @intCast(amt_op.imm);
            const folded: T = if (op == .shl) lhs.imm << s else lhs.imm >> s;
            return .{ .b = b, .storage = .{ .imm = folded } };
        }
    }

    const dst = b.allocReg(T);
    emitShiftInto(T, b, dst, op, lhs, amount);

    return .{
        .b = b,
        .storage = .{
            .reg = dst,
        },
    };
}

fn emitShiftInto(comptime T: type, b: *Builder, dst: RegFor(T), comptime op: ShiftOp, lhs_in: Builder.Operand(T), amount: anytype) void {
    switch (comptime classify(T)) {
        .gp_int => {
            const info = @typeInfo(T).int;
            const lhs_reg = b.materialize(T, lhs_in);
            const ujit_op: asmjit.ops.UniOpRRR = switch (op) {
                .shl => .sll,
                .shr => if (info.signedness == .signed) .sra else .srl,
            };
            const amt_op = b.readOperand(u32, amount);
            switch (amt_op) {
                .imm => |c| b.emit(b.compiler.binary(ujit_op, dst, lhs_reg, c)),
                .reg => |r| {
                    if (comptime info.bits == 64) {
                        const r64 = emitCastOp(u32, u64, b, .{ .reg = r });
                        b.emit(b.compiler.binary(ujit_op, dst, lhs_reg, b.materialize(u64, b.readOperand(u64, r64))));
                    } else {
                        b.emit(b.compiler.binary(ujit_op, dst, lhs_reg, r));
                    }
                },
            }
            if (comptime op == .shl)
                b.normalizeNarrow(T, dst);
        },
        .simd_int => {
            const child = @typeInfo(T).vector.child;
            const info = @typeInfo(child).int;
            const shift_imm: u32 = switch (@typeInfo(@TypeOf(amount))) {
                .comptime_int => @as(u32, amount),
                .int => @intCast(amount),
                else => @compileError("SIMD shift requires a host or comptime integer shift amount"),
            };
            const lhs_reg = b.materialize(T, lhs_in);
            const ujit_op: asmjit.ops.UniOpVVI = switch (op) {
                .shl => switch (info.bits) {
                    16 => .sll_u16,
                    32 => .sll_u32,
                    64 => .sll_u64,
                    else => @compileError("SIMD shift requires 16/32/64-bit integer lanes"),
                },
                .shr => switch (info.bits) {
                    16 => if (info.signedness == .signed) .sra_i16 else .srl_u16,
                    32 => if (info.signedness == .signed) .sra_i32 else .srl_u32,
                    64 => if (info.signedness == .signed) .sra_i64 else .srl_u64,
                    else => @compileError("SIMD shift requires 16/32/64-bit integer lanes"),
                },
            };
            b.emit(b.compiler.vecUnaryImm(ujit_op, dst, lhs_reg, shift_imm));
        },
        else => @compileError("shift is only supported for integer and SIMD integer types"),
    }
}

fn emitUnaryOp(comptime T: type, b: *Builder, comptime op: UnaryOp, src: Builder.Operand(T)) Val(T) {
    if (comptime classify(T) == .gp_int) {
        if (src == .imm) {
            const c = src.imm;
            const folded: T = switch (op) {
                .neg => 0 -% c,
                .bit_not => ~c,
                .abs => if (@typeInfo(T).int.signedness == .signed) (if (c < 0) 0 -% c else c) else c,
                else => @compileError("unsupported GP integer unary op: " ++ @tagName(op)),
            };
            return .{ .b = b, .storage = .{ .imm = folded } };
        }
    }

    const dst = b.allocReg(T);
    const src_reg = b.materialize(T, src);

    switch (comptime classify(T)) {
        .gp_int => {
            const ujit_op: asmjit.ops.UniOpRR = switch (op) {
                .neg => .neg,
                .abs => .abs,
                .bit_not => .not,
                else => @compileError("unsupported GP integer unary op: " ++ @tagName(op)),
            };
            b.emit(b.compiler.unary(ujit_op, dst, src_reg));
            b.normalizeNarrow(T, dst);
        },
        .scalar_fp => {
            const ujit_op: asmjit.ops.UniOpVV = switch (op) {
                .neg => if (T == f32) .neg_f32_s else .neg_f64_s,
                .abs => if (T == f32) .abs_f32_s else .abs_f64_s,
                .sqrt => if (T == f32) .sqrt_f32_s else .sqrt_f64_s,
                .floor => if (T == f32) .floor_f32_s else .floor_f64_s,
                .ceil => if (T == f32) .ceil_f32_s else .ceil_f64_s,
                .trunc => if (T == f32) .trunc_f32_s else .trunc_f64_s,
                .round => if (T == f32) .round_even_f32_s else .round_even_f64_s,
                else => @compileError("unsupported scalar float unary op: " ++ @tagName(op)),
            };
            b.emit(b.compiler.vecUnary(ujit_op, dst, src_reg));
        },
        .simd_fp => {
            const child = @typeInfo(T).vector.child;
            const ujit_op: asmjit.ops.UniOpVV = switch (op) {
                .neg => if (child == f32) .neg_f32 else .neg_f64,
                .abs => if (child == f32) .abs_f32 else .abs_f64,
                .bit_not => if (child == f32) .not_f32 else .not_f64,
                .sqrt => if (child == f32) .sqrt_f32 else .sqrt_f64,
                .floor => if (child == f32) .floor_f32 else .floor_f64,
                .ceil => if (child == f32) .ceil_f32 else .ceil_f64,
                .trunc => if (child == f32) .trunc_f32 else .trunc_f64,
                .round => if (child == f32) .round_even_f32 else .round_even_f64,
            };
            b.emit(b.compiler.vecUnary(ujit_op, dst, src_reg));
        },
        .simd_int => {
            const child = @typeInfo(T).vector.child;
            const info = @typeInfo(child).int;
            switch (op) {
                .abs => {
                    const ujit_op: asmjit.ops.UniOpVV = switch (info.bits) {
                        8 => .abs_i8,
                        16 => .abs_i16,
                        32 => .abs_i32,
                        64 => .abs_i64,
                        else => unreachable,
                    };
                    b.emit(b.compiler.vecUnary(ujit_op, dst, src_reg));
                },
                .bit_not => {
                    const ujit_op: asmjit.ops.UniOpVV = if (info.bits == 64) .not_u64 else .not_u32;
                    b.emit(b.compiler.vecUnary(ujit_op, dst, src_reg));
                },
                .neg => {
                    const zero = b.materialize(T, .{ .imm = @splat(0) });
                    emitBinaryInto(T, b, dst, .sub, .{ .reg = zero }, .{ .reg = src_reg });
                },
                else => @compileError("unsupported SIMD integer unary op: " ++ @tagName(op)),
            }
        },
        .gp_ptr => @compileError("unary ops are unsupported on pointers"),
    }

    return .{ .b = b, .storage = .{ .reg = dst } };
}

fn emitFmaOp(comptime T: type, b: *Builder, comptime op: FmaOp, a: Builder.Operand(T), mul_b: Builder.Operand(T), add_c: Builder.Operand(T)) Val(T) {
    const dst = b.allocReg(T);
    const a_reg = b.materialize(T, a);
    const b_reg = b.materialize(T, mul_b);
    const c_reg = b.materialize(T, add_c);
    const ujit_op: asmjit.ops.UniOpVVVV = switch (comptime classify(T)) {
        .scalar_fp => switch (op) {
            .m_add => if (T == f32) .m_add_f32_s else .m_add_f64_s,
            .m_sub => if (T == f32) .m_sub_f32_s else .m_sub_f64_s,
        },
        .simd_fp => blk: {
            const child = @typeInfo(T).vector.child;
            break :blk switch (op) {
                .m_add => if (child == f32) .m_add_f32 else .m_add_f64,
                .m_sub => if (child == f32) .m_sub_f32 else .m_sub_f64,
            };
        },
        else => @compileError("fma/fms requires float or SIMD float type"),
    };
    b.emit(b.compiler.vecTernary(ujit_op, dst, a_reg, b_reg, c_reg));
    return .{ .b = b, .storage = .{ .reg = dst } };
}

fn emitCmpOp(comptime T: type, b: *Builder, comptime op: CmpOp, lhs_in: Builder.Operand(T), rhs_in: Builder.Operand(T)) CmpResult(T) {
    switch (comptime classify(T)) {
        .gp_int => {
            const is_signed = @typeInfo(T).int.signedness == .signed;
            const cmp: asmjit.Comparison = switch (op) {
                .eq => .eq,
                .ne => .ne,
                .lt => if (is_signed) .signed_lt else .unsigned_lt,
                .le => if (is_signed) .signed_le else .unsigned_le,
                .gt => if (is_signed) .signed_gt else .unsigned_gt,
                .ge => if (is_signed) .signed_ge else .unsigned_ge,
            };
            const lhs_reg = b.materialize(T, lhs_in);
            if (rhs_in == .imm and fitsSmallSignedImm(T, rhs_in.imm)) {
                return .{ .b = b, .raw = asmjit.compare(cmp, lhs_reg, Builder.widenGpImm(T, rhs_in.imm)) };
            }
            const rhs_reg = b.materialize(T, rhs_in);
            return .{ .b = b, .raw = asmjit.compare(cmp, lhs_reg, rhs_reg) };
        },
        .gp_ptr => {
            const cmp: asmjit.Comparison = switch (op) {
                .eq => .eq,
                .ne => .ne,
                .lt => .unsigned_lt,
                .le => .unsigned_le,
                .gt => .unsigned_gt,
                .ge => .unsigned_ge,
            };
            const lhs_reg = b.materialize(T, lhs_in);
            const rhs_reg = b.materialize(T, rhs_in);
            return .{ .b = b, .raw = asmjit.compare(cmp, lhs_reg, rhs_reg) };
        },
        .scalar_fp => {
            const lhs_reg = b.materialize(T, lhs_in);
            const rhs_reg = b.materialize(T, rhs_in);
            const mask_vec = b.allocReg(T);
            const ujit_op: asmjit.ops.UniOpVVV = switch (op) {
                .eq => if (T == f32) .cmp_eq_f32_s else .cmp_eq_f64_s,
                .ne => if (T == f32) .cmp_ne_f32_s else .cmp_ne_f64_s,
                .lt => if (T == f32) .cmp_lt_f32_s else .cmp_lt_f64_s,
                .le => if (T == f32) .cmp_le_f32_s else .cmp_le_f64_s,
                .gt => if (T == f32) .cmp_gt_f32_s else .cmp_gt_f64_s,
                .ge => if (T == f32) .cmp_ge_f32_s else .cmp_ge_f64_s,
            };
            b.emit(b.compiler.vecBinary(ujit_op, mask_vec, lhs_reg, rhs_reg));
            const flag = b.emitVal(asmjit.Gp, b.compiler.newGp(if (T == f32) u32 else u64));
            const extract_op: asmjit.ops.UniOpVR = if (T == f32) .extract_u32 else .extract_u64;
            b.emit(b.compiler.vecScalar(extract_op, flag, mask_vec, 0));
            return .{ .b = b, .raw = asmjit.compare(.ne, flag, 0) };
        },
        .simd_fp => {
            const vinfo = @typeInfo(T).vector;
            const child = vinfo.child;
            const lhs_reg = b.materialize(T, lhs_in);
            const rhs_reg = b.materialize(T, rhs_in);
            const dst = b.allocReg(T);
            const ujit_op: asmjit.ops.UniOpVVV = switch (op) {
                .eq => if (child == f32) .cmp_eq_f32 else .cmp_eq_f64,
                .ne => if (child == f32) .cmp_ne_f32 else .cmp_ne_f64,
                .lt => if (child == f32) .cmp_lt_f32 else .cmp_lt_f64,
                .le => if (child == f32) .cmp_le_f32 else .cmp_le_f64,
                .gt => if (child == f32) .cmp_gt_f32 else .cmp_gt_f64,
                .ge => if (child == f32) .cmp_ge_f32 else .cmp_ge_f64,
            };
            b.emit(b.compiler.vecBinary(ujit_op, dst, lhs_reg, rhs_reg));
            return .{ .b = b, .reg = dst };
        },
        .simd_int => {
            const vinfo = @typeInfo(T).vector;
            const child = vinfo.child;
            const info = @typeInfo(child).int;
            const is_signed = info.signedness == .signed;
            const lhs_reg = b.materialize(T, lhs_in);
            const rhs_reg = b.materialize(T, rhs_in);
            const dst = b.allocReg(T);
            if (comptime op == .ne) {
                const eq_op: asmjit.ops.UniOpVVV = switch (info.bits) {
                    8 => .cmp_eq_u8,
                    16 => .cmp_eq_u16,
                    32 => .cmp_eq_u32,
                    64 => .cmp_eq_u64,
                    else => unreachable,
                };
                b.emit(b.compiler.vecBinary(eq_op, dst, lhs_reg, rhs_reg));
                b.emit(b.compiler.vecUnary(if (info.bits == 64) .not_u64 else .not_u32, dst, dst));
                return .{ .b = b, .reg = dst };
            }
            const ujit_op: asmjit.ops.UniOpVVV = switch (op) {
                .eq => switch (info.bits) {
                    8 => .cmp_eq_u8,
                    16 => .cmp_eq_u16,
                    32 => .cmp_eq_u32,
                    64 => .cmp_eq_u64,
                    else => unreachable,
                },
                .lt => switch (info.bits) {
                    8 => if (is_signed) .cmp_lt_i8 else .cmp_lt_u8,
                    16 => if (is_signed) .cmp_lt_i16 else .cmp_lt_u16,
                    32 => if (is_signed) .cmp_lt_i32 else .cmp_lt_u32,
                    64 => if (is_signed) .cmp_lt_i64 else .cmp_lt_u64,
                    else => unreachable,
                },
                .le => switch (info.bits) {
                    8 => if (is_signed) .cmp_le_i8 else .cmp_le_u8,
                    16 => if (is_signed) .cmp_le_i16 else .cmp_le_u16,
                    32 => if (is_signed) .cmp_le_i32 else .cmp_le_u32,
                    64 => if (is_signed) .cmp_le_i64 else .cmp_le_u64,
                    else => unreachable,
                },
                .gt => switch (info.bits) {
                    8 => if (is_signed) .cmp_gt_i8 else .cmp_gt_u8,
                    16 => if (is_signed) .cmp_gt_i16 else .cmp_gt_u16,
                    32 => if (is_signed) .cmp_gt_i32 else .cmp_gt_u32,
                    64 => if (is_signed) .cmp_gt_i64 else .cmp_gt_u64,
                    else => unreachable,
                },
                .ge => switch (info.bits) {
                    8 => if (is_signed) .cmp_ge_i8 else .cmp_ge_u8,
                    16 => if (is_signed) .cmp_ge_i16 else .cmp_ge_u16,
                    32 => if (is_signed) .cmp_ge_i32 else .cmp_ge_u32,
                    64 => if (is_signed) .cmp_ge_i64 else .cmp_ge_u64,
                    else => unreachable,
                },
                .ne => unreachable,
            };
            b.emit(b.compiler.vecBinary(ujit_op, dst, lhs_reg, rhs_reg));
            return .{ .b = b, .reg = dst };
        },
    }
}

fn emitCastOp(comptime From: type, comptime To: type, b: *Builder, src: Builder.Operand(From)) Val(To) {
    if (From == To) {
        return switch (src) {
            .reg => |r| .{ .b = b, .storage = .{ .reg = r } },
            .imm => |c| .{ .b = b, .storage = .{ .imm = c } },
        };
    }

    const from_kind = comptime classify(From);
    const to_kind = comptime classify(To);

    if (from_kind == .gp_int and to_kind == .gp_int) {
        const from_info = @typeInfo(From).int;
        const to_info = @typeInfo(To).int;

        if (src == .imm) {
            const wide: i128 = src.imm;
            const truncated: To = if (to_info.signedness == .signed)
                @truncate(wide)
            else
                @truncate(@as(u128, @bitCast(wide)));
            return .{ .b = b, .storage = .{ .imm = truncated } };
        }

        const src_reg = src.reg;
        const dst = b.allocReg(To);

        if (from_info.bits <= 32 and to_info.bits == 64) {
            const tmp = b.emitVal(asmjit.Vec, b.compiler.newVec(.b128));
            b.emit(b.compiler.vecScalar(.mov_u32, tmp, src_reg, 0));
            b.emit(b.compiler.vecScalar(.extract_u64, dst, tmp, 0));
            if (from_info.signedness == .signed) {
                const shift: u32 = 64 - from_info.bits;
                b.emit(b.compiler.binary(.sll, dst, dst, shift));
                b.emit(b.compiler.binary(.sra, dst, dst, shift));
            } else if (from_info.bits < 32) {
                const mask: u64 = (@as(u64, 1) << from_info.bits) - 1;
                b.emit(b.compiler.binary(.@"and", dst, dst, mask));
            }
        } else if (from_info.bits == 64 and to_info.bits <= 32) {
            const tmp = b.emitVal(asmjit.Vec, b.compiler.newVec(.b128));
            b.emit(b.compiler.vecScalar(.mov_u64, tmp, src_reg, 0));
            b.emit(b.compiler.vecScalar(.extract_u32, dst, tmp, 0));
            b.normalizeNarrow(To, dst);
        } else {
            b.emit(b.compiler.mov(dst, src_reg));
            b.normalizeNarrow(To, dst);
        }
        return .{ .b = b, .storage = .{ .reg = dst } };
    }

    if (from_kind == .gp_int and to_kind == .scalar_fp) {
        const from_info = @typeInfo(From).int;
        if (from_info.signedness != .signed or (from_info.bits != 32 and from_info.bits != 64))
            @compileError("int->float cast requires i32 or i64 (widen narrow ints with .as(i32) first)");
        const src_reg = b.materialize(From, src);
        const dst = b.allocReg(To);
        const cvt: asmjit.ops.UniOpVR = if (To == f32) .cvt_int_to_f32 else .cvt_int_to_f64;
        b.emit(b.compiler.vecScalar(cvt, dst, src_reg, 0));
        return .{ .b = b, .storage = .{ .reg = dst } };
    }

    if (from_kind == .scalar_fp and to_kind == .gp_int) {
        const to_info = @typeInfo(To).int;
        if (to_info.signedness != .signed or (to_info.bits != 32 and to_info.bits != 64))
            @compileError("float->int cast requires i32 or i64");
        const src_reg = b.materialize(From, src);
        const dst = b.allocReg(To);
        const cvt: asmjit.ops.UniOpVR = if (From == f32) .cvt_trunc_f32_to_int else .cvt_trunc_f64_to_int;
        b.emit(b.compiler.vecScalar(cvt, dst, src_reg, 0));
        return .{ .b = b, .storage = .{ .reg = dst } };
    }

    if (from_kind == .scalar_fp and to_kind == .scalar_fp) {
        const src_reg = b.materialize(From, src);
        const dst = b.allocReg(To);
        const cvt: asmjit.ops.UniOpVV = if (From == f32) .cvt_f32_to_f64_s else .cvt_f64_to_f32_s;
        b.emit(b.compiler.vecUnary(cvt, dst, src_reg));
        return .{ .b = b, .storage = .{ .reg = dst } };
    }

    if (from_kind == .simd_int and to_kind == .simd_fp) {
        const fv = @typeInfo(From).vector;
        const tv = @typeInfo(To).vector;
        if (fv.len == tv.len and fv.child == i32 and tv.child == f32) {
            const src_reg = b.materialize(From, src);
            const dst = b.allocReg(To);
            b.emit(b.compiler.vecUnary(.cvt_i32_to_f32, dst, src_reg));
            return .{ .b = b, .storage = .{ .reg = dst } };
        }
    }

    if (from_kind == .simd_fp and to_kind == .simd_int) {
        const fv = @typeInfo(From).vector;
        const tv = @typeInfo(To).vector;
        if (fv.len == tv.len and fv.child == f32 and tv.child == i32) {
            const src_reg = b.materialize(From, src);
            const dst = b.allocReg(To);
            b.emit(b.compiler.vecUnary(.cvt_trunc_f32_to_i32, dst, src_reg));
            return .{ .b = b, .storage = .{ .reg = dst } };
        }
    }

    @compileError("unsupported Jet cast from " ++ @typeName(From) ++ " to " ++ @typeName(To));
}

fn emitBitCastOp(comptime From: type, comptime To: type, b: *Builder, src: Builder.Operand(From)) Val(To) {
    if (comptime @sizeOf(From) != @sizeOf(To))
        @compileError("bitCast requires equal-sized types");

    if (src == .imm)
        return .{ .b = b, .storage = .{ .imm = @bitCast(src.imm) } };

    if (comptime RegFor(From) == RegFor(To))
        return .{ .b = b, .storage = .{ .reg = src.reg } };

    const from_kind = comptime classify(From);
    const to_kind = comptime classify(To);

    if (comptime (from_kind == .gp_int and to_kind == .scalar_fp)) {
        const dst = b.allocReg(To);
        const op: asmjit.ops.UniOpVR = if (To == f32) .mov_u32 else .mov_u64;
        b.emit(b.compiler.vecScalar(op, dst, src.reg, 0));
        return .{ .b = b, .storage = .{ .reg = dst } };
    }

    if (comptime (from_kind == .scalar_fp and to_kind == .gp_int)) {
        const dst = b.allocReg(To);
        const op: asmjit.ops.UniOpVR = if (From == f32) .extract_u32 else .extract_u64;
        b.emit(b.compiler.vecScalar(op, dst, src.reg, 0));
        return .{ .b = b, .storage = .{ .reg = dst } };
    }

    @compileError("unsupported bitCast from " ++ @typeName(From) ++ " to " ++ @typeName(To));
}

fn emitRoundToIntOp(comptime From: type, comptime To: type, b: *Builder, src: Builder.Operand(From)) Val(To) {
    const from_kind = comptime classify(From);
    const to_kind = comptime classify(To);

    if (comptime (from_kind == .scalar_fp and to_kind == .gp_int)) {
        const to_info = @typeInfo(To).int;
        if (comptime (to_info.signedness != .signed or (to_info.bits != 32 and to_info.bits != 64)))
            @compileError("roundToInt requires i32 or i64");
        const src_reg = b.materialize(From, src);
        const dst = b.allocReg(To);
        const cvt: asmjit.ops.UniOpVR = if (From == f32) .cvt_round_f32_to_int else .cvt_round_f64_to_int;
        b.emit(b.compiler.vecScalar(cvt, dst, src_reg, 0));
        return .{ .b = b, .storage = .{ .reg = dst } };
    }

    if (comptime (from_kind == .simd_fp and to_kind == .simd_int)) {
        const fv = @typeInfo(From).vector;
        const tv = @typeInfo(To).vector;
        if (comptime (fv.len == tv.len and fv.child == f32 and tv.child == i32)) {
            const src_reg = b.materialize(From, src);
            const dst = b.allocReg(To);
            b.emit(b.compiler.vecUnary(.cvt_round_f32_to_i32, dst, src_reg));
            return .{ .b = b, .storage = .{ .reg = dst } };
        }
    }

    @compileError("unsupported roundToInt from " ++ @typeName(From) ++ " to " ++ @typeName(To));
}

fn emitSwizzleOp(comptime T: type, b: *Builder, src: Builder.Operand(T), comptime order: [4]u2) Val(T) {
    const info = @typeInfo(T);
    if (comptime (info != .vector or info.vector.len != 4 or @bitSizeOf(info.vector.child) != 32))
        @compileError("swizzle requires a 4-lane 32-bit vector");

    const src_reg = b.materialize(T, src);
    const dst = b.allocReg(T);
    const imm: u32 = (@as(u32, order[3]) << 24) |
        (@as(u32, order[2]) << 16) |
        (@as(u32, order[1]) << 8) |
        @as(u32, order[0]);
    const op: asmjit.ops.UniOpVVI = if (info.vector.child == f32) .swizzle_f32x4 else .swizzle_u32x4;
    b.emit(b.compiler.vecUnaryImm(op, dst, src_reg, imm));
    return .{ .b = b, .storage = .{ .reg = dst } };
}

fn emitExtractOp(comptime T: type, b: *Builder, src: Builder.Operand(T), comptime lane: u32) Val(@typeInfo(T).vector.child) {
    const info = @typeInfo(T);
    if (comptime (info != .vector or vecWidthFor(T) != .b128))
        @compileError("extract requires a 128-bit vector");
    if (comptime (lane >= info.vector.len))
        @compileError("extract lane index out of bounds");

    const Elem = info.vector.child;
    if (src == .imm)
        return .{ .b = b, .storage = .{ .imm = src.imm[lane] } };

    const src_reg = src.reg;
    const dst = b.allocReg(Elem);
    switch (comptime classify(Elem)) {
        .gp_int => {
            const op: asmjit.ops.UniOpVR = switch (@typeInfo(Elem).int.bits) {
                8 => .extract_u8,
                16 => .extract_u16,
                32 => .extract_u32,
                64 => .extract_u64,
                else => unreachable,
            };
            b.emit(b.compiler.vecScalar(op, dst, src_reg, lane));
            b.normalizeNarrow(Elem, dst);
        },
        .scalar_fp => {
            if (comptime lane == 0) {
                b.emit(b.compiler.vecUnary(.mov, dst, src_reg));
            } else if (comptime Elem == f32) {
                const tmp = b.allocReg(@Vector(4, f32));
                const imm: u32 = (lane << 24) | (lane << 16) | (lane << 8) | lane;
                b.emit(b.compiler.vecUnaryImm(.swizzle_f32x4, tmp, src_reg, imm));
                b.emit(b.compiler.vecUnary(.mov, dst, tmp));
            } else {
                const tmp = b.allocReg(@Vector(2, f64));
                const imm: u32 = (lane << 8) | lane;
                b.emit(b.compiler.vecUnaryImm(.swizzle_f64x2, tmp, src_reg, imm));
                b.emit(b.compiler.vecUnary(.mov, dst, tmp));
            }
        },
        else => unreachable,
    }
    return .{ .b = b, .storage = .{ .reg = dst } };
}

fn emitInsertInto(comptime T: type, b: *Builder, dst: asmjit.Vec, comptime lane: u32, scalar: Builder.Operand(@typeInfo(T).vector.child)) void {
    const info = @typeInfo(T);
    if (comptime (info != .vector or vecWidthFor(T) != .b128))
        @compileError("insert requires a 128-bit vector");
    if (comptime (lane >= info.vector.len))
        @compileError("insert lane index out of bounds");

    const Elem = info.vector.child;
    switch (comptime classify(Elem)) {
        .gp_int => {
            const scalar_reg = b.materialize(Elem, scalar);
            const op: asmjit.ops.UniOpVR = switch (@typeInfo(Elem).int.bits) {
                8 => .insert_u8,
                16 => .insert_u16,
                32 => .insert_u32,
                64 => .insert_u64,
                else => unreachable,
            };
            b.emit(b.compiler.vecScalar(op, dst, scalar_reg, lane));
        },
        .scalar_fp => {
            const scalar_vec = b.materialize(Elem, scalar);
            if (comptime Elem == f32) {
                const bits_gp = b.allocReg(u32);
                b.emit(b.compiler.vecScalar(.extract_u32, bits_gp, scalar_vec, 0));
                b.emit(b.compiler.vecScalar(.insert_u32, dst, bits_gp, lane));
            } else {
                const bits_gp = b.allocReg(u64);
                b.emit(b.compiler.vecScalar(.extract_u64, bits_gp, scalar_vec, 0));
                b.emit(b.compiler.vecScalar(.insert_u64, dst, bits_gp, lane));
            }
        },
        else => unreachable,
    }
}

fn emitInsertOp(comptime T: type, b: *Builder, src: Builder.Operand(T), comptime lane: u32, scalar: Builder.Operand(@typeInfo(T).vector.child)) Val(T) {
    const info = @typeInfo(T);
    if (comptime (info != .vector or vecWidthFor(T) != .b128))
        @compileError("insert requires a 128-bit vector");
    if (comptime (lane >= info.vector.len))
        @compileError("insert lane index out of bounds");

    const dst = b.allocReg(T);
    b.copyInto(T, dst, src);
    emitInsertInto(T, b, dst, lane, scalar);
    return .{ .b = b, .storage = .{ .reg = dst } };
}
