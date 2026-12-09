//! Client credential selection. Informational *_PRINCIPAL and pane environment
//! variables are deliberately never read. Only explicit @owner reads the file.

const std = @import("std");
const os = @import("os.zig");
const c = os.c;
const xdg = @import("xdg");

pub fn fromEnvironment(gpa: std.mem.Allocator, tool: []const u8, options: os.SocketOptions) !?[]u8 {
    const env = options.environ orelse return null;
    if (!xdg.validTool(tool)) return error.InvalidTool;
    var key: [40]u8 = undefined;
    const value = env.getPosix(try xdg.envKey(&key, tool, "_TOKEN")) orelse return null;
    if (!std.mem.eql(u8, value, "@owner")) return try gpa.dupe(u8, value);
    const socket = try os.socketPath(gpa, tool, options);
    defer gpa.free(socket);
    const path = try xdg.siblingPath(gpa, socket, "owner");
    defer gpa.free(path);
    const dir = try os.runtimeDir(gpa, path, false);
    defer os.close(dir);
    const name = os.leafName(path);
    const st = try os.statAt(dir, name, c.AT.SYMLINK_NOFOLLOW);
    if (st.mode & c.S.IFMT != c.S.IFREG or
        st.uid != c.getuid() or
        st.mode & 0o777 != 0o600 or
        st.nlink != 1) return error.InsecurePath;

    const bytes = @import("sys").fs.readFileBounded(gpa, dir, name, 255) catch |err|
        return if (err == error.OutOfMemory) err else error.InvalidOwnerFile;
    defer gpa.free(bytes);
    if (bytes.len == 0) return error.InvalidOwnerFile;
    return try gpa.dupe(u8, std.mem.trimEnd(u8, bytes, "\r\n"));
}
