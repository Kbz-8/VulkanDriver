const std = @import("std");
const asmjit = @import("asmjit");
const control = @import("control.zig");
const pointer = @import("pointer.zig");
const value = @import("value.zig");

pub const Error = asmjit.Error || error{
    ScopeStackOverflow,
    UnclosedScope,
    MismatchedScope,
    NoEnclosingLoop,
    InvalidAlignment,
};

const Self = @This();

pub const max_scopes = 64;
pub const max_const_cache = 32;

pub const ScopeKind = enum {
    if_then,
    if_else,
    loop,
};

const Scope = struct {
    id: u32,
    kind: ScopeKind,
    break_label: ?asmjit.Label = null,
    continue_label: ?asmjit.Label = null,
};

const ConstEntry = struct {
    bytes: [64]u8 = @splat(0),
    len: u8 = 0,
    mem: asmjit.Mem = undefined,
};

compiler: asmjit.Compiler,
vector_width: asmjit.VecWidth,
err: ?Error = null,

scopes: [max_scopes]Scope = undefined,
scope_len: u8 = 0,
next_scope_id: u32 = 1,

const_cache: [max_const_cache]ConstEntry = undefined,
const_cache_len: u8 = 0,

pub fn init(options: asmjit.Compiler.Options) asmjit.Error!Self {
    return .{
        .compiler = try asmjit.Compiler.init(options),
        .vector_width = options.vector_width,
    };
}

pub fn deinit(self: *Self) void {
    self.compiler.deinit();
    self.* = undefined;
}

pub inline fn ok(self: *const Self) bool {
    return self.err == null;
}

pub fn lastError(self: *const Self) ?Error {
    return self.err;
}

pub fn disasm(self: *Self) []const u8 {
    return self.compiler.log();
}

pub fn codeSize(self: *Self) usize {
    return self.compiler.codeSize();
}

pub fn raw(self: *Self) *asmjit.Compiler {
    return &self.compiler;
}

pub fn recordError(self: *Self, err: Error) void {
    if (self.err == null)
        self.err = err;
}

pub fn emit(self: *Self, res: asmjit.Error!void) void {
    if (self.err != null)
        return;
    res catch |e| self.recordError(e);
}

pub fn emitVal(self: *Self, comptime T: type, res: asmjit.Error!T) T {
    if (self.err != null)
        return std.mem.zeroes(T);
    return res catch |e| {
        self.recordError(e);
        return std.mem.zeroes(T);
    };
}

pub fn val(self: *Self, comptime T: type, input: anytype) value.Val(T) {
    return self.coerce(T, input);
}

pub fn local(self: *Self, comptime T: type, initial: anytype) value.Var(T) {
    const reg = self.allocReg(T);
    const v = self.readOperand(T, initial);
    self.copyInto(T, reg, v);
    return .{ .b = self, .reg = reg };
}

pub fn undef(self: *Self, comptime T: type) value.Var(T) {
    return .{ .b = self, .reg = self.allocReg(T) };
}

pub fn splat(self: *Self, comptime VecT: type, scalar: anytype) value.Val(VecT) {
    const info = @typeInfo(VecT);
    if (info != .vector)
        @compileError("splat expects a @Vector type");
    const Elem = info.vector.child;
    const op = self.readOperand(Elem, scalar);
    switch (op) {
        .imm => |c| return .{ .b = self, .storage = .{ .imm = @splat(c) } },
        .reg => |r| {
            const dst = self.allocReg(VecT);
            switch (comptime value.classify(Elem)) {
                .scalar_fp => {
                    const bcast: asmjit.ops.UniOpVV = if (Elem == f32) .broadcast_f32 else .broadcast_f64;
                    self.emit(self.compiler.vecUnary(bcast, dst, r));
                },
                .gp_int => {
                    const bits = @typeInfo(Elem).int.bits;
                    const mov_op: asmjit.ops.UniOpVR = if (bits == 64) .mov_u64 else .mov_u32;
                    const bcast: asmjit.ops.UniOpVV = switch (bits) {
                        8 => .broadcast_u8,
                        16 => .broadcast_u16,
                        32 => .broadcast_u32,
                        64 => .broadcast_u64,
                        else => unreachable,
                    };
                    self.emit(self.compiler.vecScalar(mov_op, dst, r, 0));
                    self.emit(self.compiler.vecUnary(bcast, dst, dst));
                },
                else => @compileError("unsupported vector element type for splat"),
            }
            return .{ .b = self, .storage = .{ .reg = dst } };
        },
    }
}

pub fn stack(self: *Self, comptime T: type) pointer.StackSlot(T) {
    const size: u32 = @intCast(@sizeOf(T));
    const alignment: u32 = @intCast(@alignOf(T));
    const m = self.emitVal(asmjit.Mem, self.compiler.newStack(size, alignment));
    return .{ .b = self, .mem = m };
}

pub fn constPtr(self: *Self, comptime T: type, address: anytype) pointer.Ptr(T) {
    const reg = self.emitVal(asmjit.Gp, self.compiler.newGp(*T));
    self.emit(self.compiler.mov(reg, address));
    return .{ .b = self, .base = reg, .disp = 0 };
}

pub fn ifCond(self: *Self, cond: value.Cond) control.If {
    const else_label = self.newLabel();
    const end_label = self.newLabel();
    const scope_id = self.pushScope(.if_then, null, null);
    self.emit(self.compiler.jumpIf(else_label, cond.invert().raw));
    return .{
        .b = self,
        .scope_id = scope_id,
        .else_label = else_label,
        .end_label = end_label,
    };
}

pub fn doLoop(self: *Self) control.DoLoop {
    const head = self.newLabel();
    const cont = self.newLabel();
    const exit = self.newLabel();
    const scope_id = self.pushScope(.loop, exit, cont);
    self.bind(head);
    return .{
        .b = self,
        .scope_id = scope_id,
        .head = head,
        .cont = cont,
        .exit = exit,
    };
}

pub fn whileLoop(self: *Self) control.WhileLoop {
    const head = self.newLabel();
    const exit = self.newLabel();
    const scope_id = self.pushScope(.loop, exit, head);
    self.bind(head);
    return .{
        .b = self,
        .scope_id = scope_id,
        .head = head,
        .exit = exit,
    };
}

pub fn forRange(self: *Self, comptime T: type, start: anytype, end: anytype, step: anytype) control.ForLoop(T) {
    if (comptime value.classify(T) != .gp_int)
        @compileError("forRange requires an integer type");
    const iv = self.local(T, start);
    const limit = self.coerce(T, end);
    const stride = self.coerce(T, step);
    const head = self.newLabel();
    const cont = self.newLabel();
    const exit = self.newLabel();
    const scope_id = self.pushScope(.loop, exit, cont);
    self.bind(head);
    const cond = iv.lt(limit);
    self.emit(self.compiler.jumpIf(exit, cond.invert().raw));
    return .{
        .b = self,
        .scope_id = scope_id,
        .iv = iv,
        .stride = stride,
        .head = head,
        .cont = cont,
        .exit = exit,
    };
}

pub fn breakLoop(self: *Self) void {
    var i: usize = self.scope_len;
    while (i > 0) {
        i -= 1;
        if (self.scopes[i].kind == .loop) {
            self.jump(self.scopes[i].break_label.?);
            return;
        }
    }
    self.recordError(error.NoEnclosingLoop);
}

pub fn continueLoop(self: *Self) void {
    var i: usize = self.scope_len;
    while (i > 0) {
        i -= 1;
        if (self.scopes[i].kind == .loop) {
            self.jump(self.scopes[i].continue_label.?);
            return;
        }
    }
    self.recordError(error.NoEnclosingLoop);
}

pub fn select(self: *Self, comptime T: type, cond: anytype, true_val: anytype, false_val: anytype) value.Val(T) {
    const CondT = @TypeOf(cond);
    switch (comptime value.classify(T)) {
        .gp_int, .gp_ptr => {
            if (CondT != value.Cond)
                @compileError("GP select expects a Cond");
            const dst = self.allocReg(T);
            const a = self.materialize(T, self.readOperand(T, true_val));
            const b_reg = self.materialize(T, self.readOperand(T, false_val));
            self.emit(self.compiler.select(dst, a, b_reg, cond.raw));
            return .{ .b = self, .storage = .{ .reg = dst } };
        },
        .simd_int, .simd_fp => {
            const vinfo = @typeInfo(T).vector;
            const elem_bits = @bitSizeOf(vinfo.child);
            if (CondT != value.Mask(vinfo.len, elem_bits))
                @compileError("vector select expects a matching Mask");
            const dst = self.allocReg(T);
            const a = self.materialize(T, self.readOperand(T, true_val));
            const b_reg = self.materialize(T, self.readOperand(T, false_val));
            // blend_v_u8: dst = (mask & 0x80) ? src2 : src1 (x86 vpblendvb / AArch64 bsl convention)
            self.emit(self.compiler.vecTernary(.blend_v_u8, dst, b_reg, a, cond.reg));
            return .{ .b = self, .storage = .{ .reg = dst } };
        },
        .scalar_fp => {
            if (CondT != value.Cond)
                @compileError("scalar float select expects a Cond");
            const res = self.local(T, false_val);
            var branch = self.ifCond(cond);
            res.set(true_val);
            branch.end();
            return res.snapshot();
        },
    }
}

pub fn CallResult(comptime Fn: type) type {
    const info = @typeInfo(Fn).@"fn";
    const Ret = info.return_type.?;
    if (Ret == void)
        return void;
    return switch (@typeInfo(Ret)) {
        .pointer => |p| pointer.Ptr(p.child),
        else => value.Val(Ret),
    };
}

pub fn call(self: *Self, comptime Fn: type, target: anytype, args: anytype) CallResult(Fn) {
    const fn_info = @typeInfo(Fn).@"fn";
    const params = fn_info.param_types;
    if (args.len != params.len)
        @compileError("call argument count does not match function signature");

    const CallArgTuple = comptime blk: {
        var types: [params.len]type = undefined;
        for (params, 0..) |p, i| {
            const P = p.?;
            types[i] = switch (@typeInfo(P)) {
                .pointer, .int => asmjit.Gp,
                .float => asmjit.Vec,
                else => @compileError("unsupported C ABI argument type"),
            };
        }
        break :blk @Tuple(&types);
    };

    var call_args: CallArgTuple = undefined;
    inline for (params, 0..) |p, i| {
        const P = p.?;
        const arg = args[i];
        call_args[i] = switch (@typeInfo(P)) {
            .pointer => |ptr_info| self.lowerPtrArg(ptr_info.child, arg),
            .int => self.materialize(P, self.readOperand(P, arg)),
            .float => self.materialize(P, self.readOperand(P, arg)),
            else => unreachable,
        };
    }

    const TargetT = @TypeOf(target);
    const Ret = fn_info.return_type.?;

    const lowered_target = if (TargetT == *const Fn) blk: {
        const fn_reg = self.emitVal(asmjit.Gp, self.compiler.newGp(*const Fn));
        self.emit(self.compiler.mov(fn_reg, target));
        break :blk fn_reg;
    } else if (TargetT == value.Val(*const Fn))
        self.materialize(*const Fn, self.readOperand(*const Fn, target))
    else if (TargetT == value.Var(*const Fn))
        target.reg
    else
        @compileError("call target must be *const Fn, Val(*const Fn), or Var(*const Fn)");

    if (Ret == void) {
        self.emit(self.compiler.call(Fn, lowered_target, call_args, {}));
        return;
    }

    return switch (comptime @typeInfo(Ret)) {
        .pointer => {
            const dst = self.emitVal(asmjit.Gp, self.compiler.newGp(Ret));
            self.emit(self.compiler.call(Fn, lowered_target, call_args, dst));
            return .{ .b = self, .base = dst, .disp = 0 };
        },
        else => {
            const dst = self.allocReg(Ret);
            self.emit(self.compiler.call(Fn, lowered_target, call_args, dst));
            return .{ .b = self, .storage = .{ .reg = dst } };
        },
    };
}

fn lowerPtrArg(self: *Self, comptime Child: type, arg: anytype) asmjit.Gp {
    const A = @TypeOf(arg);
    if (A == pointer.Ptr(Child)) {
        return arg.address();
    } else if (A == pointer.PtrVar(Child)) {
        return arg.reg;
    } else if (@typeInfo(A) == .pointer) {
        const reg = self.emitVal(asmjit.Gp, self.compiler.newGp(*Child));
        self.emit(self.compiler.mov(reg, arg));
        return reg;
    } else {
        @compileError("expected Ptr(" ++ @typeName(Child) ++ "), PtrVar, or host pointer");
    }
}

pub fn pushScope(self: *Self, kind: ScopeKind, break_label: ?asmjit.Label, continue_label: ?asmjit.Label) u32 {
    if (self.err != null)
        return 0;
    if (self.scope_len >= max_scopes) {
        self.recordError(error.ScopeStackOverflow);
        return 0;
    }
    const id = self.next_scope_id;
    self.next_scope_id +%= 1;
    self.scopes[self.scope_len] = .{
        .id = id,
        .kind = kind,
        .break_label = break_label,
        .continue_label = continue_label,
    };
    self.scope_len += 1;
    return id;
}

pub fn transitionIfToElse(self: *Self, id: u32) void {
    if (self.err != null)
        return;
    if (self.scope_len == 0) {
        self.recordError(error.MismatchedScope);
        return;
    }
    const top = &self.scopes[self.scope_len - 1];
    if (top.id != id or top.kind != .if_then) {
        self.recordError(error.MismatchedScope);
        return;
    }
    top.kind = .if_else;
}

pub fn popScope(self: *Self, id: u32) void {
    if (self.err != null)
        return;
    if (self.scope_len == 0 or self.scopes[self.scope_len - 1].id != id) {
        self.recordError(error.MismatchedScope);
        return;
    }
    self.scope_len -= 1;
}

pub fn verifyScopesClosed(self: *Self) Error!void {
    if (self.err) |e|
        return e;
    if (self.scope_len != 0) {
        self.recordError(error.UnclosedScope);
        return error.UnclosedScope;
    }
}

pub fn newLabel(self: *Self) asmjit.Label {
    return self.emitVal(asmjit.Label, self.compiler.newLabel());
}

pub fn bind(self: *Self, label: asmjit.Label) void {
    self.emit(self.compiler.bind(label));
}

pub fn jump(self: *Self, label: asmjit.Label) void {
    self.emit(self.compiler.jump(label));
}

pub fn jumpIf(self: *Self, label: asmjit.Label, cond: value.Cond) void {
    self.emit(self.compiler.jumpIf(label, cond.raw));
}

pub fn allocReg(self: *Self, comptime T: type) value.RegFor(T) {
    return switch (comptime value.classify(T)) {
        .gp_int, .gp_ptr => self.emitVal(asmjit.Gp, self.compiler.newGp(T)),
        .scalar_fp => self.emitVal(asmjit.Vec, self.compiler.newScalar(T)),
        .simd_int, .simd_fp => self.emitVal(asmjit.Vec, self.compiler.newVec(comptime value.vecWidthFor(T))),
    };
}

pub fn Operand(comptime T: type) type {
    return union(enum) {
        reg: value.RegFor(T),
        imm: T,
    };
}

pub fn readOperand(self: *Self, comptime T: type, input: anytype) Operand(T) {
    _ = self;
    const I = @TypeOf(input);
    if (I == value.Val(T)) {
        return switch (input.storage) {
            .reg => |r| .{ .reg = r },
            .imm => |c| .{ .imm = c },
        };
    }
    if (I == value.Var(T)) {
        return .{ .reg = input.reg };
    }
    if (I == Operand(T)) {
        return input;
    }
    return .{ .imm = coerceHostConst(T, input) };
}

fn coerceHostConst(comptime T: type, input: anytype) T {
    const I = @TypeOf(input);
    if (I == T)
        return input;
    if (I == comptime_int or I == comptime_float)
        return @as(T, input);
    return switch (@typeInfo(T)) {
        .int => @intCast(input),
        .float => @floatCast(input),
        .vector => |v| switch (@typeInfo(I)) {
            .array => @as(T, input),
            .int, .float, .comptime_int, .comptime_float => @splat(coerceHostConst(v.child, input)),
            else => @compileError("cannot coerce " ++ @typeName(I) ++ " to " ++ @typeName(T)),
        },
        else => @compileError("cannot coerce " ++ @typeName(I) ++ " to " ++ @typeName(T)),
    };
}

pub fn coerce(self: *Self, comptime T: type, input: anytype) value.Val(T) {
    const I = @TypeOf(input);
    if (I == value.Val(T))
        return input;
    if (I == value.Var(T))
        return input.snapshot();
    return .{ .b = self, .storage = .{ .imm = coerceHostConst(T, input) } };
}

pub fn copyInto(self: *Self, comptime T: type, dst: value.RegFor(T), src: Operand(T)) void {
    switch (comptime value.classify(T)) {
        .gp_int => switch (src) {
            .reg => |r| self.emit(self.compiler.mov(dst, r)),
            .imm => |c| self.emit(self.compiler.mov(dst, widenGpImm(T, c))),
        },
        .gp_ptr => switch (src) {
            .reg => |r| self.emit(self.compiler.mov(dst, r)),
            .imm => |c| self.emit(self.compiler.mov(dst, c)),
        },
        .scalar_fp => switch (src) {
            .reg => |r| self.emit(self.compiler.vecUnary(.mov, dst, r)),
            .imm => |c| {
                const mem = self.internConst(std.mem.asBytes(&c));
                const load_op: asmjit.ops.UniOpVM = if (T == f32) .load32_f32 else .load64_f64;
                self.emit(self.compiler.vecLoad(load_op, dst, mem, @alignOf(T), 0));
            },
        },
        .simd_int, .simd_fp => switch (src) {
            .reg => |r| self.emit(self.compiler.vecUnary(.mov, dst, r)),
            .imm => |c| {
                const bytes: [@sizeOf(T)]u8 = @bitCast(c);
                if (isAllZero(&bytes)) {
                    self.emit(self.compiler.vecBinary(.xor_u32, dst, dst, dst));
                } else {
                    const mem = self.internConst(&bytes);
                    self.emit(self.compiler.vecLoad(comptime value.vecLoadOp(T), dst, mem, 1, 0));
                }
            },
        },
    }
}

pub fn materialize(self: *Self, comptime T: type, src: Operand(T)) value.RegFor(T) {
    return switch (src) {
        .reg => |r| r,
        .imm => {
            const dst = self.allocReg(T);
            self.copyInto(T, dst, src);
            return dst;
        },
    };
}

pub fn widenGpImm(comptime T: type, c: T) asmjit.Imm {
    const info = @typeInfo(T).int;
    if (info.bits < 32) {
        if (info.signedness == .signed) {
            return asmjit.imm(@as(i32, c));
        } else {
            return asmjit.imm(@as(u32, c));
        }
    }
    return asmjit.imm(c);
}

pub fn normalizeNarrow(self: *Self, comptime T: type, reg: asmjit.Gp) void {
    const info = @typeInfo(T).int;
    if (info.bits >= 32)
        return;
    if (info.signedness == .unsigned) {
        const mask: u32 = (@as(u32, 1) << info.bits) - 1;
        self.emit(self.compiler.binary(.@"and", reg, reg, mask));
    } else {
        const shift: u32 = 32 - info.bits;
        self.emit(self.compiler.binary(.sll, reg, reg, shift));
        self.emit(self.compiler.binary(.sra, reg, reg, shift));
    }
}

pub fn internConst(self: *Self, bytes: []const u8) asmjit.Mem {
    if (bytes.len <= 64) {
        for (self.const_cache[0..self.const_cache_len]) |entry| {
            if (entry.len == bytes.len and std.mem.eql(u8, entry.bytes[0..entry.len], bytes)) {
                return entry.mem;
            }
        }
    }
    const mem = self.emitVal(asmjit.Mem, self.compiler.constant(bytes));
    if (self.err == null and bytes.len <= 64 and self.const_cache_len < max_const_cache) {
        var entry: ConstEntry = .{
            .len = @intCast(bytes.len),
            .mem = mem,
        };
        @memcpy(entry.bytes[0..bytes.len], bytes);
        self.const_cache[self.const_cache_len] = entry;
        self.const_cache_len += 1;
    }
    return mem;
}

fn isAllZero(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0)
            return false;
    }
    return true;
}

pub fn addGpOffset(self: *Self, base: asmjit.Gp, byte_offset: i64) asmjit.Gp {
    const dst = self.emitVal(asmjit.Gp, self.compiler.newGp(usize));
    if (byte_offset >= 0 and byte_offset <= std.math.maxInt(i32)) {
        self.emit(self.compiler.binary(.add, dst, base, @as(i32, @intCast(byte_offset))));
    } else if (byte_offset < 0 and byte_offset >= -@as(i64, std.math.maxInt(i32))) {
        self.emit(self.compiler.binary(.sub, dst, base, @as(i32, @intCast(-byte_offset))));
    } else {
        const off_reg = self.emitVal(asmjit.Gp, self.compiler.newGp(i64));
        self.emit(self.compiler.mov(off_reg, byte_offset));
        self.emit(self.compiler.binary(.add, dst, base, off_reg));
    }
    return dst;
}
