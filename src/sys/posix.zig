//! libc, the platform switch and the thinnest wrappers over it.

const std = @import("std");
const builtin = @import("builtin");
pub const c = std.c;
pub const is_linux = builtin.os.tag == .linux;

pub fn close(fd: c.fd_t) void {
    _ = c.close(fd);
}

pub fn poll(fds: []c.pollfd, timeout_ms: i32) !void {
    const rc = c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    if (rc < 0 and c.errno(rc) != .INTR) return error.SystemResources;
}
