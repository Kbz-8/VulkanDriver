const std = @import("std");

const jet = @import("../jet/jet.zig");

pub fn RoutineCache(comptime Key: type, comptime KernelFn: type, comptime capacity: usize) type {
    comptime {
        const info = @typeInfo(KernelFn);
        if (info != .@"fn")
            @compileError("RoutineCache KernelFn must be a function type");
        if (!std.meta.eql(info.@"fn".attrs.@"callconv", std.builtin.CallingConvention.c))
            @compileError("RoutineCache KernelFn must use callconv(.c)");
    }

    return struct {
        const Self = @This();

        /// Number of cache lookups between exponential half-life decays (hits >>= 1)
        pub const decay_interval: u64 = if (capacity == 0) 1 else @max(@as(u64, capacity) * 4, 16);

        const Routine = struct {
            func: *const KernelFn,
            refs: std.atomic.Value(u32),
        };

        /// Reference-counted handle keeping a compiled routine's executable memory alive
        /// even if the cache evicts the slot while this caller is still executing it
        pub const Handle = struct {
            cache: *Self,
            routine: *Routine,

            pub fn func(self: Handle) *const KernelFn {
                return self.routine.func;
            }

            pub fn release(self: Handle, io: std.Io) void {
                if (self.routine.refs.fetchSub(1, .acq_rel) == 1)
                    self.cache.destroyRoutine(io, self.routine);
            }
        };

        const Entry = union(enum) {
            compiled: *Routine,
            unsupported,
        };

        const Slot = struct {
            key: Key = undefined,
            entry: Entry = .unsupported,
            hits: u32 = 0,
            last_used: u64 = 0,
        };

        mutex: std.Io.Mutex = .init,
        runtime: jet.Runtime,
        index: std.AutoHashMapUnmanaged(Key, usize) = .empty,
        slots: [capacity]Slot = @splat(.{}),
        used: usize = 0,
        clock: u64 = 0,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator) jet.Error!Self {
            const runtime = try jet.Runtime.init();
            return .{
                .runtime = runtime,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.slots[0..self.used]) |slot| {
                switch (slot.entry) {
                    .compiled => |routine| {
                        std.debug.assert(routine.refs.load(.acquire) == 1);
                        self.allocator.destroy(routine);
                    },
                    .unsupported => {},
                }
            }
            self.index.deinit(self.allocator);
            self.runtime.deinit();
            self.* = undefined;
        }

        /// Looks up `key` and on miss calls compileFn which returns an optional kernel function (null means unsupported)
        pub fn getOrCompile(
            self: *Self,
            io: std.Io,
            key: Key,
            comptime compileFn: fn (Key, *jet.Runtime) ?*const KernelFn,
        ) ?Handle {
            if (comptime capacity == 0)
                return null;

            self.mutex.lock(io) catch return null;
            defer self.mutex.unlock(io);

            const now = self.advanceClock();

            if (self.index.get(key)) |slot_index| {
                const slot = &self.slots[slot_index];
                slot.hits = slot.hits +| 1;
                slot.last_used = now;
                return switch (slot.entry) {
                    .compiled => |routine| blk: {
                        _ = routine.refs.fetchAdd(1, .monotonic);
                        break :blk .{ .cache = self, .routine = routine };
                    },
                    .unsupported => null,
                };
            }

            // Ensure map capacity before compiling or evicting (also compacts tombstones).
            self.index.ensureUnusedCapacity(self.allocator, 1) catch return null;

            const entry: Entry = if (compileFn(key, &self.runtime)) |kernel_fn| blk: {
                const routine = self.allocator.create(Routine) catch {
                    self.runtime.release(kernel_fn) catch {};
                    return null;
                };
                // 1 ref held by cache + 1 ref returned to caller.
                routine.* = .{
                    .func = kernel_fn,
                    .refs = .init(2),
                };
                break :blk .{ .compiled = routine };
            } else .unsupported;

            const slot_index: usize = if (self.used < capacity) blk: {
                const idx = self.used;
                self.used += 1;
                break :blk idx;
            } else blk: {
                const victim_index = self.pickVictim();
                const victim = self.slots[victim_index];
                _ = self.index.remove(victim.key);
                self.releaseCacheEntryLocked(victim.entry);
                break :blk victim_index;
            };

            self.slots[slot_index] = .{
                .key = key,
                .entry = entry,
                .hits = 1,
                .last_used = now,
            };
            self.index.putAssumeCapacityNoClobber(key, slot_index);

            return switch (entry) {
                .compiled => |routine| .{ .cache = self, .routine = routine },
                .unsupported => null,
            };
        }

        fn advanceClock(self: *Self) u64 {
            self.clock +%= 1;
            if (self.clock % decay_interval == 0) {
                for (self.slots[0..self.used]) |*slot| {
                    slot.hits >>= 1;
                }
            }
            return self.clock;
        }

        fn pickVictim(self: *const Self) usize {
            std.debug.assert(self.used > 0);
            var victim: usize = 0;
            var min_hits = self.slots[0].hits;
            var oldest_used = self.slots[0].last_used;
            for (self.slots[1..self.used], 1..) |slot, i| {
                if (slot.hits < min_hits or (slot.hits == min_hits and slot.last_used < oldest_used)) {
                    victim = i;
                    min_hits = slot.hits;
                    oldest_used = slot.last_used;
                }
            }
            return victim;
        }

        fn releaseCacheEntryLocked(self: *Self, entry: Entry) void {
            switch (entry) {
                .compiled => |routine| {
                    if (routine.refs.fetchSub(1, .acq_rel) == 1)
                        self.destroyRoutineLocked(routine);
                },
                .unsupported => {},
            }
        }

        fn destroyRoutine(self: *Self, io: std.Io, routine: *Routine) void {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.destroyRoutineLocked(routine);
        }

        fn destroyRoutineLocked(self: *Self, routine: *Routine) void {
            self.runtime.release(routine.func) catch {};
            self.allocator.destroy(routine);
        }
    };
}
