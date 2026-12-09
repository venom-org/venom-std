//! Where config files live: the user's `config.json` under the XDG config
//! home, the read-only `defaults.json` candidates, and the real file behind a
//! symlinked one. Paths only: no reading or parsing.

const std = @import("std");
const xdg = @import("xdg");

/// `<config home>/<tool>/config.json`, e.g. `~/.config/venomx/config.json`.
/// Fails with `InvalidConfigPath` when neither `$XDG_CONFIG_HOME` nor `$HOME`
/// is an absolute path.
pub fn configPath(a: std.mem.Allocator, tool: []const u8, env: std.process.Environ) ![]u8 {
    return xdg.toolPath(a, .config, tool, "config.json", .{ .environ = env, .uid = 0 }) catch |err|
        switch (err) {
            error.NoHome => error.InvalidConfigPath,
            else => err,
        };
}

/// Candidate read-only defaults files, highest priority first:
/// `<dir>/<tool>/defaults.json` for each absolute `$XDG_CONFIG_DIRS` entry,
/// `/etc/xdg` when the variable is unset or empty. The store reads the first
/// one that exists. Free with `freePaths`.
pub fn defaultsPaths(a: std.mem.Allocator, tool: []const u8, env: std.process.Environ) ![][]u8 {
    return xdg.configDirs(a, tool, "defaults.json", .{ .environ = env, .uid = 0 });
}

pub const freePaths = xdg.freePaths;

/// The file a write to `path` must replace: its symlinks followed, so the
/// link stays and its target changes, even when the target does not exist yet.
pub fn followLinks(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    var current = path;
    for (0..40) |_| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.cwd().readLink(io, current, &buffer) catch |err| switch (err) {
            error.NotLink, error.FileNotFound => return current,
            else => return err,
        };
        const target = buffer[0..n];
        current = if (std.fs.path.isAbsolute(target))
            try a.dupe(u8, target)
        else
            try std.fs.path.join(a, &.{ std.fs.path.dirname(current) orelse ".", target });
    }
    return error.SymLinkLoop;
}
