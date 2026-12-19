//! icons: resolve an icon name to a file path with the icon theme lookup of
//! the freedesktop icon theme specification (version 0.13).
//!
//! `Resolver.resolve` takes an icon name, a theme name, a size and a scale and
//! returns the path of the best matching `png`, `svg` or `xpm` file, or null.
//! It follows the specification's algorithm: the theme, then its `Inherits`
//! chain depth first, then `hicolor`, picking in each theme the directory that
//! matches the size and scale (`DirectoryMatchesSize`) or else the closest one
//! (`DirectorySizeDistance`); then the loose files directly in the icon base
//! directories, `/usr/share/pixmaps` among them (`baseDirsWithPrefixes` adds the
//! `icons` and `pixmaps` of the data directories derived from `PATH`). An absolute icon name is a
//! path and is returned as it is, without looking at the disk.
//!
//! It returns a path only: image files are never opened or decoded.
//!
//! Theme files and icon names are untrusted input. A name with a `/`, a `..`
//! or a NUL byte is refused; `index.theme` is read through the key-file
//! parser under size limits; the `Inherits` chain is bounded in depth and
//! length and loops end at the first repeated theme; each theme counts at most
//! `max_dirs` directories. A theme that cannot be read or parsed is skipped,
//! as if it were not installed.
//!
//! `Resolver` keeps the parsed themes, so one resolver serves many lookups.
//! It does not look at the environment: `baseDirs` builds the search path.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root.zig");
const keyfile = @import("keyfile.zig");
const prefixes = @import("prefixes.zig");
const sys = @import("sys");

/// The theme every theme falls back to.
pub const fallback_theme = "hicolor";

/// Where loose icons live, the last of the base directories.
pub const pixmaps_dir = "/usr/share/pixmaps";

/// Tried in this order, as the specification says.
const extensions = [_][]const u8{ "png", "svg", "xpm" };

/// Directories one theme may declare; the rest are ignored.
pub const max_dirs = 1024;
/// Parents one theme may list; the rest are ignored.
const max_parents = 8;
/// Themes searched for one lookup, the first one and `hicolor` included.
const max_themes = 16;
/// How far down the `Inherits` chain the search goes.
const max_depth = 8;
const max_name = 255;

const index_limits: keyfile.Limits = .{
    .max_bytes = 256 << 10,
    .max_groups = max_dirs + 2,
    .max_entries = 16 << 10,
};

pub const Options = struct {
    /// Icon base directories, highest priority first. A theme `T` lives in
    /// `<dir>/T`, and loose icons directly in `<dir>`. `baseDirs` lists the
    /// usual ones.
    base_dirs: []const []const u8,
};

/// The icon base directories, highest priority first: `~/.icons`, `icons` in
/// each data directory (`xdg.dataDirs`), then `/usr/share/pixmaps`. Without a
/// usable `$HOME` the first one is left out. Free with `xdg.freePaths`.
pub fn baseDirs(gpa: std.mem.Allocator, options: root.Options) ![][]u8 {
    return baseDirsWithPrefixes(gpa, options, &.{});
}

/// `baseDirs` plus the data directories derived from `PATH`
/// (`xdg.prefixes.dirs` with no subdirectory): `icons` in each of them comes
/// after the XDG ones, and `pixmaps` in each after `/usr/share/pixmaps`.
pub fn baseDirsWithPrefixes(
    gpa: std.mem.Allocator,
    options: root.Options,
    prefix_dirs: []const []const u8,
) ![][]u8 {
    var list: std.ArrayList([]u8) = .fromOwnedSlice(try root.dataDirs(gpa, "icons", options));
    errdefer list.deinit(gpa);
    errdefer for (list.items) |p| gpa.free(p);
    try list.ensureUnusedCapacity(gpa, 2 + 2 * prefix_dirs.len);
    if (homeDir(options)) |home| {
        const dir = try std.fmt.allocPrint(gpa, "{s}/.icons", .{std.mem.trimEnd(u8, home, "/")});
        list.insertAssumeCapacity(0, dir);
    }
    for (prefix_dirs) |dir| {
        const icons_dir = try std.fmt.allocPrint(gpa, "{s}/icons", .{dir});
        list.appendAssumeCapacity(icons_dir);
    }
    list.appendAssumeCapacity(try gpa.dupe(u8, pixmaps_dir));
    for (prefix_dirs) |dir| {
        const loose = try std.fmt.allocPrint(gpa, "{s}/pixmaps", .{dir});
        list.appendAssumeCapacity(loose);
    }
    return list.toOwnedSlice(gpa);
}

fn homeDir(options: root.Options) ?[]const u8 {
    const home = options.home orelse
        (if (options.environ) |e| e.getPosix("HOME") else null) orelse return null;
    if (home.len == 0 or home[0] != '/' or std.mem.indexOfScalar(u8, home, 0) != null) return null;
    return home;
}

const Kind = enum { fixed, scalable, threshold };

/// One directory of a theme, with the keys the lookup needs.
const Subdir = struct {
    path: []const u8,
    kind: Kind,
    size: u16,
    scale: u8,
    min_size: u16,
    max_size: u16,
    threshold: u16,

    /// `DirectoryMatchesSize`.
    fn matches(self: Subdir, size: u16, scale: u8) bool {
        if (self.scale != scale) return false;
        return switch (self.kind) {
            .fixed => self.size == size,
            .scalable => self.min_size <= size and size <= self.max_size,
            .threshold => @as(i32, self.size) - self.threshold <= size and
                size <= @as(i32, self.size) + self.threshold,
        };
    }

    /// `DirectorySizeDistance`.
    fn distance(self: Subdir, size: u16, scale: u8) u64 {
        const want = @as(i64, size) * scale;
        const s: i64 = self.scale;
        const lo, const hi = switch (self.kind) {
            .fixed => .{ @as(i64, self.size) * s, @as(i64, self.size) * s },
            .scalable => .{ @as(i64, self.min_size) * s, @as(i64, self.max_size) * s },
            .threshold => .{
                (@as(i64, self.size) - self.threshold) * s,
                (@as(i64, self.size) + self.threshold) * s,
            },
        };
        if (want < lo) return @intCast(lo - want);
        if (want > hi) return @intCast(want - hi);
        return 0;
    }
};

const Theme = struct {
    dirs: []const Subdir = &.{},
    inherits: []const []const u8 = &.{},
};

pub const Resolver = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    base_dirs: []const []const u8,
    arena: std.heap.ArenaAllocator,
    /// Parsed themes by name; null for one that is not installed or unusable.
    themes: std.StringHashMapUnmanaged(?Theme) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) Resolver {
        return .{
            .gpa = gpa,
            .io = io,
            .base_dirs = options.base_dirs,
            .arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Resolver) void {
        self.themes.deinit(self.gpa);
        self.arena.deinit();
    }

    /// The icon file for `name` at `size` (pixels) and `scale` in `theme`
    /// (`hicolor` when null or empty), or null when there is none. `name` is
    /// an icon name without extension, or an absolute path, which is returned
    /// as it is. Caller frees the result with `gpa`.
    pub fn resolve(
        self: *Resolver,
        name: []const u8,
        theme: ?[]const u8,
        size: u16,
        scale: u8,
    ) std.mem.Allocator.Error!?[]u8 {
        if (name.len > 0 and name[0] == '/') {
            if (std.mem.indexOfScalar(u8, name, 0) != null) return null;
            return try self.gpa.dupe(u8, name);
        }
        if (!validName(name)) return null;
        const want_scale = @max(scale, 1);

        var chain_buf: [max_themes][]const u8 = undefined;
        var chain: std.ArrayList([]const u8) = .initBuffer(&chain_buf);
        const first = theme orelse "";
        // The last slot is kept for hicolor, however long the chain is.
        try self.collect(&chain, if (first.len == 0) fallback_theme else first, 0, chain.capacity - 1);
        try self.collect(&chain, fallback_theme, 0, chain.capacity);

        for (chain.items) |theme_name| {
            const th = (try self.load(theme_name)) orelse continue;
            if (try self.lookupIcon(theme_name, th, name, size, want_scale)) |path| return path;
        }
        return try self.lookupFallback(name);
    }

    /// Adds `name` and, depth first, its parents to `chain`, skipping themes
    /// already there, so loops end and `hicolor` is searched once.
    fn collect(
        self: *Resolver,
        chain: *std.ArrayList([]const u8),
        name: []const u8,
        depth: usize,
        limit: usize,
    ) std.mem.Allocator.Error!void {
        if (depth >= max_depth or chain.items.len >= limit) return;
        if (!validName(name)) return;
        for (chain.items) |seen| if (std.mem.eql(u8, seen, name)) return;
        const th = (try self.load(name)) orelse return;
        chain.appendAssumeCapacity(self.themeKey(name));
        for (th.inherits) |parent| try self.collect(chain, parent, depth + 1, limit);
    }

    /// The stored copy of a theme name that `load` has seen.
    fn themeKey(self: *Resolver, name: []const u8) []const u8 {
        return self.themes.getKey(name).?;
    }

    /// `LookupIcon`: the first directory that matches the size and holds the
    /// icon, else the holder closest to the size.
    fn lookupIcon(
        self: *Resolver,
        theme_name: []const u8,
        th: Theme,
        name: []const u8,
        size: u16,
        scale: u8,
    ) std.mem.Allocator.Error!?[]u8 {
        var best: ?[]u8 = null;
        errdefer if (best) |b| self.gpa.free(b);
        var best_distance: u64 = std.math.maxInt(u64);
        for (th.dirs) |dir| {
            const found = (try self.findInDir(theme_name, dir.path, name)) orelse continue;
            if (dir.matches(size, scale)) {
                if (best) |b| self.gpa.free(b);
                return found;
            }
            const d = dir.distance(size, scale);
            if (d < best_distance) {
                if (best) |b| self.gpa.free(b);
                best = found;
                best_distance = d;
            } else self.gpa.free(found);
        }
        return best;
    }

    /// `LookupFallbackIcon`: `<base dir>/<name>.<ext>`.
    fn lookupFallback(self: *Resolver, name: []const u8) std.mem.Allocator.Error!?[]u8 {
        for (self.base_dirs) |base| {
            for (extensions) |ext| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = std.fmt.bufPrint(&buf, "{s}/{s}.{s}", .{ base, name, ext }) catch continue;
                if (self.isFile(path)) return try self.gpa.dupe(u8, path);
            }
        }
        return null;
    }

    /// The icon in `<base dir>/<theme>/<sub>` for the first base directory and
    /// extension that have it.
    fn findInDir(
        self: *Resolver,
        theme: []const u8,
        sub: []const u8,
        name: []const u8,
    ) std.mem.Allocator.Error!?[]u8 {
        for (self.base_dirs) |base| {
            for (extensions) |ext| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = std.fmt.bufPrint(
                    &buf,
                    "{s}/{s}/{s}/{s}.{s}",
                    .{ base, theme, sub, name, ext },
                ) catch continue;
                if (self.isFile(path)) return try self.gpa.dupe(u8, path);
            }
        }
        return null;
    }

    fn isFile(self: *Resolver, path: []const u8) bool {
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
        return st.kind == .file;
    }

    /// The parsed theme `name`, from the first base directory that has its
    /// `index.theme`; null when none has a usable one.
    fn load(self: *Resolver, name: []const u8) std.mem.Allocator.Error!?Theme {
        if (self.themes.get(name)) |cached| return cached;
        const a = self.arena.allocator();
        const key = try a.dupe(u8, name);
        const theme = try self.readTheme(name);
        try self.themes.put(self.gpa, key, theme);
        return theme;
    }

    fn readTheme(self: *Resolver, name: []const u8) std.mem.Allocator.Error!?Theme {
        for (self.base_dirs) |base| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&buf, "{s}/{s}/index.theme", .{ base, name }) catch continue;
            // A regular file only, checked on the open descriptor; the open
            // does not block on a FIFO.
            const file = sys.fs.openFile(sys.c.AT.FDCWD, path, .{ .follow_symlinks = true }) catch
                continue;
            defer file.close();
            const max = index_limits.max_bytes;
            const bytes = file.readAlloc(self.gpa, max) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer self.gpa.free(bytes);
            const kf = keyfile.KeyFile.parse(self.gpa, bytes, index_limits) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer kf.deinit(self.gpa);
            return try self.parseTheme(kf);
        }
        return null;
    }

    /// The theme in the `Icon Theme` group of `kf`, copied into the arena.
    fn parseTheme(self: *Resolver, kf: keyfile.KeyFile) std.mem.Allocator.Error!?Theme {
        const a = self.arena.allocator();
        const head = kf.group("Icon Theme") orelse return null;
        var result: Theme = .{};

        var parents: std.ArrayList([]const u8) = .empty;
        var names = commaList(head.get("Inherits") orelse "");
        while (names.next()) |parent| {
            if (parents.items.len == max_parents) break;
            if (validName(parent)) try parents.append(a, try a.dupe(u8, parent));
        }
        result.inherits = parents.items;

        var dirs: std.ArrayList(Subdir) = .empty;
        inline for (.{ "Directories", "ScaledDirectories" }) |key| {
            var paths = commaList(head.get(key) orelse "");
            while (paths.next()) |path| {
                if (dirs.items.len == max_dirs) break;
                const g = kf.group(path) orelse continue;
                if (!validSubdir(path)) continue;
                const sub = subdir(g) orelse continue;
                try dirs.append(a, withPath(sub, try a.dupe(u8, path)));
            }
        }
        result.dirs = dirs.items;
        return result;
    }
};

/// Keys of one directory group; the path is filled in by the caller.
fn subdir(g: keyfile.Group) ?Subdir {
    const size = number(g.get("Size") orelse return null) orelse return null;
    const scale = number(g.get("Scale") orelse "1") orelse return null;
    if (scale < 1 or scale > 64) return null;
    const kind: Kind = if (g.get("Type")) |ty|
        (if (std.mem.eql(u8, ty, "Fixed"))
            .fixed
        else if (std.mem.eql(u8, ty, "Scalable"))
            .scalable
        else
            .threshold)
    else
        .threshold;
    return .{
        .path = "",
        .kind = kind,
        .size = size,
        .scale = @intCast(scale),
        .min_size = number(g.get("MinSize") orelse "") orelse size,
        .max_size = number(g.get("MaxSize") orelse "") orelse size,
        .threshold = number(g.get("Threshold") orelse "") orelse 2,
    };
}

fn withPath(sub: Subdir, path: []const u8) Subdir {
    var s = sub;
    s.path = path;
    return s;
}

fn number(raw: []const u8) ?u16 {
    return std.fmt.parseInt(u16, std.mem.trim(u8, raw, " \t"), 10) catch null;
}

/// The comma-separated values of an `index.theme` list key, trimmed, empty
/// ones skipped.
fn commaList(raw: []const u8) CommaList {
    return .{ .it = std.mem.splitScalar(u8, raw, ',') };
}

const CommaList = struct {
    it: std.mem.SplitIterator(u8, .scalar),

    fn next(self: *CommaList) ?[]const u8 {
        while (self.it.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " \t");
            if (trimmed.len > 0) return trimmed;
        }
        return null;
    }
};

/// An icon or theme name: one path component, no NUL.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.indexOf(u8, name, "..") != null) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

/// A directory of a theme: relative, with no `..` component and no NUL.
fn validSubdir(path: []const u8) bool {
    if (path.len == 0 or path.len > max_name or path[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

// Tests

const t = std.testing;

const Tree = struct {
    tmp: t.TmpDir,
    root: []u8,
    bases: [3][]u8,

    fn init() !Tree {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        const real = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(real);
        const dir = try t.allocator.dupe(u8, real);
        errdefer t.allocator.free(dir);
        var self: Tree = .{ .tmp = tmp, .root = dir, .bases = undefined };
        self.bases[0] = try std.fmt.allocPrint(t.allocator, "{s}/home-icons", .{dir});
        errdefer t.allocator.free(self.bases[0]);
        self.bases[1] = try std.fmt.allocPrint(t.allocator, "{s}/share/icons", .{dir});
        errdefer t.allocator.free(self.bases[1]);
        self.bases[2] = try std.fmt.allocPrint(t.allocator, "{s}/pixmaps", .{dir});
        return self;
    }

    fn deinit(self: *Tree) void {
        for (self.bases) |b| t.allocator.free(b);
        t.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Tree, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try self.tmp.dir.createDirPath(t.io, d);
        try self.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data });
    }

    fn abs(self: Tree, comptime rel: []const u8) ![]u8 {
        return std.fmt.allocPrint(t.allocator, "{s}/" ++ rel, .{self.root});
    }

    fn resolver(self: *const Tree) Resolver {
        return .init(t.allocator, t.io, .{ .base_dirs = &self.bases });
    }

    fn expect(self: Tree, r: *Resolver, comptime want: ?[]const u8, name: []const u8, theme: ?[]const u8, size: u16, scale: u8) !void {
        const got = try r.resolve(name, theme, size, scale);
        defer if (got) |g| t.allocator.free(g);
        if (want) |w| {
            const full = try self.abs(w);
            defer t.allocator.free(full);
            try t.expectEqualStrings(full, got orelse return error.TestExpectedIcon);
        } else try t.expect(got == null);
    }
};

const hicolor_index =
    \\[Icon Theme]
    \\Name=Hicolor
    \\Directories=48x48/apps,scalable/apps
    \\
    \\[48x48/apps]
    \\Size=48
    \\Type=Threshold
    \\
    \\[scalable/apps]
    \\Size=48
    \\MinSize=8
    \\MaxSize=512
    \\Type=Scalable
    \\
;

const fancy_index =
    \\[Icon Theme]
    \\Name=Fancy
    \\Inherits=base, missing-theme
    \\Directories=16x16/apps,32x32/apps,32x32@2/apps
    \\
    \\[16x16/apps]
    \\Size=16
    \\Type=Fixed
    \\
    \\[32x32/apps]
    \\Size=32
    \\Type=Fixed
    \\
    \\[32x32@2/apps]
    \\Size=32
    \\Scale=2
    \\Type=Fixed
    \\
;

const base_index =
    \\[Icon Theme]
    \\Name=Base
    \\Inherits=fancy
    \\Directories=64x64/apps
    \\
    \\[64x64/apps]
    \\Size=64
    \\Type=Fixed
    \\
;

test "icons: size match, closest size, scale and extension order" {
    var tree = try Tree.init();
    defer tree.deinit();
    try tree.write("share/icons/fancy/index.theme", fancy_index);
    try tree.write("share/icons/fancy/16x16/apps/app.png", "");
    try tree.write("share/icons/fancy/32x32/apps/app.svg", "");
    try tree.write("share/icons/fancy/32x32/apps/app.png", "");
    try tree.write("share/icons/fancy/32x32@2/apps/app.xpm", "");
    var r = tree.resolver();
    defer r.deinit();
    try tree.expect(&r, "share/icons/fancy/16x16/apps/app.png", "app", "fancy", 16, 1);
    // png before svg in one directory.
    try tree.expect(&r, "share/icons/fancy/32x32/apps/app.png", "app", "fancy", 32, 1);
    try tree.expect(&r, "share/icons/fancy/32x32@2/apps/app.xpm", "app", "fancy", 32, 2);
    // No 24 pixel directory: 16 is 8 away, 32 is 8 away, the first wins.
    try tree.expect(&r, "share/icons/fancy/16x16/apps/app.png", "app", "fancy", 24, 1);
    try tree.expect(&r, "share/icons/fancy/32x32/apps/app.png", "app", "fancy", 30, 1);
    // 16 pixels at scale 2 are 32 real pixels: no directory matches, and the
    // 32 pixel one at scale 1 is the closest.
    try tree.expect(&r, "share/icons/fancy/32x32/apps/app.png", "app", "fancy", 16, 2);
    try tree.expect(&r, null, "nothing", "fancy", 16, 1);
}

test "icons: threshold and scalable directories" {
    var tree = try Tree.init();
    defer tree.deinit();
    try tree.write("share/icons/hicolor/index.theme", hicolor_index);
    try tree.write("share/icons/hicolor/48x48/apps/a.png", "");
    try tree.write("share/icons/hicolor/scalable/apps/a.svg", "");
    try tree.write("share/icons/hicolor/scalable/apps/only-svg.svg", "");
    var r = tree.resolver();
    defer r.deinit();
    // 46..50 is the threshold window of the 48 directory.
    try tree.expect(&r, "share/icons/hicolor/48x48/apps/a.png", "a", null, 50, 1);
    try tree.expect(&r, "share/icons/hicolor/scalable/apps/a.svg", "a", null, 128, 1);
    try tree.expect(&r, "share/icons/hicolor/scalable/apps/only-svg.svg", "only-svg", "", 16, 1);
    // Scale 0 counts as 1.
    try tree.expect(&r, "share/icons/hicolor/48x48/apps/a.png", "a", null, 48, 0);
}

test "icons: inheritance, hicolor fallback and a missing theme" {
    var tree = try Tree.init();
    defer tree.deinit();
    try tree.write("home-icons/base/index.theme", base_index);
    try tree.write("home-icons/base/64x64/apps/own.png", "");
    try tree.write("share/icons/fancy/index.theme", fancy_index);
    try tree.write("share/icons/fancy/16x16/apps/inherited.png", "");
    try tree.write("share/icons/hicolor/index.theme", hicolor_index);
    try tree.write("share/icons/hicolor/48x48/apps/last.png", "");
    var r = tree.resolver();
    defer r.deinit();
    try tree.expect(&r, "home-icons/base/64x64/apps/own.png", "own", "base", 64, 1);
    // base inherits fancy (found in another base directory), fancy lists a
    // theme that is not installed, and fancy inherits base again: a loop.
    try tree.expect(&r, "share/icons/fancy/16x16/apps/inherited.png", "inherited", "base", 16, 1);
    try tree.expect(&r, "share/icons/hicolor/48x48/apps/last.png", "last", "base", 48, 1);
    // A theme that is not installed still falls back to hicolor.
    try tree.expect(&r, "share/icons/hicolor/48x48/apps/last.png", "last", "nope", 48, 1);
    // The closest match of an earlier theme wins over an exact match later.
    try tree.write("share/icons/hicolor/48x48/apps/inherited.png", "");
    try tree.expect(&r, "share/icons/fancy/16x16/apps/inherited.png", "inherited", "base", 48, 1);
}

test "icons: loose icons in the base directories and pixmaps" {
    var tree = try Tree.init();
    defer tree.deinit();
    try tree.write("share/icons/hicolor/index.theme", hicolor_index);
    try tree.write("pixmaps/loose.xpm", "");
    try tree.write("pixmaps/both.svg", "");
    try tree.write("home-icons/both.png", "");
    var r = tree.resolver();
    defer r.deinit();
    try tree.expect(&r, "pixmaps/loose.xpm", "loose", "hicolor", 48, 1);
    try tree.expect(&r, "home-icons/both.png", "both", "hicolor", 48, 1);
    // A directory with the file's name is no icon.
    try tree.write("pixmaps/dir.png/x", "");
    try tree.expect(&r, null, "dir", "hicolor", 48, 1);
    // No installed theme at all: pixmaps still answer.
    try tree.expect(&r, "pixmaps/loose.xpm", "loose", "ghost", 48, 1);
}

test "icons: absolute names are returned as they are, bad names are refused" {
    var tree = try Tree.init();
    defer tree.deinit();
    try tree.write("pixmaps/x.png", "");
    var r = tree.resolver();
    defer r.deinit();
    const p = (try r.resolve("/does/not/exist.png", "hicolor", 48, 1)).?;
    defer t.allocator.free(p);
    try t.expectEqualStrings("/does/not/exist.png", p);
    try t.expect(try r.resolve("/a\x00b", null, 48, 1) == null);
    inline for (.{ "", "../x", "a/b", "..", "a..b", "x\x00" }) |bad|
        try t.expect(try r.resolve(bad, null, 48, 1) == null);
    const long: [max_name + 1]u8 = @splat('a');
    try t.expect(try r.resolve(&long, null, 48, 1) == null);
    // A bad theme name is skipped, not followed out of the icon directory.
    try tree.expect(&r, "pixmaps/x.png", "x", "../..", 48, 1);
}

test "icons: hostile theme files stay bounded" {
    var tree = try Tree.init();
    defer tree.deinit();
    // Inherits loop, a traversing directory, bad numbers, a huge scale.
    try tree.write("share/icons/a/index.theme",
        \\[Icon Theme]
        \\Inherits=b,../b,c/d
        \\Directories=../escape,/abs,ok,bad-size,bad-scale
        \\[../escape]
        \\Size=16
        \\[/abs]
        \\Size=16
        \\[ok]
        \\Size=16
        \\Type=Fixed
        \\[bad-size]
        \\Size=huge
        \\[bad-scale]
        \\Size=16
        \\Scale=900
        \\
    );
    try tree.write("share/icons/b/index.theme", "[Icon Theme]\nInherits=a\nDirectories=\n");
    try tree.write("share/icons/a/ok/i.png", "");
    try tree.write("share/icons/escape/i.png", "");
    try tree.write("share/icons/a/bad-size/z.png", "");
    var r = tree.resolver();
    defer r.deinit();
    try tree.expect(&r, "share/icons/a/ok/i.png", "i", "a", 16, 1);
    try tree.expect(&r, null, "z", "a", 16, 1);
    // A binary index.theme and an oversized one make the theme absent.
    try tree.write("share/icons/bin/index.theme", "[Icon Theme]\n\x00\xff");
    try tree.write("share/icons/bin/16/i.png", "");
    const big = try t.allocator.alloc(u8, index_limits.max_bytes + 1);
    defer t.allocator.free(big);
    @memset(big, '#');
    try tree.write("share/icons/big/index.theme", big);
    try tree.expect(&r, null, "i", "bin", 16, 1);
    try tree.expect(&r, null, "i", "big", 16, 1);
}

test "icons: a long Inherits chain stops at the depth limit" {
    var tree = try Tree.init();
    defer tree.deinit();
    var buf: [128]u8 = undefined;
    for (0..max_depth + 4) |i| {
        const path = try std.fmt.bufPrint(&buf, "share/icons/t{d}/index.theme", .{i});
        var text: [96]u8 = undefined;
        const body = try std.fmt.bufPrint(
            &text,
            "[Icon Theme]\nInherits=t{d}\nDirectories=d\n[d]\nSize=16\n",
            .{i + 1},
        );
        try tree.write(path, body);
    }
    try tree.write("share/icons/t3/d/near.png", "");
    try tree.write("share/icons/t11/d/far.png", "");
    var r = tree.resolver();
    defer r.deinit();
    try tree.expect(&r, "share/icons/t3/d/near.png", "near", "t0", 16, 1);
    try tree.expect(&r, null, "far", "t0", 16, 1);
}

test "icons: an index.theme that is no regular file is skipped" {
    var tree = try Tree.init();
    defer tree.deinit();
    try tree.write("home-icons/dirtheme/index.theme/x", "");
    try tree.write("home-icons/dirtheme/16/i.png", "");
    try tree.write("share/icons/hicolor/index.theme", hicolor_index);
    try tree.write("share/icons/hicolor/48x48/apps/i.png", "");
    if (builtin.os.tag == .linux) {
        try tree.tmp.dir.createDirPath(t.io, "home-icons/fifo");
        const path = try tree.abs("home-icons/fifo/index.theme");
        defer t.allocator.free(path);
        const z = try t.allocator.dupeSentinel(u8, path, 0);
        defer t.allocator.free(z);
        const rc = std.os.linux.mknodat(std.os.linux.AT.FDCWD, z, std.os.linux.S.IFIFO | 0o600, 0);
        try t.expectEqual(@as(usize, 0), rc);
    }
    var r = tree.resolver();
    defer r.deinit();
    try tree.expect(&r, "share/icons/hicolor/48x48/apps/i.png", "i", "dirtheme", 48, 1);
    try tree.expect(&r, "share/icons/hicolor/48x48/apps/i.png", "i", "fifo", 48, 1);
}

test "icons: hicolor is searched after a full Inherits chain" {
    var tree = try Tree.init();
    defer tree.deinit();
    // A root theme listing max_parents parents, each with its own parent,
    // fills the chain past max_themes.
    try tree.write("share/icons/wide/index.theme", "[Icon Theme]\nInherits=w0,w1,w2,w3,w4,w5,w6,w7\n");
    for (0..8) |i| {
        var p: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        try tree.write(
            try std.fmt.bufPrint(&p, "share/icons/w{d}/index.theme", .{i}),
            try std.fmt.bufPrint(&b, "[Icon Theme]\nInherits=v{d}\n", .{i}),
        );
        try tree.write(
            try std.fmt.bufPrint(&p, "share/icons/v{d}/index.theme", .{i}),
            "[Icon Theme]\n",
        );
    }
    try tree.write("share/icons/hicolor/index.theme", hicolor_index);
    try tree.write("share/icons/hicolor/48x48/apps/h.png", "");
    var r = tree.resolver();
    defer r.deinit();
    try tree.expect(&r, "share/icons/hicolor/48x48/apps/h.png", "h", "wide", 48, 1);
}

test "icons: base directories survive allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            const environ: std.process.Environ = .{
                .block = .{ .slice = &[_:null]?[*:0]const u8{ "HOME=/h", "XDG_DATA_DIRS=/opt/share" } },
            };
            const dirs = try baseDirs(a, .{ .environ = environ, .uid = 0 });
            root.freePaths(a, dirs);
        }
    }.run, .{});
}

test "icons: base directories" {
    const a = t.allocator;
    const environ: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{ "HOME=/h", "XDG_DATA_DIRS=/opt/share" } },
    };
    const dirs = try baseDirs(a, .{ .environ = environ, .uid = 0 });
    defer root.freePaths(a, dirs);
    try t.expectEqual(@as(usize, 4), dirs.len);
    try t.expectEqualStrings("/h/.icons", dirs[0]);
    try t.expectEqualStrings("/h/.local/share/icons", dirs[1]);
    try t.expectEqualStrings("/opt/share/icons", dirs[2]);
    try t.expectEqualStrings(pixmaps_dir, dirs[3]);
    const bare = try baseDirs(a, .{ .uid = 0 });
    defer root.freePaths(a, bare);
    try t.expectEqual(@as(usize, 3), bare.len);
    try t.expectEqualStrings("/usr/local/share/icons", bare[0]);
}

test "icons: base directories with PATH prefixes" {
    const a = t.allocator;
    const environ: std.process.Environ = .{
        .block = .{ .slice = &[_:null]?[*:0]const u8{ "HOME=/h", "XDG_DATA_DIRS=/opt/share" } },
    };
    const dirs = try baseDirsWithPrefixes(a, .{ .environ = environ, .uid = 0 }, &.{ "/p/share", "/q/share" });
    defer root.freePaths(a, dirs);
    const want = [_][]const u8{
        "/h/.icons",
        "/h/.local/share/icons",
        "/opt/share/icons",
        "/p/share/icons",
        "/q/share/icons",
        pixmaps_dir,
        "/p/share/pixmaps",
        "/q/share/pixmaps",
    };
    try t.expectEqual(want.len, dirs.len);
    for (want, dirs) |w, d| try t.expectEqualStrings(w, d);
}

test "icons: an icon and a loose icon under a PATH prefix resolve" {
    var tree = try Tree.init();
    defer tree.deinit();
    try tree.write("pfx/bin/.keep", "");
    try tree.write("pfx/share/icons/hicolor/48x48/apps/pfxapp.png", "");
    try tree.write("pfx/share/pixmaps/loose.png", "");
    const path = try std.fmt.allocPrint(t.allocator, "{s}/pfx/bin", .{tree.root});
    defer t.allocator.free(path);
    const extra = try prefixes.dirs(t.allocator, t.io, path, &.{}, null, .{});
    defer root.freePaths(t.allocator, extra);
    const bases = try baseDirsWithPrefixes(t.allocator, .{ .uid = 0 }, extra);
    defer root.freePaths(t.allocator, bases);
    var r: Resolver = .init(t.allocator, t.io, .{ .base_dirs = bases });
    defer r.deinit();
    const theme = (try r.resolve("pfxapp", "hicolor", 48, 1)).?;
    defer t.allocator.free(theme);
    try t.expect(std.mem.endsWith(u8, theme, "pfx/share/icons/hicolor/48x48/apps/pfxapp.png"));
    const loose = (try r.resolve("loose", "hicolor", 48, 1)).?;
    defer t.allocator.free(loose);
    try t.expect(std.mem.endsWith(u8, loose, "pfx/share/pixmaps/loose.png"));
}

test "icons: resolving survives allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var tree = try Tree.init();
            defer tree.deinit();
            try tree.write("share/icons/fancy/index.theme", fancy_index);
            try tree.write("share/icons/fancy/16x16/apps/app.png", "");
            try tree.write("share/icons/fancy/32x32/apps/app.png", "");
            var r: Resolver = .init(a, t.io, .{ .base_dirs = &tree.bases });
            defer r.deinit();
            if (try r.resolve("app", "fancy", 24, 1)) |p| a.free(p);
            if (try r.resolve("app", "fancy", 24, 1)) |p| a.free(p);
        }
    }.run, .{});
}
