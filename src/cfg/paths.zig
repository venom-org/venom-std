//! Where config files live: the user's `config.json` under the XDG config
//! home, the read-only `defaults.json` candidates, and the real file behind a
//! symlinked one. Paths only: no reading or parsing.

const std = @import("std");
const xdg = @import("xdg");

/// The user's config file: the one `$<TOOL>_CONFIG` names, else
/// `<config home>/<tool>/config.json`, e.g. `~/.config/venomx/config.json`.
/// A relative `$<TOOL>_CONFIG` is resolved against the working directory; an
/// empty one counts as unset. Fails with `InvalidConfigPath` when it is needed
/// and neither `$XDG_CONFIG_HOME` nor `$HOME` is an absolute path.
pub fn configPath(a: std.mem.Allocator, tool: []const u8, env: std.process.Environ) ![]u8 {
    var key: [40]u8 = undefined;
    if (env.getPosix(try xdg.envKey(&key, tool, "_CONFIG"))) |path|
        if (path.len > 0) return absolutePath(a, path);
    return xdg.toolPath(a, .config, tool, "config.json", .{ .environ = env, .uid = 0 }) catch |err|
        switch (err) {
            error.NoHome => error.InvalidConfigPath,
            else => err,
        };
}

/// `path` made absolute against the working directory, `.` and `..` resolved.
pub fn absolutePath(a: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(a, &.{path});
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.c.getcwd(&buffer, buffer.len) == null) return error.InvalidConfigPath;
    return std.fs.path.resolve(a, &.{ std.mem.sliceTo(&buffer, 0), path });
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
