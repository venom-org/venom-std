//! prefixes: extra data directories derived from `PATH`, for package managers
//! that install outside the XDG data dirs (Homebrew, MacPorts, Nix profiles,
//! `~/.local`). Each `PATH` entry that ends in `<prefix>/bin` adds
//! `<prefix>/share`.
//!
//! This is opt-in: `xdg.dataDirs` keeps listing exactly what the XDG
//! specification says, and a caller that wants the prefixes adds `dirs` after
//! it. The result is ordered after the directories the caller already has, is
//! free of duplicates (the same real path counts once, so a prefix that is also
//! in `$XDG_DATA_DIRS`, listed twice in `PATH`, or reached through a symbolic
//! link is kept once), and holds only directories that exist.
//!
//! `PATH` is untrusted input, as it is for whatever it starts: nothing is run
//! and no shell is involved, only a directory lookup. The walk is bounded
//! (`Limits`), and relative entries, entries with a NUL byte and entries that
//! are not a `bin` directory are ignored. The OS is not looked at: the same
//! derivation applies on Linux and macOS.

const std = @import("std");
const root = @import("root.zig");

pub const Limits = struct {
    /// `PATH` entries examined; the rest are ignored.
    max_entries: usize = 256,
    /// Directories returned; the rest are ignored.
    max_dirs: usize = 64,
};

/// The `<prefix>/share` directories of `path` (a colon separated `PATH`
/// value), first entry first, as `<dir>[/<subdir>]` where `subdir` is one path
/// component such as `applications`. `known` are the data directories the
/// caller already searches (for example `xdg.dataDirs(gpa, null, options)`),
/// not returned again. An entry matches a prefix when it is the prefix's `share`
/// directory or, with `subdir` set, its `share/<subdir>`: both
/// `xdg.dataDirs(gpa, null, ...)` and `xdg.dataDirs(gpa, subdir, ...)` work. Free with `xdg.freePaths`.
pub fn dirs(
    gpa: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    known: []const []const u8,
    subdir: ?[]const u8,
    limits: Limits,
) ![][]u8 {
    if (subdir) |n| if (!validComponent(n)) return error.InvalidName;

    var seen: std.ArrayList([]u8) = .empty;
    defer {
        for (seen.items) |p| gpa.free(p);
        seen.deinit(gpa);
    }
    for (known) |dir| {
        const real = try realPath(gpa, io, dir) orelse continue;
        errdefer gpa.free(real);
        try seen.append(gpa, real);
    }

    var list: std.ArrayList([]u8) = .empty;
    defer list.deinit(gpa);
    errdefer for (list.items) |p| gpa.free(p);

    var it = std.mem.splitScalar(u8, path, ':');
    var examined: usize = 0;
    while (it.next()) |item| : (examined += 1) {
        if (examined >= limits.max_entries or list.items.len >= limits.max_dirs) break;
        const prefix = prefixOf(item) orelse continue;

        const share = try std.fmt.allocPrint(gpa, "{s}/share", .{prefix});
        defer gpa.free(share);
        const real = try realPath(gpa, io, share) orelse continue;
        const dup = contains(seen.items, real) or
            knownSub(gpa, io, seen.items, share, subdir) catch |err| {
                gpa.free(real);
                return err;
            };
        if (dup) {
            gpa.free(real);
            continue;
        }
        seen.append(gpa, real) catch |err| {
            gpa.free(real);
            return err;
        };

        try list.ensureUnusedCapacity(gpa, 1);
        list.appendAssumeCapacity(try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{
            share,
            if (subdir != null) "/" else "",
            subdir orelse "",
        }));
    }
    return list.toOwnedSlice(gpa);
}

/// Whether `<share>/<subdir>` resolves to one of `seen`: a caller may pass
/// `known` at the level of `subdir` (`xdg.dataDirs(gpa, "applications", ...)`).
fn knownSub(
    gpa: std.mem.Allocator,
    io: std.Io,
    seen: []const []u8,
    share: []const u8,
    subdir: ?[]const u8,
) std.mem.Allocator.Error!bool {
    const sub = subdir orelse return false;
    const joined = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ share, sub });
    defer gpa.free(joined);
    const real = try realPath(gpa, io, joined) orelse return false;
    defer gpa.free(real);
    return contains(seen, real);
}

/// `<prefix>` for an absolute `PATH` entry `<prefix>/bin`, or null. The
/// root prefix is not one: `/bin` would add `/share`.
fn prefixOf(entry: []const u8) ?[]const u8 {
    if (entry.len == 0 or entry[0] != '/' or std.mem.indexOfScalar(u8, entry, 0) != null)
        return null;
    const dir = std.mem.trimEnd(u8, entry, "/");
    if (!std.mem.endsWith(u8, dir, "/bin")) return null;
    const prefix = std.mem.trimEnd(u8, dir[0 .. dir.len - 4], "/");
    return if (prefix.len == 0) null else prefix;
}

/// The resolved path of `path`, or null when it cannot be resolved (missing,
/// not reachable, too long).
fn realPath(gpa: std.mem.Allocator, io: std.Io, path: []const u8) std.mem.Allocator.Error!?[]u8 {
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    // The allocation has a terminating zero; keep a plain slice that `freePaths` can free.
    defer gpa.free(real);
    return try gpa.dupe(u8, real);
}

fn contains(haystack: []const []u8, needle: []const u8) bool {
    for (haystack) |h| if (std.mem.eql(u8, h, needle)) return true;
    return false;
}

fn validComponent(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or
        std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

const t = std.testing;

const Fixture = struct {
    tmp: t.TmpDir,
    /// Real path of the temporary directory.
    base: []u8,

    fn init() !Fixture {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        const real = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(real);
        return .{ .tmp = tmp, .base = try t.allocator.dupe(u8, real) };
    }

    fn deinit(self: *Fixture) void {
        t.allocator.free(self.base);
        self.tmp.cleanup();
    }

    fn mkdir(self: *Fixture, sub: []const u8) !void {
        try self.tmp.dir.createDirPath(t.io, sub);
    }

    fn join(self: *Fixture, sub: []const u8) ![]u8 {
        return std.fmt.allocPrint(t.allocator, "{s}/{s}", .{ self.base, sub });
    }
};

test "prefixes: bin entries add share, in PATH order, after nothing known" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.mkdir("a/bin");
    try f.mkdir("a/share");
    try f.mkdir("b/bin");
    try f.mkdir("b/share");
    const a = try f.join("a/bin");
    defer t.allocator.free(a);
    const b = try f.join("b/bin/");
    defer t.allocator.free(b);
    const path = try std.fmt.allocPrint(t.allocator, "{s}:{s}", .{ a, b });
    defer t.allocator.free(path);

    const got = try dirs(t.allocator, t.io, path, &.{}, "applications", .{});
    defer root.freePaths(t.allocator, got);
    try t.expectEqual(@as(usize, 2), got.len);
    const want_a = try f.join("a/share/applications");
    defer t.allocator.free(want_a);
    const want_b = try f.join("b/share/applications");
    defer t.allocator.free(want_b);
    try t.expectEqualStrings(want_a, got[0]);
    try t.expectEqualStrings(want_b, got[1]);

    const bare = try dirs(t.allocator, t.io, path, &.{}, null, .{});
    defer root.freePaths(t.allocator, bare);
    try t.expectEqualStrings(want_a[0 .. want_a.len - "/applications".len], bare[0]);
}

test "prefixes: known dirs, repeats and links count once" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.mkdir("a/bin");
    try f.mkdir("a/share");
    try f.mkdir("b/bin");
    try f.mkdir("b/share");
    try f.mkdir("c/bin");
    try f.mkdir("c/share");
    try f.tmp.dir.symLink(t.io, "c", "c-link", .{ .is_directory = true });
    const a = try f.join("a/bin");
    defer t.allocator.free(a);
    const b = try f.join("b/bin");
    defer t.allocator.free(b);
    const c = try f.join("c/bin");
    defer t.allocator.free(c);
    const cl = try f.join("c-link/bin");
    defer t.allocator.free(cl);
    const path = try std.fmt.allocPrint(t.allocator, "{s}:{s}:{s}:{s}:{s}", .{ a, b, a, c, cl });
    defer t.allocator.free(path);
    const known_a = try f.join("a/share");
    defer t.allocator.free(known_a);

    const got = try dirs(t.allocator, t.io, path, &.{known_a}, null, .{});
    defer root.freePaths(t.allocator, got);
    try t.expectEqual(@as(usize, 2), got.len);
    const want_b = try f.join("b/share");
    defer t.allocator.free(want_b);
    const want_c = try f.join("c/share");
    defer t.allocator.free(want_c);
    try t.expectEqualStrings(want_b, got[0]);
    try t.expectEqualStrings(want_c, got[1]);
}

test "prefixes: known dirs at subdir level match their prefix" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.mkdir("a/bin");
    try f.mkdir("a/share/applications");
    try f.mkdir("b/bin");
    try f.mkdir("b/share/applications");
    const a = try f.join("a/bin");
    defer t.allocator.free(a);
    const b = try f.join("b/bin");
    defer t.allocator.free(b);
    const path = try std.fmt.allocPrint(t.allocator, "{s}:{s}", .{ a, b });
    defer t.allocator.free(path);
    const known = try f.join("a/share/applications");
    defer t.allocator.free(known);

    const got = try dirs(t.allocator, t.io, path, &.{known}, "applications", .{});
    defer root.freePaths(t.allocator, got);
    try t.expectEqual(@as(usize, 1), got.len);
    const want = try f.join("b/share/applications");
    defer t.allocator.free(want);
    try t.expectEqualStrings(want, got[0]);
}

test "prefixes: relative, non-bin, root and missing entries are ignored" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.mkdir("nosh/bin");
    try f.mkdir("sbin-only/sbin");
    try f.mkdir("sbin-only/share");
    const nosh = try f.join("nosh/bin");
    defer t.allocator.free(nosh);
    const sb = try f.join("sbin-only/sbin");
    defer t.allocator.free(sb);
    const path = try std.fmt.allocPrint(t.allocator, "bin:/bin::/:{s}:{s}:/nonexistent/bin", .{ nosh, sb });
    defer t.allocator.free(path);
    const got = try dirs(t.allocator, t.io, path, &.{}, null, .{});
    defer root.freePaths(t.allocator, got);
    try t.expectEqual(@as(usize, 0), got.len);
}

test "prefixes: entry and result limits, and a bad subdir" {
    var f: Fixture = try .init();
    defer f.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(t.allocator);
    for ([_][]const u8{ "p1", "p2", "p3" }) |p| {
        const bin = try std.fmt.allocPrint(t.allocator, "{s}/bin", .{p});
        defer t.allocator.free(bin);
        try f.mkdir(bin);
        const share = try std.fmt.allocPrint(t.allocator, "{s}/share", .{p});
        defer t.allocator.free(share);
        try f.mkdir(share);
        try buf.print(t.allocator, "{s}/{s}:", .{ f.base, bin });
    }
    const by_results = try dirs(t.allocator, t.io, buf.items, &.{}, null, .{ .max_dirs = 2 });
    defer root.freePaths(t.allocator, by_results);
    try t.expectEqual(@as(usize, 2), by_results.len);
    const by_entries = try dirs(t.allocator, t.io, buf.items, &.{}, null, .{ .max_entries = 1 });
    defer root.freePaths(t.allocator, by_entries);
    try t.expectEqual(@as(usize, 1), by_entries.len);
    try t.expectError(error.InvalidName, dirs(t.allocator, t.io, "", &.{}, "../x", .{}));
}

test "prefixes: allocation failures leave nothing behind" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.mkdir("a/bin");
    try f.mkdir("a/share");
    try f.mkdir("b/share");
    const a = try f.join("a/bin");
    defer t.allocator.free(a);
    const known = try f.join("b/share");
    defer t.allocator.free(known);
    const path = try std.fmt.allocPrint(t.allocator, "{s}:{s}", .{ a, a });
    defer t.allocator.free(path);
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(gpa: std.mem.Allocator, p: []const u8, k: []const u8) !void {
            const got = try dirs(gpa, t.io, p, &.{k}, "icons", .{});
            root.freePaths(gpa, got);
        }
    }.run, .{ path, known });
}
