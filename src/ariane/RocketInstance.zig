const std = @import("std");
const base = @import("base");
const builtin = @import("builtin");
const vk = @import("vulkan");

const RocketPhysicalDevice = @import("RocketPhysicalDevice.zig");
const kmd = @import("kmd.zig");

const Dispatchable = base.Dispatchable;

const VkError = base.VkError;

const Self = @This();

pub const Interface = base.Instance;

interface: Interface,
host_allocator: base.VulkanAllocator,
threaded: std.Io.Threaded,
io_impl: std.Io,
allocator: std.mem.Allocator,

fn castExtension(comptime ext: vk.ApiInfo) vk.ExtensionProperties {
    var props: vk.ExtensionProperties = .{
        .extension_name = @splat(0),
        .spec_version = @bitCast(ext.version),
    };
    @memcpy(props.extension_name[0..ext.name.len], ext.name);
    return props;
}

pub const extensions = [_]vk.ExtensionProperties{
    castExtension(vk.extensions.khr_get_physical_device_properties_2),
    // castExtension(vk.extensions.khr_surface),
    // castExtension(vk.extensions.khr_wayland_surface),
    // castExtension(vk.extensions.khr_xlib_surface),
    // castExtension(vk.extensions.khr_xcb_surface),
};

pub fn create(allocator: std.mem.Allocator, info: *const vk.InstanceCreateInfo) VkError!*Interface {
    const self = allocator.create(Self) catch return VkError.OutOfHostMemory;
    errdefer allocator.destroy(self);

    self.host_allocator = base.VulkanAllocator.from(allocator).clone();

    self.allocator = std.heap.smp_allocator;
    self.threaded = std.Io.Threaded.init(self.allocator, .{});
    errdefer self.threaded.deinit();

    self.io_impl = self.threaded.io();

    var interface = try Interface.init(allocator, info);

    interface.dispatch_table = &.{
        .destroy = destroy,
    };

    interface.vtable = &.{
        .requestPhysicalDevices = requestPhysicalDevices,
        .releasePhysicalDevices = releasePhysicalDevices,
        .io = io,
        .enumerate_drm_devices = builtin.os.tag == .linux,
    };

    self.interface = interface;

    return &self.interface;
}

fn destroy(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    self.threaded.deinit();
    allocator.destroy(self);
}

fn requestPhysicalDevices(interface: *Interface, allocator: std.mem.Allocator, devices: []base.drm.Card) VkError!void {
    if (comptime builtin.os.tag != .linux) // ArianeGPU only has Linux support
        return;

    const io_var = interface.io();
    defer for (devices) |device| device.close(io_var);

    if (interface.physical_devices.items.len != 0)
        return;

    for (devices) |device| {
        const drm_device = device.getDevice(io_var, allocator, .{}) catch continue;

        if (drm_device.node_type != .render or
            std.meta.activeTag(drm_device.device_info) != .pci or
            drm_device.device_info.pci.vendor_id != kmd.pci_vendor_id)
            continue;

        const version = device.getVersion(io_var, allocator) catch continue;
        defer version.deinit(allocator);

        if (!std.mem.eql(u8, version.name, kmd.driver_name))
            continue;

        const device_info = kmd.DeviceInfo.query(device, io_var) catch |err| {
            std.log.scoped(.RocketInstance).err("Failed to query Ariane device {s}: {s}", .{ drm_device.nodePath(), @errorName(err) });
            continue;
        };

        const physical_device = try RocketPhysicalDevice.create(allocator, interface, &drm_device, version.desc, device_info);
        errdefer physical_device.interface.release(allocator) catch @panic("Caught an error while handling an error");

        const dispatchable = try Dispatchable(base.PhysicalDevice).wrap(allocator, &physical_device.interface);
        errdefer dispatchable.destroy(allocator);

        interface.physical_devices.append(allocator, dispatchable) catch return VkError.OutOfHostMemory;
    }
}

fn releasePhysicalDevices(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    var result: ?VkError = null;

    for (interface.physical_devices.items) |physical_device| {
        physical_device.object.release(allocator) catch |err| {
            if (result == null)
                result = err;
        };
        physical_device.destroy(allocator);
    }

    interface.physical_devices.deinit(allocator);
    interface.physical_devices = .empty;

    if (result) |err|
        return err;
}

fn io(interface: *Interface) std.Io {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    return self.io_impl;
}
