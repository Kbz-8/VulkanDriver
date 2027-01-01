const std = @import("std");
const base = @import("base");
const builtin = @import("builtin");
const vk = @import("vulkan");

const VkError = base.VkError;

pub const pci_vendor_id: u16 = 0x6769;
pub const pci_device_id_mercure: u16 = 0x0001;

pub const driver_name = "ariane";
pub const default_device_name = "Ariane GPU Gen 1 - Mercure";

pub const hw_magic: u32 = 0x4152_4E31;

/// VRAM bound (32 bit global addresses)
pub const max_vram_size: u64 = 1 << 32;

pub const command_base: u8 = 0x40;
pub const get_param_nr: u8 = 0x00;

pub const Param = enum(u32) {
    magic = 0,
    version = 1,
    wave_width = 2,
    vram_size = 3,
};

pub const GetParam = extern struct {
    param: u32,
    pad: u32 = 0,
    value: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(GetParam) == 16);
    std.debug.assert(@offsetOf(GetParam, "param") == 0);
    std.debug.assert(@offsetOf(GetParam, "pad") == 4);
    std.debug.assert(@offsetOf(GetParam, "value") == 8);
}

pub inline fn drmIoctlIowr(nr: u8, comptime T: type) u32 {
    return std.os.linux.IOCTL.IOWR('d', nr, T);
}

pub const ioctl_get_param: u32 = drmIoctlIowr(command_base + get_param_nr, GetParam);

pub const DeviceInfo = struct {
    hw_version: u32,
    wave_width: u32,
    vram_size: u64,

    pub fn versionMajor(self: DeviceInfo) u16 {
        return @truncate(self.hw_version >> 16);
    }

    pub fn versionMinor(self: DeviceInfo) u16 {
        return @truncate(self.hw_version);
    }

    pub fn fromParams(magic: u64, version: u64, wave_width: u64, vram_size: u64) VkError!DeviceInfo {
        if (magic != hw_magic) {
            std.log.scoped(.RocketKmd).err("Unexpected Ariane hardware magic 0x{X:0>8} (expected 0x{X:0>8})", .{ magic, hw_magic });
            return VkError.InitializationFailed;
        }

        const hw_version = std.math.cast(u32, version) orelse return VkError.InitializationFailed;
        const width = std.math.cast(u32, wave_width) orelse return VkError.InitializationFailed;
        if (width == 0)
            return VkError.InitializationFailed;

        if (vram_size == 0 or vram_size > max_vram_size)
            return VkError.InitializationFailed;

        return .{
            .hw_version = hw_version,
            .wave_width = width,
            .vram_size = vram_size,
        };
    }

    pub fn query(card: base.drm.Card, io: std.Io) VkError!DeviceInfo {
        if (comptime builtin.os.tag != .linux)
            return VkError.InitializationFailed;

        const magic = try getParamFromCard(card, io, .magic);
        const version = try getParamFromCard(card, io, .version);
        const wave_width = try getParamFromCard(card, io, .wave_width);
        const vram_size = try getParamFromCard(card, io, .vram_size);
        return fromParams(magic, version, wave_width, vram_size);
    }
};

pub fn getParamFromCard(card: base.drm.Card, io: std.Io, param: Param) VkError!u64 {
    if (comptime builtin.os.tag != .linux)
        return VkError.InitializationFailed;

    var args = GetParam{
        .param = @backingInt(param),
    };

    while (true) {
        const err = base.utils.ioctlErrno(card.handle, io, ioctl_get_param, &args) catch return VkError.InitializationFailed;
        switch (err) {
            .SUCCESS => return args.value,
            .INTR => continue,
            .NODEV => return VkError.DeviceLost,
            else => return VkError.InitializationFailed,
        }
    }
}

pub const Device = struct {
    card: base.drm.Card,

    pub fn open(io: std.Io, node_path: []const u8) VkError!Device {
        if (comptime builtin.os.tag != .linux)
            return VkError.InitializationFailed;

        return .{
            .card = base.drm.Card.open(io, node_path) catch return VkError.InitializationFailed,
        };
    }

    pub fn close(self: *Device, io: std.Io) void {
        if (comptime builtin.os.tag != .linux)
            return;

        self.card.close(io);
    }

    pub fn getParam(self: *const Device, io: std.Io, param: Param) VkError!u64 {
        return getParamFromCard(self.card, io, param);
    }

    pub fn queryInfo(self: *const Device, io: std.Io) VkError!DeviceInfo {
        return DeviceInfo.query(self.card, io);
    }

    pub fn allocateMemory(_: *Device, _: std.Io, _: vk.DeviceSize, _: bool) VkError!Memory {
        base.unsupported("Ariane KMD does not expose a buffer allocation ioctl yet", .{});
        return VkError.OutOfDeviceMemory;
    }
};

pub const Memory = struct {
    pub fn deinit(_: *Memory, _: *Device, _: std.Io) void {}

    pub fn map(_: *Memory, _: *Device, _: std.Io, _: vk.DeviceSize, _: vk.DeviceSize) VkError![]u8 {
        return VkError.MemoryMapFailed;
    }

    pub fn unmap(_: *Memory) void {}

    pub fn flushRange(_: *Memory, _: *Device, _: std.Io, _: vk.DeviceSize, _: vk.DeviceSize) VkError!void {
        return VkError.FeatureNotPresent;
    }

    pub fn invalidateRange(_: *Memory, _: *Device, _: std.Io, _: vk.DeviceSize, _: vk.DeviceSize) VkError!void {
        return VkError.FeatureNotPresent;
    }
};
