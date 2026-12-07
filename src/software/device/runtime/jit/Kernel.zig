const asmjit = @import("asmjit");
const Program = @import("../Program.zig");
const Entry = @import("jit.zig").Entry;
const Lowerer = @import("Lowerer.zig");

const Self = @This();

runtime: asmjit.Runtime,
entry: Entry,

pub const CompileError = Lowerer.Error;

pub fn compile(program: *const Program) CompileError!Self {
    var compiler = try asmjit.Compiler.init(.{});
    defer compiler.deinit();

    try compiler.beginFunction(Entry.Function);
    try Lowerer.lower(&compiler, program);
    try compiler.endFunction();
    try compiler.finalize();

    var runtime = try asmjit.Runtime.init();
    errdefer runtime.deinit();

    const function = try runtime.add(Entry.Function, &compiler);
    return .{
        .runtime = runtime,
        .entry = .{
            .function = function,
            .steps = program.code.len,
            .register_count = program.register_count,
        },
    };
}

pub fn deinit(self: *Self) void {
    self.runtime.deinit();
}
