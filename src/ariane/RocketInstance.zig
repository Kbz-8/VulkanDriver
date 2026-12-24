const std = @import("std");
const base = @import("base");
const vk = @import("vulkan");

const RocketPhysicalDevice = @import("RocketPhysicalDevice.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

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
        .enumerate_drm_devices = false,
    };

    self.interface = interface;

    return &self.interface;
}

fn destroy(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    self.threaded.deinit();
    allocator.destroy(self);
}

fn requestPhysicalDevices(interface: *Interface, allocator: std.mem.Allocator, _: []base.drm.Card) VkError!void {
    if (interface.physical_devices.items.len != 0)
        return;

    var connection = transport.Connection.connect(protocol.default_socket_path) catch return VkError.InitializationFailed;
    errdefer connection.close();

    const request = protocol.HelloRequest{ .host_protocol_version = protocol.protocol_version };
    const request_bytes = std.mem.asBytes(&request);
    const request_header = protocol.MessageHeader{
        .type = @backingInt(protocol.PacketType.hello),
        .sequence = 1,
        .payload_size = request_bytes.len,
    };
    const request_header_bytes = std.mem.asBytes(&request_header);
    connection.writeAll(request_header_bytes) catch return VkError.InitializationFailed;
    connection.writeAll(request_bytes) catch return VkError.InitializationFailed;

    var header: protocol.MessageHeader = undefined;
    connection.readAll(std.mem.asBytes(&header)) catch return VkError.InitializationFailed;
    if (header.magic != protocol.protocol_magic)
        return VkError.InitializationFailed;

    if (header.version != protocol.protocol_version) {
        std.log.err("MercureISS speaks protocol v{d}, driver is v{d}", .{ header.version, protocol.protocol_version });
        return VkError.InitializationFailed;
    }

    if (header.type != @backingInt(protocol.PacketType.hello))
        return VkError.InitializationFailed;

    if (header.payload_size != @sizeOf(protocol.HelloReply))
        return VkError.InitializationFailed;

    var reply: protocol.HelloReply = undefined;
    connection.readAll(std.mem.asBytes(&reply)) catch return VkError.InitializationFailed;

    switch (reply.result.status) {
        .ok => {},
        .unsupported_version => {
            std.log.err("MercureISS rejected host protocol v{d}", .{protocol.protocol_version});
            return VkError.InitializationFailed;
        },
        else => {
            std.log.err("MercureISS hello failed: {s}", .{@tagName(reply.result.status)});
            return VkError.InitializationFailed;
        },
    }

    const physical_device = try RocketPhysicalDevice.create(allocator, interface, connection, reply.session_id, reply.max_vram_size, reply.wave_width);
    errdefer physical_device.interface.release(allocator) catch @panic("Caught an error while handling an error");

    const dispatchable = try Dispatchable(base.PhysicalDevice).wrap(allocator, &physical_device.interface);
    errdefer dispatchable.destroy(allocator);

    interface.physical_devices.append(allocator, dispatchable) catch return VkError.OutOfHostMemory;
}

fn releasePhysicalDevices(interface: *Interface, allocator: std.mem.Allocator) VkError!void {
    for (interface.physical_devices.items) |physical_device| {
        try physical_device.object.release(allocator);
        physical_device.destroy(allocator);
    }
    interface.physical_devices.deinit(allocator);
    interface.physical_devices = .empty;
}

fn io(interface: *Interface) std.Io {
    const self: *Self = @alignCast(@fieldParentPtr("interface", interface));
    return self.io_impl;
}
