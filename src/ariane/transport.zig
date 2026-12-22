const std = @import("std");
const posix = std.posix;
const system = posix.system;

pub const TransportError = error{
    PathTooLong,
    SocketFailed,
    ConnectFailed,
    EndOfStream,
    IoFailed,
    MapFailed,
    InvalidSize,
};

fn cmsgAlign(len: usize) usize {
    return std.mem.alignForward(usize, len, posix.cmsg_align);
}

const cmsg_hdr_len = cmsgAlign(@sizeOf(posix.cmsghdr));
const cmsg_fd_len = cmsg_hdr_len + @sizeOf(posix.fd_t);
const cmsg_fd_space = cmsg_hdr_len + cmsgAlign(@sizeOf(posix.fd_t));

fn makeUnixAddr(path: []const u8) TransportError!struct { addr: posix.sockaddr.un, len: posix.socklen_t } {
    var addr: posix.sockaddr.un = std.mem.zeroes(posix.sockaddr.un);
    addr.family = posix.AF.UNIX;

    if (path.len == 0 or path.len >= addr.path.len)
        return TransportError.PathTooLong;

    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;

    const path_offset = @offsetOf(posix.sockaddr.un, "path");
    const len: posix.socklen_t = @intCast(path_offset + path.len + 1);
    if (@hasField(posix.sockaddr.un, "len"))
        addr.len = @intCast(len);

    return .{ .addr = addr, .len = len };
}

fn suppressSigpipe(fd: posix.fd_t) void {
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        var one: c_int = 1;
        _ = system.setsockopt(
            fd,
            posix.SOL.SOCKET,
            posix.SO.NOSIGPIPE,
            std.mem.asBytes(&one).ptr,
            @sizeOf(c_int),
        );
    }
}

fn sendFlags() u32 {
    return if (@hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0;
}

pub fn closeFd(fd: posix.fd_t) void {
    _ = system.close(fd);
}

pub const MappedRegion = struct {
    slice: []align(std.heap.page_size_min) u8,

    /// Maps `size` bytes from a shared-memory file descriptor with read/write access
    /// and closes `fd` (POSIX keeps the mapping alive after closing the descriptor).
    pub fn mapSharedFd(fd: posix.fd_t, size: usize) TransportError!MappedRegion {
        defer closeFd(fd);

        if (size == 0) return TransportError.InvalidSize;

        const slice = posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0) catch return TransportError.MapFailed;

        return .{
            .slice = slice,
        };
    }

    pub fn unmap(self: *MappedRegion) void {
        if (self.slice.len == 0) return;
        posix.munmap(self.slice);
        self.slice = &.{};
    }
};

pub const Connection = struct {
    fd: posix.fd_t,

    pub fn connect(path: []const u8) TransportError!Connection {
        const unix = try makeUnixAddr(path);

        const rc = system.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
        if (posix.errno(rc) != .SUCCESS)
            return TransportError.SocketFailed;
        const fd: posix.fd_t = @intCast(rc);
        errdefer closeFd(fd);

        suppressSigpipe(fd);

        while (true) {
            const conn_rc = system.connect(fd, @ptrCast(&unix.addr), unix.len);
            const err = posix.errno(conn_rc);

            if (err == .INTR)
                continue;
            if (err != .SUCCESS)
                return TransportError.ConnectFailed;

            return .{
                .fd = fd,
            };
        }
    }

    pub fn close(self: *Connection) void {
        if (self.fd >= 0) {
            closeFd(self.fd);
            self.fd = -1;
        }
    }

    pub fn readAll(self: *const Connection, buf: []u8) TransportError!void {
        var offset: usize = 0;
        while (offset < buf.len) {
            const rc = system.recv(self.fd, buf[offset..].ptr, buf.len - offset, 0);
            const err = posix.errno(rc);

            if (err == .INTR)
                continue;
            if (err != .SUCCESS)
                return TransportError.IoFailed;
            if (rc == 0)
                return TransportError.EndOfStream;

            offset += @intCast(rc);
        }
    }

    pub fn writeAll(self: *const Connection, buf: []const u8) TransportError!void {
        var offset: usize = 0;
        const flags = sendFlags();
        while (offset < buf.len) {
            const rc = system.send(self.fd, buf[offset..].ptr, buf.len - offset, flags);
            const err = posix.errno(rc);

            if (err == .INTR)
                continue;
            if (err != .SUCCESS)
                return TransportError.IoFailed;
            if (rc == 0)
                return TransportError.IoFailed;

            offset += @intCast(rc);
        }
    }

    /// Reads `buf.len` bytes (must be > 0), extracting a single optional SCM_RIGHTS FD
    /// attached to the first message chunk. Any extraneous FDs are closed immediately.
    pub fn recvAllWithFd(self: *const Connection, buf: []u8) TransportError!?posix.fd_t {
        std.debug.assert(buf.len > 0);

        var iov = [_]posix.iovec{.{
            .base = buf.ptr,
            .len = buf.len,
        }};
        // Room for up to 4 FDs so we can safely drain and close extras if a misbehaving peer sends more than one.
        var ctrl_buf: [cmsg_hdr_len + cmsgAlign(4 * @sizeOf(posix.fd_t))]u8 align(@alignOf(posix.cmsghdr)) = undefined;

        var msg: posix.msghdr = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &ctrl_buf,
            .controllen = ctrl_buf.len,
            .flags = 0,
        };

        var got: usize = 0;
        while (true) {
            const rc = system.recvmsg(self.fd, &msg, 0);
            const err = posix.errno(rc);

            if (err == .INTR)
                continue;
            if (err != .SUCCESS)
                return TransportError.IoFailed;
            if (rc == 0)
                return TransportError.EndOfStream;

            got = @intCast(rc);
            break;
        }

        var received_fd: ?posix.fd_t = null;
        var ctrl_offset: usize = 0;
        const ctrl_len: usize = @intCast(msg.controllen);
        while (ctrl_offset + @sizeOf(posix.cmsghdr) <= ctrl_len) {
            const hdr: *const posix.cmsghdr = @ptrCast(@alignCast(&ctrl_buf[ctrl_offset]));
            const hdr_total: usize = @intCast(hdr.len);
            if (hdr_total < @sizeOf(posix.cmsghdr) or ctrl_offset + hdr_total > ctrl_len)
                break;

            if (hdr.level == posix.SOL.SOCKET and hdr.type == posix.SCM.RIGHTS and hdr_total >= cmsg_hdr_len) {
                const data_bytes = hdr_total - cmsg_hdr_len;
                const fd_count = data_bytes / @sizeOf(posix.fd_t);
                const data_start = ctrl_offset + cmsg_hdr_len;

                for (0..fd_count) |i| {
                    var fd_val: posix.fd_t = undefined;
                    const off = data_start + i * @sizeOf(posix.fd_t);
                    @memcpy(std.mem.asBytes(&fd_val), ctrl_buf[off .. off + @sizeOf(posix.fd_t)]);

                    if (received_fd == null)
                        received_fd = fd_val
                    else
                        closeFd(fd_val);
                }
            }

            const step = cmsgAlign(hdr_total);
            if (step == 0)
                break;

            ctrl_offset += step;
        }

        if (got < buf.len) {
            self.readAll(buf[got..]) catch |err| {
                if (received_fd) |fd| {
                    closeFd(fd);
                }
                return err;
            };
        }

        return received_fd;
    }

    /// Sends `buf.len` bytes (must be > 0), attaching `fd` via SCM_RIGHTS to the first chunk.
    pub fn sendAllWithFd(self: *const Connection, buf: []const u8, fd: posix.fd_t) TransportError!void {
        std.debug.assert(buf.len > 0);

        var iov = [_]posix.iovec_const{.{
            .base = buf.ptr,
            .len = buf.len,
        }};

        var ctrl_buf: [cmsg_fd_space]u8 align(@alignOf(posix.cmsghdr)) = @splat(0);
        const hdr: *posix.cmsghdr = @ptrCast(@alignCast(&ctrl_buf[0]));
        hdr.len = @intCast(cmsg_fd_len);
        hdr.level = posix.SOL.SOCKET;
        hdr.type = posix.SCM.RIGHTS;
        @memcpy(ctrl_buf[cmsg_hdr_len .. cmsg_hdr_len + @sizeOf(posix.fd_t)], std.mem.asBytes(&fd));

        const msg: posix.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &iov,
            .iovlen = 1,
            .control = &ctrl_buf,
            .controllen = @intCast(cmsg_fd_space),
            .flags = 0,
        };

        const flags = sendFlags();
        var sent: usize = 0;
        while (true) {
            const rc = system.sendmsg(self.fd, &msg, flags);
            const err = posix.errno(rc);

            if (err == .INTR)
                continue;
            if (err != .SUCCESS)
                return TransportError.IoFailed;
            if (rc == 0)
                return TransportError.IoFailed;

            sent = @intCast(rc);
            break;
        }

        if (sent < buf.len) {
            try self.writeAll(buf[sent..]);
        }
    }
};
