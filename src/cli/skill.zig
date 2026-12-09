//! The shared `skill` and
//! `skill.install` verbs. `skill` returns the generated SKILL.md;
//! `skill.install` writes exactly those bytes to
//! `<root>/<tool>/SKILL.md` on the daemon's host, enforcing the `files`
//! grant on the destination and refusing symlinks below the resolved root.

const std = @import("std");
const proto = @import("proto");
const sys = @import("sys");
const docs = @import("docs.zig");
const c = std.c;
const Allocator = std.mem.Allocator;

/// Default user skill roots, relative to the daemon user's `$HOME`.
pub const default_roots = [_]struct { []const u8, []const u8 }{
    .{ "claude-code", ".claude/skills" },
    .{ "codex", ".agents/skills" },
    .{ "opencode", ".config/opencode/skills" },
};

pub fn render(comptime G: type, a: Allocator, notes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try docs.writeSkill(G, &out.writer, notes);
    return out.toOwnedSlice();
}

/// `skill` handler.
pub fn Show(comptime G: type) type {
    return struct {
        /// Hand-written Markdown appended under "Notes". No credentials.
        notes: []const u8 = "",

        pub fn call(self: *@This(), call_: *proto.Call) anyerror!void {
            try call_.ok(.{ .content = try render(G, call_.arena(), self.notes) });
        }
    };
}

/// `skill.install` handler.
pub fn Install(comptime G: type) type {
    return struct {
        notes: []const u8 = "",
        /// The daemon user's absolute home directory, if known.
        home: ?[]const u8 = null,

        pub fn call(self: *@This(), call_: *proto.Call) anyerror!void {
            const a = call_.arena();
            const params = call_.params.object;
            const target = params.get("target").?.string;
            const replace = params.get("replace").?.bool;
            const root: []const u8 = if (params.get("directory")) |d| d.string else blk: {
                const home = self.home orelse return badRoot(
                    call_,
                    "HOME is unavailable; pass --directory",
                );
                if (!std.fs.path.isAbsolute(home))
                    return badRoot(call_, "HOME is not absolute; pass --directory");
                const rel = for (default_roots) |r| {
                    if (std.mem.eql(u8, r[0], target)) break r[1];
                } else unreachable; // target is a validated enum
                break :blk try std.fs.path.join(a, &.{ home, rel });
            };
            if (!std.fs.path.isAbsolute(root))
                return badRoot(call_, "directory must be an absolute path");
            const resolved = proto.canonicalPath(a, root) catch |err| {
                if (err == error.OutOfMemory) return err;
                return badRoot(call_, "directory cannot be resolved");
            };
            const dir_path = try std.fs.path.join(a, &.{ resolved, G.schema.tool });
            const file_path = try std.fs.path.join(a, &.{ dir_path, "SKILL.md" });
            if (!try call_.authorize(.files, .{ .kind = "path", .id = file_path })) return;
            const content = try render(G, a, self.notes);
            const changed = install(a, dir_path, content, replace) catch |err| return switch (err) {
                error.OutOfMemory => err,
                error.Exists => call_.fail(
                    "conflict.skill_exists",
                    "a different SKILL.md exists; pass --replace=true to replace it",
                    .{ .path = file_path },
                ),
                error.Symlink => badRoot(call_, "the destination traverses a symlink"),
                error.AccessDenied => call_.fail(
                    "denied.files",
                    "permission denied writing the skill",
                    .{ .path = file_path },
                ),
                else => call_.fail(
                    "failed.skill_write",
                    "could not write the skill",
                    .{ .path = file_path, .reason = @errorName(err) },
                ),
            };
            try call_.ok(.{ .target = target, .path = file_path, .changed = changed });
        }
    };
}

fn badRoot(call_: *proto.Call, message: []const u8) !void {
    return call_.fail("invalid_params.skill_directory", message, null);
}

/// Write `content` to `<dir>/SKILL.md`. Returns whether the file changed.
pub fn install(a: Allocator, dir: []const u8, content: []const u8, replace: bool) !bool {
    // `dir` is absolute and already canonical: a symlink on the way is refused.
    const dfd = try sys.fs.makeDirsNoFollow(dir, 0o755);
    defer _ = c.close(dfd);
    // A file longer than `content` is `FileTooBig`: a different one.
    if (sys.fs.readFileBounded(a, dfd, "SKILL.md", content.len)) |existing| {
        defer a.free(existing);
        if (std.mem.eql(u8, existing, content)) return false;
        if (!replace) return error.Exists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.FileTooBig => if (!replace) return error.Exists,
        else => return err,
    }

    // rename(2) replaces the destination atomically, even a symlink itself.
    try sys.fs.writeFileAtomicAt(dfd, "SKILL.md", content, .{ .mode = 0o644, .sync = true });
    return true;
}
