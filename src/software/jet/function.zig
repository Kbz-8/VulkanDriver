const asmjit = @import("asmjit");
const Builder = @import("Builder.zig");
const value = @import("value.zig");
const pointer = @import("pointer.zig");

pub fn ArgType(comptime Param: type) type {
    return switch (@typeInfo(Param)) {
        .pointer => |p| pointer.Ptr(p.child),
        .int, .float => value.Val(Param),
        else => @compileError("unsupported C ABI parameter type: " ++ @typeName(Param)),
    };
}

pub fn ArgRegType(comptime Param: type) type {
    return switch (@typeInfo(Param)) {
        .pointer, .int => asmjit.Gp,
        .float => asmjit.Vec,
        else => @compileError("unsupported C ABI parameter type: " ++ @typeName(Param)),
    };
}

pub fn ArgsTuple(comptime Fn: type) type {
    const info = @typeInfo(Fn).@"fn";
    var types: [info.param_types.len]type = undefined;
    for (info.param_types, 0..) |p, i| {
        types[i] = ArgType(p.?);
    }
    return @Tuple(&types);
}

fn ArgRegsTuple(comptime Fn: type) type {
    const info = @typeInfo(Fn).@"fn";
    var types: [info.param_types.len]type = undefined;
    for (info.param_types, 0..) |p, i| {
        types[i] = ArgRegType(p.?);
    }
    return @Tuple(&types);
}

/// Type safe wrapper around Builder for compiling a single C ABI function Fn
pub fn Function(comptime Fn: type) type {
    const fn_info = @typeInfo(Fn).@"fn";
    const Ret = fn_info.return_type.?;

    return struct {
        const Self = @This();

        b: Builder,
        arg_regs: ArgRegsTuple(Fn),

        pub fn init(options: asmjit.Compiler.Options) asmjit.Error!Self {
            var b = try Builder.init(options);
            errdefer b.deinit();

            try b.compiler.beginFunction(Fn);

            var regs: ArgRegsTuple(Fn) = undefined;
            inline for (fn_info.param_types, 0..) |p, i| {
                const P = p.?;
                const reg = switch (@typeInfo(P)) {
                    .pointer, .int => try b.compiler.newGp(P),
                    .float => try b.compiler.newScalar(P),
                    else => unreachable,
                };
                try b.compiler.setArg(i, reg);
                regs[i] = reg;
            }

            return .{
                .b = b,
                .arg_regs = regs,
            };
        }

        pub fn deinit(self: *Self) void {
            self.b.deinit();
        }

        pub fn args(self: *Self) ArgsTuple(Fn) {
            var out: ArgsTuple(Fn) = undefined;
            inline for (fn_info.param_types, 0..) |p, i| {
                out[i] = self.wrapArg(p.?, self.arg_regs[i]);
            }
            return out;
        }

        pub fn arg(self: *Self, comptime index: usize) ArgType(fn_info.param_types[index].?) {
            return self.wrapArg(fn_info.param_types[index].?, self.arg_regs[index]);
        }

        fn wrapArg(self: *Self, comptime P: type, reg: ArgRegType(P)) ArgType(P) {
            return switch (@typeInfo(P)) {
                .pointer => .{ .b = &self.b, .base = reg, .disp = 0 },
                .int, .float => .{ .b = &self.b, .storage = .{ .reg = reg } },
                else => unreachable,
            };
        }

        pub fn ret(self: *Self, val_in: anytype) void {
            if (comptime Ret == void) {
                if (@TypeOf(val_in) != void)
                    @compileError("void function ret() expects {}");
                self.b.emit(self.b.compiler.ret({}));
                return;
            }

            switch (comptime @typeInfo(Ret)) {
                .pointer => |ptr_info| {
                    const V = @TypeOf(val_in);
                    const reg = if (V == pointer.Ptr(ptr_info.child))
                        val_in.address()
                    else if (V == pointer.PtrVar(ptr_info.child))
                        val_in.reg
                    else
                        @compileError("pointer return expects Ptr or PtrVar of matching child type");

                    self.b.emit(self.b.compiler.ret(reg));
                },
                .int, .float => {
                    const reg = self.b.materialize(Ret, self.b.readOperand(Ret, val_in));
                    self.b.emit(self.b.compiler.ret(reg));
                },
                else => @compileError("unsupported C ABI return type: " ++ @typeName(Ret)),
            }
        }

        pub fn compile(self: *Self, runtime: *asmjit.Runtime) Builder.Error!*const Fn {
            try self.b.verifyScopesClosed();
            try self.b.compiler.endFunction();
            try self.b.compiler.finalize();
            return try runtime.add(Fn, &self.b.compiler);
        }

        pub fn disasm(self: *Self) []const u8 {
            return self.b.disasm();
        }
    };
}
