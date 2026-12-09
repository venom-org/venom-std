//! Test support for the cli module's tests: not part of the public API.

const std = @import("std");
const cli = @import("root.zig");

/// The CLI generated from a format-1 manifest, with its examples and no
/// bootstrap extension.
pub fn Generator(comptime input: anytype) type {
    return cli.WithBootstrap(cli.manifest.normalize(input), cli.manifest.examples(input), .{});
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
