const Builder = @import("Builder.zig");

pub fn Val(comptime T: type) type {
    return struct {
        b: *Builder,
        storage: Storage,

        pub const Storage = union(enum) {
            imm: T,
        };
    };
}
