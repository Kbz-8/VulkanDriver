const asmjit = @import("asmjit");
const Builder = @import("Builder.zig");
const value = @import("value.zig");

pub const If = struct {
    b: *Builder,
    scope_id: u32,
    else_label: asmjit.Label,
    end_label: asmjit.Label,
    has_else: bool = false,

    pub fn elseBranch(self: *If) void {
        self.b.transitionIfToElse(self.scope_id);
        self.b.jump(self.end_label);
        self.b.bind(self.else_label);
        self.has_else = true;
    }

    pub fn end(self: *If) void {
        self.b.popScope(self.scope_id);
        self.b.bind(if (self.has_else) self.end_label else self.else_label);
    }
};

pub const DoLoop = struct {
    b: *Builder,
    scope_id: u32,
    head: asmjit.Label,
    cont: asmjit.Label,
    exit: asmjit.Label,

    pub fn continue_(self: DoLoop) void {
        self.b.jump(self.cont);
    }

    pub fn break_(self: DoLoop) void {
        self.b.jump(self.exit);
    }

    pub fn endWhile(self: *DoLoop, cond: value.Cond) void {
        self.b.popScope(self.scope_id);
        self.b.bind(self.cont);
        self.b.jumpIf(self.head, cond);
        self.b.bind(self.exit);
    }

    pub fn endUntil(self: *DoLoop, cond: value.Cond) void {
        self.endWhile(cond.invert());
    }

    pub fn endWhileDec(self: *DoLoop, counter: anytype) void {
        const CounterT = @TypeOf(counter);
        if (@typeInfo(CounterT) != .@"struct" or !@hasDecl(CounterT, "ValueType"))
            @compileError("endWhileDec expects a Var(Int)");
        if (comptime value.classify(CounterT.ValueType) != .gp_int)
            @compileError("endWhileDec requires an integer Var");

        self.b.popScope(self.scope_id);
        self.b.bind(self.cont);
        const cond: asmjit.Condition = .{
            .op = .assign_sub,
            .comparison = .ne,
            .a = counter.reg.raw,
            .b = asmjit.imm(@as(u32, 1)).raw,
        };
        self.b.emit(self.b.compiler.jumpIf(self.head, cond));
        self.b.bind(self.exit);
    }
};

pub const WhileLoop = struct {
    b: *Builder,
    scope_id: u32,
    head: asmjit.Label,
    exit: asmjit.Label,

    pub fn cond(self: WhileLoop, condition: value.Cond) void {
        self.b.jumpIf(self.exit, condition.invert());
    }

    pub fn continue_(self: WhileLoop) void {
        self.b.jump(self.head);
    }

    pub fn break_(self: WhileLoop) void {
        self.b.jump(self.exit);
    }

    pub fn end(self: *WhileLoop) void {
        self.b.popScope(self.scope_id);
        self.b.jump(self.head);
        self.b.bind(self.exit);
    }
};

pub fn ForLoop(comptime T: type) type {
    return struct {
        const Self = @This();

        b: *Builder,
        scope_id: u32,
        iv: value.Var(T),
        stride: value.Val(T),
        head: asmjit.Label,
        cont: asmjit.Label,
        exit: asmjit.Label,

        pub fn continue_(self: Self) void {
            self.b.jump(self.cont);
        }

        pub fn break_(self: Self) void {
            self.b.jump(self.exit);
        }

        pub fn end(self: *Self) void {
            self.b.popScope(self.scope_id);
            self.b.bind(self.cont);
            self.iv.addAssign(self.stride);
            self.b.jump(self.head);
            self.b.bind(self.exit);
        }
    };
}
