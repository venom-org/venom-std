//! Test support for the cli module's tests: not part of the public API.

const std = @import("std");
const proto = @import("proto");
const cli = @import("root.zig");

/// The CLI generated from a format-1 manifest, with its examples and no
/// bootstrap extension.
pub fn Generator(comptime input: anytype) type {
    return cli.WithBootstrap(cli.manifest.normalize(input), cli.manifest.examples(input), .{});
}

/// What the MCP adapter of `G` may be told in `mcpSession`.
pub const McpOptions = struct {
    path: proto.SocketOptions = .{},
    read_only_hint: bool = false,
};

/// Feed `input` from a file, run the MCP adapter to EOF, return its stdout.
pub fn mcpSession(
    comptime G: type,
    arena: std.mem.Allocator,
    input: []const u8,
    options: McpOptions,
) ![]const u8 {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = input });
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/input", .{tmp.sub_path}, 0);
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    try t.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try cli.mcp.serve(G, t.allocator, .{
        .input = fd,
        .output = &out.writer,
        .path = options.path,
        .version = "1.2.3",
        .read_only_hint = options.read_only_hint,
    });
    return arena.dupe(u8, out.written());
}

/// A run's stdout and stderr, captured.
pub const Output = struct {
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    pub fn init() Output {
        return .{ .out = .init(std.testing.allocator), .err = .init(std.testing.allocator) };
    }

    pub fn deinit(self: *Output) void {
        self.out.deinit();
        self.err.deinit();
    }

    /// Run options writing to the captured streams. Local commands pass
    /// `.local`, which is no `RunOptions` field: they name the streams in
    /// their own literal.
    pub fn options(self: *Output) cli.RunOptions {
        return .{ .stdout = &self.out.writer, .stderr = &self.err.writer };
    }
};
