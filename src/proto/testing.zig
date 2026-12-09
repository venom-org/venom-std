//! Test support for proto and the modules built on it: a ready connection over
//! a socketpair and a private directory for sockets. Only tests use it.

const std = @import("std");
const os = @import("os.zig");
const c = os.c;
const Connection = @import("wire.zig").Connection;
const Dispatcher = @import("dispatch.zig").Dispatcher;
const Response = @import("response.zig").Response;

pub const PeerOptions = struct {
    /// Capabilities the connection negotiated, e.g. `cancel`.
    caps: []const []const u8 = &.{},
    version: i64 = 1,
};

/// A ready NDJSON connection over a socketpair. A dispatcher writes into
/// `conn.output`, read back in memory; `other` is the far end, for tests that
/// play the server themselves.
pub const Peer = struct {
    gpa: std.mem.Allocator,
    conn: Connection,
    other: c.fd_t,
    lines: std.ArrayList(Response) = .empty,

    pub fn init(gpa: std.mem.Allocator, options: PeerOptions) !Peer {
        var fds: [2]c.fd_t = undefined;
        if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) != 0) return error.SystemResources;
        var conn = Connection.init(gpa, fds[0]);
        errdefer conn.deinit();
        errdefer os.close(fds[1]);
        conn.protocol = .ndjson;
        conn.ready = true;
        conn.version = options.version;
        for (options.caps) |cap| try conn.caps.append(gpa, cap);
        return .{ .gpa = gpa, .conn = conn, .other = fds[1] };
    }

    pub fn deinit(self: *Peer) void {
        self.clear();
        self.lines.deinit(self.gpa);
        self.conn.deinit();
        os.close(self.other);
    }

    fn clear(self: *Peer) void {
        for (self.lines.items) |*r| r.deinit();
        self.lines.clearRetainingCapacity();
    }

    /// Send one line and return every response line it produced. The
    /// responses stay valid until the next send or take.
    pub fn send(self: *Peer, d: *Dispatcher, line: []const u8) ![]Response {
        try d.message(&self.conn, .{ .ndjson = line });
        return self.take();
    }

    /// The single response one line produced.
    pub fn one(self: *Peer, d: *Dispatcher, line: []const u8) !Response {
        const lines = try self.send(d, line);
        if (lines.len != 1) return error.TestUnexpectedResult;
        return lines[0];
    }

    /// Every response line written since the last take.
    pub fn take(self: *Peer) ![]Response {
        self.clear();
        var it = std.mem.splitScalar(u8, self.conn.output.items, '\n');
        while (it.next()) |l| if (l.len > 0) {
            try self.lines.append(self.gpa, try Response.parse(self.gpa, l));
        };
        self.conn.output.clearRetainingCapacity();
        return self.lines.items;
    }

    /// Send one line and return the raw output it produced, owned by the caller.
    pub fn raw(self: *Peer, d: *Dispatcher, line: []const u8) ![]u8 {
        try d.message(&self.conn, .{ .ndjson = line });
        defer self.conn.output.clearRetainingCapacity();
        return self.gpa.dupe(u8, self.conn.output.items);
    }
};

/// A private (mode 0700) directory under the test's tmp dir, named by a path
/// relative to the working directory, as servers and audit logs require.
pub const PrivateDir = struct {
    gpa: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    pub fn init(gpa: std.mem.Allocator) !PrivateDir {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrintSentinel(
            gpa,
            ".zig-cache/tmp/{s}",
            .{tmp.sub_path},
            0,
        );
        errdefer gpa.free(path);
        if (c.chmod(path, 0o700) != 0) return error.AccessDenied;
        return .{ .gpa = gpa, .tmp = tmp, .path = path };
    }

    pub fn deinit(self: *PrivateDir) void {
        self.gpa.free(self.path);
        self.tmp.cleanup();
    }

    /// `<path>/<name>`, owned by the caller.
    pub fn file(self: PrivateDir, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.gpa, "{s}/{s}", .{ self.path, name }, 0);
    }
};
